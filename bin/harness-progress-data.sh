#!/bin/bash
# harness-progress-data.sh — リポジトリ別の進捗画面が必要とするものを JSON で出す。
#
# 使い方: harness-progress-data.sh [owner/repo ...]
#   省略時はレビュー画面と同じ決め方 (repos.txt → nightly の REPOS → origin)。
#
# 1 リポジトリにつき、automation の Issue が今どこにいるか
# (待ち / 実装中 / レビュー中 / 人の確認待ち / 詰まり / 失敗) を1行ずつ出す。
# GitHub の状態 (Issue・PR・ラベル) と、nightly のログ (今動いているか、
# 直近に何で失敗したか) を突き合わせる。GitHub だけでは「今エージェントが
# 書いている最中」と「失敗して止まった」が区別できないため。
set -uo pipefail

_harness_self="${BASH_SOURCE[0]}"
while [ -L "$_harness_self" ]; do
  _harness_dir=$(cd -P "$(dirname "$_harness_self")" && pwd)
  _harness_self=$(readlink "$_harness_self")
  case "$_harness_self" in
    /*) ;;
    *) _harness_self="$_harness_dir/$_harness_self" ;;
  esac
done
HARNESS_ROOT=$(cd -P "$(dirname "$_harness_self")/.." && pwd)
# shellcheck source=../lib/common.sh
. "$HARNESS_ROOT/lib/common.sh"

harness_require gh
harness_require python3

# 0 件でも空の一覧を返す (画面の「リポジトリを追加」から最初の1つを登録できるように)
# shellcheck disable=SC2046
set -- $("$HARNESS_ROOT/bin/harness-review-data.sh" --repos "$@")

NIGHTLY_DIR="$HARNESS_DIR/nightly" exec python3 -c '
import json, os, re, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone, timedelta
from pathlib import Path

REPOS = sys.argv[1:]
NIGHTLY_DIR = Path(os.environ["NIGHTLY_DIR"])
LOG_DIR = NIGHTLY_DIR / "logs"
RECENT_RUNS = 12          # 失敗理由を探しにいく nightly の回数
MERGED_DAYS = 7

TERMINAL = {"held", "merged", "merge_scheduled", "failed", "agent_timeout",
            "skipped", "reviewed"}


def gh(args):
    r = subprocess.run(["gh"] + args, capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout or "gh failed").strip()[-300:])
    return json.loads(r.stdout or "null")


# ---- nightly ログ ---------------------------------------------------------
def parse_run(path):
    """1 回分の nightly ログを読み、リポジトリごとの Issue の動きを返す。"""
    run = {"file": path.name, "status": None, "halted": False, "auth_failed": False,
           "repos": {}}
    m = re.match(r"run-(\d{8})_(\d{6})\.log$", path.name)
    if m:
        run["started"] = datetime.strptime(m.group(1) + m.group(2),
                                           "%Y%m%d%H%M%S").isoformat()
    repo = None
    try:
        lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return run
    for line in lines:
        if line.startswith("FINAL_STATUS="):
            run["status"] = line.split("=", 1)[1].strip()
            continue
        if "手動確認まで停止" in line:
            run["halted"] = True
        if "claude のログインが切れています" in line:
            run["auth_failed"] = True
        m = re.search(r"── (\S+/\S+) ──", line)
        if m:
            repo = m.group(1)
            run["repos"].setdefault(repo, {})
            continue
        if "📊 サマリー作成" in line:
            repo = None
            continue
        if repo is None:
            continue
        issues = run["repos"][repo]
        m = re.search(r"Issue #(\d+) 開始", line)
        if m:
            issues.setdefault(int(m.group(1)), {"started": True, "events": []})
            continue
        if line.startswith("HARNESS_EVENT:"):
            kind, _, rest = line[len("HARNESS_EVENT:"):].partition(" ")
            kv = dict(p.split("=", 1) for p in rest.split() if "=" in p)
            try:
                n = int(kv.get("issue", ""))
            except ValueError:
                continue
            ent = issues.setdefault(n, {"started": False, "events": []})
            ent["events"].append(dict(kv, type=kind))
    if run["status"] == "auth_failed":
        run["auth_failed"] = True
    return run


def nightly_state():
    logs = sorted(LOG_DIR.glob("run-*.log")) if LOG_DIR.is_dir() else []
    runs = [parse_run(p) for p in logs[-RECENT_RUNS:]]
    running = False
    pid_file = NIGHTLY_DIR / ".lock" / "pid"
    try:
        pid = int(pid_file.read_text().strip())
        os.kill(pid, 0)
        running = True
    except (OSError, ValueError):
        pass
    return runs, running


# ---- 1 リポジトリ ---------------------------------------------------------
def check_state(c):
    if c.get("__typename") == "CheckRun":
        return "PENDING" if c.get("status") != "COMPLETED" else (c.get("conclusion") or "NEUTRAL")
    return c.get("state") or "PENDING"


BAD = {"FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE", "ERROR"}


def pr_stage(pr):
    labels = {l["name"] for l in pr.get("labels") or []}
    checks = [check_state(c) for c in pr.get("statusCheckRollup") or []]
    if "needs-attention" in labels:
        return "attention"
    if pr.get("mergeable") == "CONFLICTING":
        return "conflict"
    if any(s in BAD for s in checks):
        return "ci_failed"
    if "review-pending" in labels:
        return "reviewing"
    if "review-findings" in labels:
        return "findings"
    if "needs-device-check" in labels:
        return "device"
    if any(s == "PENDING" for s in checks):
        return "ci_running"
    if pr.get("isDraft"):
        return "draft"
    return "ready"


def issue_of(branch):
    m = re.match(r"agent/issue-(\d+)-", branch or "")
    return int(m.group(1)) if m else None


def collect_repo(repo, runs, running):
    out = {"repo": repo, "items": [], "merged": [], "ideas": 0}
    try:
        issues = gh(["issue", "list", "-R", repo, "--state", "open", "--label", "automation",
                     "--limit", "50", "--json", "number,title,url,createdAt"])
        prs = gh(["pr", "list", "-R", repo, "--state", "open", "--limit", "50", "--json",
                  "number,title,url,headRefName,labels,isDraft,mergeable,statusCheckRollup,updatedAt"])
        merged = gh(["pr", "list", "-R", repo, "--state", "merged", "--limit", "30",
                     "--json", "number,title,url,headRefName,mergedAt"])
        ideas = gh(["issue", "list", "-R", repo, "--state", "open", "--label", "idea",
                    "--limit", "200", "--json", "number,labels"])
    except Exception as e:  # 1 つ取れなくても他のリポジトリは出す
        out["error"] = str(e)
        return out

    out["ideas"] = sum(1 for i in ideas
                       if "automation" not in {l["name"] for l in i.get("labels") or []})

    cutoff = datetime.now(timezone.utc) - timedelta(days=MERGED_DAYS)
    for p in merged:
        if not issue_of(p.get("headRefName")):
            continue
        at = p.get("mergedAt") or ""
        try:
            when = datetime.fromisoformat(at.replace("Z", "+00:00"))
        except ValueError:
            continue
        if when >= cutoff:
            out["merged"].append({"number": p["number"], "title": p["title"],
                                  "url": p["url"], "mergedAt": at,
                                  "issue": issue_of(p["headRefName"])})

    agent_prs = {}
    for p in prs:
        n = issue_of(p.get("headRefName"))
        if n is not None:
            agent_prs[n] = p

    # nightly のログに残った、この Issue の直近の動き
    def last_seen(n):
        for run in reversed(runs):
            ent = run["repos"].get(repo, {}).get(n)
            if ent:
                return run, ent
        return None, None

    current = runs[-1] if (runs and running) else None

    def build(n, title, url):
        item = {"issue": n, "title": title, "url": url}
        pr = agent_prs.get(n)
        cur = current["repos"].get(repo, {}).get(n) if current else None
        if cur and cur["started"] and not any(e["type"] in TERMINAL for e in cur["events"]):
            done = any(e["type"] == "agent_done" for e in cur["events"])
            item["stage"] = "pr_review" if done else "implementing"
        elif pr:
            item["stage"] = pr_stage(pr)
        else:
            run, ent = last_seen(n)
            ev = ent["events"][-1] if ent and ent["events"] else None
            if ev and ev["type"] in ("failed", "agent_timeout"):
                item["stage"] = "failed"
                item["failure"] = {"type": ev["type"], "stage": ev.get("stage"),
                                   "reason": ev.get("reason"), "run": run["file"],
                                   "at": run.get("started")}
            else:
                item["stage"] = "queued"
        if pr:
            item["pr"] = {"number": pr["number"], "url": pr["url"], "draft": pr.get("isDraft"),
                          "labels": [l["name"] for l in pr.get("labels") or []],
                          "updatedAt": pr.get("updatedAt")}
        return item

    seen = set()
    for i in issues:
        out["items"].append(build(i["number"], i["title"], i["url"]))
        seen.add(i["number"])
    # automation を外した後も PR だけ残っているもの
    for n, p in agent_prs.items():
        if n not in seen:
            out["items"].append(build(n, p["title"], p["url"]))
    return out


runs, running = nightly_state()
with ThreadPoolExecutor(max_workers=max(1, len(REPOS))) as ex:
    repos = list(ex.map(lambda r: collect_repo(r, runs, running), REPOS))

last = runs[-1] if runs else None
nightly = {"running": running, "has_logs": bool(runs)}
if last:
    nightly["last_run"] = {k: last.get(k) for k in ("file", "started", "status", "halted", "auth_failed")}
    if running:
        active = [r for r, iss in last["repos"].items()
                  if any(e["started"] and not any(x["type"] in TERMINAL for x in e["events"])
                         for e in iss.values())]
        nightly["active_repos"] = active

print(json.dumps({
    "generated": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "nightly": nightly,
    "repos": repos,
}, ensure_ascii=False))
' "$@"
