#!/bin/bash
# harness-collect-metrics.sh — ログと GitHub から現状を集めて JSON で出す。
# 使い方: harness-collect-metrics [owner/repo ...]
#   引数があればそのリポジトリだけ。無ければ、git リポジトリの中ならそのリポジトリ、
#   外なら登録済みのリポジトリすべて (config.sh の REPOS + repos.txt)。
#
# エージェントの実行ログ (~/.claude-harness/logs/issue-N-時刻.log) には、どの
# リポジトリの実行かが書かれていない。spawn-agents が横に置く issue-N-時刻.repo を読み、
# 無ければ (古いログ) nightly のログの「── owner/repo ──」と「Issue #N 開始」から割り出す。
set -uo pipefail

# シンボリックリンク (/usr/local/bin/*) 経由で呼ばれても実体の位置を求める。
# BASH_SOURCE はリンクのパスのままなので、そのまま dirname するとライブラリを見失う。
# macOS の readlink には -f が無いので自前でたどる。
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

harness_require python3

MODE=single
if [ $# -eq 0 ]; then
  slug=$(git remote get-url origin 2>/dev/null | sed 's|.*github.com[:/]||; s|\.git$||')
  if [ -n "$slug" ]; then
    set -- "$slug"
  else
    MODE=all
    # shellcheck disable=SC2046
    set -- $("$HARNESS_ROOT/bin/harness-review-data.sh" --repos 2>/dev/null)
  fi
fi

MODE="$MODE" LOG_DIR="$LOG_DIR" NIGHTLY_LOGS="$HARNESS_DIR/nightly/logs" \
WORKTREES_BASE="${WORKTREES_BASE:-$HOME/worktrees}" exec python3 -c '
import json, os, re, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from pathlib import Path

MODE = os.environ["MODE"]
REPOS = sys.argv[1:]
LOG_DIR = Path(os.environ["LOG_DIR"])
NIGHTLY = Path(os.environ["NIGHTLY_LOGS"])
WORKTREES = Path(os.environ["WORKTREES_BASE"])
RECENT_LOGS = 200
LOCAL = datetime.now().astimezone().tzinfo


# ---- エージェントの実行ログ ------------------------------------------------
AUTH = re.compile(r"Failed to authenticate|OAuth session expired|OAuth token has expired|"
                  r"Invalid API key|Please run /login|authentication_error", re.I)
LIMIT = re.compile(r"usage limit reached|hit your limit|rate_limit_error", re.I)
NOISE = re.compile(r"^\s*$|^AGENT_(DONE|TIMEOUT|FAILED):")


def run_status(text):
    """success / failed / blocked。blocked はログイン切れ・使用量の上限で、
    始める前に止まったもの (lib/common.sh の harness_claude_failure_reason と同じ判定)。
    エージェントの出来とは関係ないので、成功率の分母に入れない。"""
    body = [l for l in text.splitlines() if not NOISE.match(l)]
    if len(body) <= 3 and (AUTH.search(text) or LIMIT.search(text)):
        return "blocked"
    return "success" if "AGENT_DONE:" in text else "failed"


LOG_RE = re.compile(r"issue-(\d+)-(\d{8}_\d{6})\.log$")


def nightly_sections():
    """nightly のログから (リポジトリの区切りの時刻, リポジトリ, その区切りで始めた Issue)。"""
    out = []
    if not NIGHTLY.is_dir():
        return out
    for p in sorted(NIGHTLY.glob("run-*.log"))[-400:]:
        cur = None
        try:
            lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
        except OSError:
            continue
        for line in lines:
            m = re.match(r"\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\] ── (\S+/\S+) ──", line)
            if m:
                cur = (datetime.strptime(m.group(1), "%Y-%m-%d %H:%M:%S"), m.group(2), set())
                out.append(cur)
                continue
            m = re.search(r"Issue #(\d+) 開始", line)
            if m and cur:
                cur[2].add(int(m.group(1)))
    return out


SECTIONS = None


def repo_of(path, issue, stamp):
    side = path.with_suffix(".repo")
    try:
        name = side.read_text(encoding="utf-8").strip()
        if name:
            return name
    except OSError:
        pass
    global SECTIONS
    if SECTIONS is None:
        SECTIONS = nightly_sections()
    try:
        t = datetime.strptime(stamp, "%Y%m%d_%H%M%S")
    except ValueError:
        return None
    best = None
    for start, repo, issues in SECTIONS:
        # spawn-agents はリポジトリの区切りを書いた直後に起動し、その時刻をログ名にする
        if issue in issues and start <= t + timedelta(minutes=2) and (best is None or start > best[0]):
            best = (start, repo)
    return best[1] if best else None


runs = []
if LOG_DIR.is_dir():
    logs = []
    for p in LOG_DIR.glob("issue-*.log"):
        m = LOG_RE.search(p.name)
        if not m:
            continue
        try:
            st = p.stat()
        except OSError:
            continue
        logs.append((st.st_mtime, st.st_size, p, int(m.group(1)), m.group(2)))
    logs.sort(reverse=True)
    for mtime, size, p, issue, stamp in logs[:RECENT_LOGS]:
        try:
            text = p.read_text(encoding="utf-8", errors="replace")
        except OSError:
            continue
        runs.append({"issue": issue, "repo": repo_of(p, issue, stamp),
                     "status": run_status(text), "size": size,
                     "timestamp": datetime.fromtimestamp(mtime, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")})

# 1 つのリポジトリを見ているときは、そのリポジトリの実行だけ数える
if MODE == "single":
    runs = [r for r in runs if r["repo"] in REPOS]


# ---- GitHub ---------------------------------------------------------------
def gh(args):
    r = subprocess.run(["gh"] + args, capture_output=True, text=True, timeout=60)
    if r.returncode != 0:
        raise RuntimeError((r.stderr or r.stdout or "gh failed").strip()[-200:])
    return json.loads(r.stdout or "[]")


today = datetime.now(LOCAL).replace(hour=0, minute=0, second=0, microsecond=0)


def repo_counts(repo):
    out = {"repo": repo, "open_issues": 0, "open_prs": 0, "merged_today": 0}
    try:
        out["open_issues"] = len(gh(["issue", "list", "-R", repo, "--state", "open",
                                     "--limit", "500", "--json", "number"]))
        out["open_prs"] = len(gh(["pr", "list", "-R", repo, "--state", "open",
                                  "--limit", "200", "--json", "number"]))
        merged = gh(["pr", "list", "-R", repo, "--state", "merged", "--limit", "100",
                     "--json", "mergedAt"])
        out["merged_today"] = sum(
            1 for p in merged if p.get("mergedAt")
            and datetime.fromisoformat(p["mergedAt"].replace("Z", "+00:00")) >= today)
    except Exception as e:  # 1 つ取れなくても他は出す
        out["error"] = str(e)
    mine = [r for r in runs if r["repo"] == repo]
    out["runs"] = sum(1 for r in mine if r["status"] != "blocked")
    out["success_runs"] = sum(1 for r in mine if r["status"] == "success")
    return out


with ThreadPoolExecutor(max_workers=max(1, min(8, len(REPOS)))) as ex:
    repos = list(ex.map(repo_counts, REPOS))


# ---- その他 ---------------------------------------------------------------
def count_lines(p, prefix=None):
    try:
        lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return 0
    return sum(1 for l in lines if prefix is None or l.startswith(prefix))


total = len(runs)
success = sum(1 for r in runs if r["status"] == "success")
blocked = sum(1 for r in runs if r["status"] == "blocked")
judged = total - blocked
attempts = {}
for r in runs:
    k = (r["repo"], r["issue"])
    attempts[k] = attempts.get(k, 0) + 1
top = sorted(attempts.items(), key=lambda kv: -kv[1])[:10]

print(json.dumps({
    "timestamp": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "mode": MODE,
    "repo": REPOS[0] if MODE == "single" and REPOS else "すべてのリポジトリ (%d)" % len(REPOS),
    "summary": {
        "total_runs": total,
        "success_runs": success,
        "failed_runs": judged - success,
        "blocked_runs": blocked,
        "success_rate": round(success * 100 / judged, 1) if judged else 0,
        "sessions_total": count_lines(LOG_DIR / "sessions.log"),
        "sessions_today": count_lines(LOG_DIR / "sessions.log", "[" + datetime.now().strftime("%Y-%m-%d")),
        "auto_commits_total": count_lines(LOG_DIR / "auto-commit.log"),
        "active_worktrees": sum(1 for p in WORKTREES.iterdir() if p.is_dir()) if WORKTREES.is_dir() else 0,
        "open_issues": sum(r["open_issues"] for r in repos),
        "open_prs": sum(r["open_prs"] for r in repos),
        "merged_today": sum(r["merged_today"] for r in repos),
    },
    "repos": repos,
    "recent_runs": runs[:10],
    "top_issues": [{"repo": k[0], "issue": k[1], "attempts": n} for k, n in top],
}, ensure_ascii=False))
' "$@"
