#!/bin/bash
# harness-activity-data.sh — 1 日分の作業 (nightly と GitHub の動き) を JSON で出す。
#
# 使い方: harness-activity-data.sh [--date YYYY-MM-DD] [owner/repo ...]
#   --date 省略時は今日。日付の区切りはこのマシンのタイムゾーン。
#   リポジトリ省略時はレビュー画面と同じ決め方 (config.sh の REPOS + repos.txt)。
#
# 集めるもの:
#   - その日に始まった nightly の回と、そこでエージェントが各 Issue で何をしたか
#     (PR を作った / 指摘で止めた / 実機確認待ち / マージ / 失敗 / タイムアウト)
#   - GitHub 上でその日に起きたこと (PR の作成・マージ・クローズ、Issue の作成・クローズ、
#     既定ブランチへのコミット)。人の手でやった作業もここに出る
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

DAY=""
if [ "${1:-}" = "--date" ]; then
  DAY="${2:-}"
  shift 2 2>/dev/null || shift $#
fi
if [ -z "$DAY" ]; then
  DAY=$(date '+%Y-%m-%d')
fi
case "$DAY" in
  [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
  *) harness_die "日付は YYYY-MM-DD で指定してください: $DAY" ;;
esac

harness_require gh
harness_require python3

# shellcheck disable=SC2046
set -- $("$HARNESS_ROOT/bin/harness-review-data.sh" --repos "$@")

DAY="$DAY" NIGHTLY_DIR="$HARNESS_DIR/nightly" exec python3 -c '
import json, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from pathlib import Path

REPOS = sys.argv[1:]
LOG_DIR = Path(os.environ["NIGHTLY_DIR"]) / "logs"
try:
    DAY = datetime.strptime(os.environ["DAY"], "%Y-%m-%d").date()
except ValueError:
    sys.exit("日付が読めません: " + os.environ["DAY"])

LOCAL = datetime.now().astimezone().tzinfo
START = datetime(DAY.year, DAY.month, DAY.day, tzinfo=LOCAL)
END = START + timedelta(days=1)


def in_day(iso):
    if not iso:
        return False
    try:
        t = datetime.fromisoformat(iso.replace("Z", "+00:00"))
    except ValueError:
        return False
    if t.tzinfo is None:
        t = t.replace(tzinfo=LOCAL)
    return START <= t < END


def gh(args):
    r = subprocess.run(["gh"] + args, capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout or "gh failed").strip()[-300:])
    return json.loads(r.stdout or "null")


# ---- nightly ログ ---------------------------------------------------------
def parse_run(path):
    m = re.match(r"run-(\d{8})_(\d{6})\.log$", path.name)
    run = {"file": path.name, "status": None, "halted": False, "auth_failed": False,
           "started": datetime.strptime(m.group(1) + m.group(2), "%Y%m%d%H%M%S").isoformat(),
           "repos": {}}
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
        m = re.search(r"Issue #(\d+) 開始: ?(.*)$", line)
        if m:
            ent = issues.setdefault(int(m.group(1)), {"title": "", "events": []})
            ent["title"] = m.group(2).strip()
            continue
        if line.startswith("HARNESS_EVENT:"):
            kind, _, rest = line[len("HARNESS_EVENT:"):].partition(" ")
            kv = dict(p.split("=", 1) for p in rest.split() if "=" in p)
            try:
                n = int(kv.get("issue", ""))
            except ValueError:
                continue
            issues.setdefault(n, {"title": "", "events": []})["events"].append(dict(kv, type=kind))
    if run["status"] == "auth_failed":
        run["auth_failed"] = True
    return run


tag = DAY.strftime("%Y%m%d")
runs = [parse_run(p) for p in sorted(LOG_DIR.glob("run-%s_*.log" % tag))] if LOG_DIR.is_dir() else []


def agent_work(repo):
    """この日の nightly で、このリポジトリの各 Issue に起きたこと (回をまたいでまとめる)。"""
    work = {}
    for run in runs:
        for n, ent in run["repos"].get(repo, {}).items():
            kinds = [e["type"] for e in ent["events"]]
            # PR 待ちで素通りしただけの回は作業ではない
            if kinds and all(k == "skipped" for k in kinds):
                continue
            w = work.setdefault(n, {"issue": n, "title": "", "outcomes": [], "runs": []})
            w["title"] = ent["title"] or w["title"]
            w["runs"].append(run["started"][11:16])
            for e in ent["events"]:
                t = e["type"]
                if t == "pr_created":
                    w["outcomes"].append({"type": t, "url": e.get("url", "")})
                elif t == "reviewed":
                    w["outcomes"].append({"type": t, "findings": e.get("findings", "?")})
                elif t in ("held", "device_check", "merged", "merge_scheduled", "agent_timeout"):
                    w["outcomes"].append({"type": t, "pr": e.get("pr", "")})
                elif t == "failed":
                    w["outcomes"].append({"type": t, "stage": e.get("stage", ""),
                                          "reason": e.get("reason", "")})
                elif t == "agent_done":
                    w["outcomes"].append({"type": t})
    return sorted(work.values(), key=lambda w: w["runs"][0] if w["runs"] else "")


# ---- GitHub ---------------------------------------------------------------
def issue_of(branch):
    m = re.match(r"agent/issue-(\d+)-", branch or "")
    return int(m.group(1)) if m else None


def collect_repo(repo):
    out = {"repo": repo, "agent": agent_work(repo), "prs_opened": [], "prs_merged": [],
           "prs_closed": [], "issues_opened": [], "issues_closed": [], "commits": []}
    # 検索の日付は UTC で解釈されるので、前日から取って手元で絞る
    since = (DAY - timedelta(days=1)).isoformat()
    try:
        prs = gh(["pr", "list", "-R", repo, "--state", "all", "--limit", "100",
                  "--search", "updated:>=" + since, "--json",
                  "number,title,url,state,createdAt,mergedAt,closedAt,headRefName,author,isDraft"])
        issues = gh(["issue", "list", "-R", repo, "--state", "all", "--limit", "100",
                     "--search", "updated:>=" + since, "--json",
                     "number,title,url,state,createdAt,closedAt,labels,stateReason,author"])
        commits = gh(["api", "repos/%s/commits?per_page=100&since=%s&until=%s" % (
            repo, START.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
            END.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))])
    except Exception as e:  # 1 つ取れなくても他のリポジトリは出す
        out["error"] = str(e)
        return out

    def pr_row(p):
        return {"number": p["number"], "title": p["title"], "url": p["url"],
                "agent": issue_of(p.get("headRefName")) is not None,
                "issue": issue_of(p.get("headRefName")),
                "author": (p.get("author") or {}).get("login", ""), "draft": p.get("isDraft")}

    for p in prs or []:
        if in_day(p.get("createdAt")):
            out["prs_opened"].append(pr_row(p))
        if in_day(p.get("mergedAt")):
            out["prs_merged"].append(dict(pr_row(p), at=p["mergedAt"]))
        elif p.get("state") == "CLOSED" and in_day(p.get("closedAt")):
            out["prs_closed"].append(pr_row(p))

    def issue_row(i):
        return {"number": i["number"], "title": i["title"], "url": i["url"],
                "labels": [l["name"] for l in i.get("labels") or []],
                "author": (i.get("author") or {}).get("login", "")}

    for i in issues or []:
        if in_day(i.get("createdAt")):
            out["issues_opened"].append(issue_row(i))
        if i.get("state") == "CLOSED" and in_day(i.get("closedAt")):
            out["issues_closed"].append(dict(issue_row(i), reason=i.get("stateReason") or ""))

    # マージコミットは PR の一覧と重なるので除く。人が直接積んだ作業を見たい
    for c in commits or []:
        if len(c.get("parents") or []) > 1:
            continue
        msg = ((c.get("commit") or {}).get("message") or "").splitlines()
        out["commits"].append({"sha": (c.get("sha") or "")[:7], "url": c.get("html_url", ""),
                               "message": msg[0] if msg else "",
                               "at": ((c.get("commit") or {}).get("author") or {}).get("date", "")})
    return out


with ThreadPoolExecutor(max_workers=max(1, min(8, len(REPOS)))) as ex:
    repos = list(ex.map(collect_repo, REPOS))


def count(key):
    return sum(len(r.get(key, [])) for r in repos)


def outcome_count(kind):
    return sum(1 for r in repos for w in r["agent"] for o in w["outcomes"] if o["type"] == kind)


# 終わりの印 (FINAL_STATUS) が無い回は、今動いている最新の回か、途中で落ちた回
def nightly_running():
    try:
        os.kill(int((Path(os.environ["NIGHTLY_DIR"]) / ".lock" / "pid").read_text().strip()), 0)
        return True
    except (OSError, ValueError):
        return False


alive = nightly_running()
all_logs = sorted(LOG_DIR.glob("run-*.log")) if LOG_DIR.is_dir() else []
latest = all_logs[-1].name if all_logs else None
statuses = {}
for run in runs:
    if not run["status"]:
        run["status"] = "running" if (alive and run["file"] == latest) else "interrupted"
    statuses[run["status"]] = statuses.get(run["status"], 0) + 1

print(json.dumps({
    "date": DAY.isoformat(),
    "generated": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "runs": [{k: r[k] for k in ("file", "started", "status", "halted", "auth_failed")} for r in runs],
    "run_statuses": statuses,
    "totals": {
        "agent_issues": sum(len(r["agent"]) for r in repos),
        "agent_prs": outcome_count("pr_created"),
        "held": outcome_count("held"),
        "device": outcome_count("device_check"),
        "failed": outcome_count("failed") + outcome_count("agent_timeout"),
        "prs_merged": count("prs_merged"),
        "prs_opened": count("prs_opened"),
        "issues_opened": count("issues_opened"),
        "issues_closed": count("issues_closed"),
        "commits": count("commits"),
    },
    "repos": repos,
}, ensure_ascii=False))
' "$@"
