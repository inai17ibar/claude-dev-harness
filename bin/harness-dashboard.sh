#!/bin/bash
# harness-dashboard.sh — メトリクス API と静的 Web を出す軽量 HTTP サーバー。
# 使い方: harness-dashboard [PORT]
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

# launchd から常駐させる経路では、ポートや公開先を env.sh に置く
if [ -f "$HARNESS_DIR/env.sh" ]; then
  # shellcheck source=/dev/null
  . "$HARNESS_DIR/env.sh"
fi

PORT="${1:-${HARNESS_DASHBOARD_PORT:-8765}}"
DASHBOARD_DIR="${HARNESS_DASHBOARD_DIR:-$HARNESS_DIR/dashboard}"

# Pythonがあるか
harness_require python3

# サーバー本体。最後に exec で python に置き換えるので、一時ファイルは作らない。
# bash の子として走らせると、bash を止めても (launchctl の停止、Ctrl+C 以外の kill)
# python が残ってポートを握り続ける。
SERVER_PY=$(cat << 'PYEOF'
import http.server
import json
import os
import re
import socketserver
import subprocess
import tempfile
import threading
import time
from pathlib import Path
from urllib.parse import urlparse, parse_qs

PORT = int(os.environ.get("PORT", "8765"))
DASHBOARD_DIR = Path(os.environ["DASHBOARD_DIR"])
COLLECT_SCRIPT = os.environ["COLLECT_SCRIPT"]
REVIEW_SCRIPT = os.environ["REVIEW_SCRIPT"]
PROGRESS_SCRIPT = os.environ["PROGRESS_SCRIPT"]
TOKEN = os.environ["UI_TOKEN"]
REPO_SCRIPT = os.environ["REPO_SCRIPT"]
# 操作してよいリポジトリ。画面から登録できるので、起動時に固定せず数秒ごとに読み直す
_allowed = {"at": 0.0, "repos": set(filter(None, os.environ.get("ALLOWED_REPOS", "").split()))}
_allowed_lock = threading.Lock()


def allowed_repos(refresh=False):
    with _allowed_lock:
        if refresh or time.time() - _allowed["at"] > 10:
            try:
                r = subprocess.run([REVIEW_SCRIPT, "--repos"], capture_output=True,
                                   text=True, timeout=20)
                if r.returncode == 0:
                    _allowed["repos"] = set(r.stdout.split())
                    _allowed["at"] = time.time()
            except subprocess.TimeoutExpired:
                pass
        return set(_allowed["repos"])
# tailscale serve 経由で開くときのホスト名と、開いてよい Tailscale のユーザー。
# サーバーは 127.0.0.1 にしか bind しないので、外から届くのは tailscale serve が
# 中継したものだけ。中継されたリクエストには Host にこの名前が入り、
# Tailscale-User-Login に端末の持ち主が入る (タグ付き端末には付かない)。
REMOTE_HOSTS = set(filter(None, os.environ.get("REMOTE_HOSTS", "").split()))
ALLOWED_LOGINS = set(filter(None, os.environ.get("ALLOWED_LOGINS", "").split()))
LOCAL_HOSTS = {"localhost", "127.0.0.1"}


def access_error(host_header, login):
    """開いてよいリクエストなら None、だめなら理由を返す。

    Host を見るのは DNS リバインディング対策も兼ねる。見知らぬ名前で
    127.0.0.1 に届いたリクエストは、ブラウザが別サイトから送らされたもの。
    """
    host = (host_header or "").strip().lower()
    if host.startswith("["):
        host = host.split("]")[0] + "]"
    else:
        host = host.rsplit(":", 1)[0]
    if host in LOCAL_HOSTS:
        return None
    if host in REMOTE_HOSTS:
        if login and login in ALLOWED_LOGINS:
            return None
        return "この端末のユーザー (%s) には開く権限がありません" % (login or "不明")
    return "想定外のホスト名です: %s" % (host or "(なし)")

# ---- チャット欄 -------------------------------------------------------------
# 会話から Issue の下書きを作るところまでが仕事。claude にはファイルを読む道具しか
# 渡さない (--tools)。コードを変えるのは、Issue を経由した夜間ジョブのエージェントだけ。
CLAUDE_BIN = os.environ.get("CHAT_CLAUDE", "claude")
CHAT_MODEL = os.environ.get("CHAT_MODEL", "sonnet")
CHAT_TIMEOUT = int(os.environ.get("CHAT_TIMEOUT", "240"))
REPOS_DIR = Path(os.environ.get("CHAT_REPOS_DIR", str(Path.home() / "repos")))
# 同時に何本も claude を走らせない (使用量を食い合わない)
CHAT_SLOTS = threading.Semaphore(2)
ISSUE_LABELS = {"idea", "automation"}
DRAFT_RE = re.compile(r"```issue-draft[ \t]*\n(.*?)\n```", re.S)

CHAT_SYSTEM = """あなたは Claude Dev Harness のダッシュボードにあるチャット欄です。
ユーザーはリポジトリ {repo} について質問したり、実装してほしいことを相談したりします。

- 作業ディレクトリはこのリポジトリの clone です。Read / Grep / Glob でコードを読めます。
  ファイルの変更やコマンドの実行はできません。コードの変更は、ここで作った Issue を
  夜間ジョブのエージェントが拾って行います。
- 相談が実装につながるものなら、エージェントが本文だけを見て自律実装できる Issue の
  下書きを作ってください。必要ならコードを読み、対象のファイル・やること・受け入れ条件・
  確かめ方を具体的に書きます。決めないと書けない点があれば、下書きの前に短く質問します。
- 下書きは返答の最後に、次の形式で 1 つだけ出します (本文は Markdown)。
  ```issue-draft
  {{"title": "日本語1行", "body": "..."}}
  ```
  会話の途中で直したくなったら、直した下書きをまた最後に出します。
- 質問や進捗の確認だけなら下書きは出しません。下の一覧を見て答えてください。
- 既に同じ内容の Issue があれば、その番号を伝えます。
- 日本語で、短く答えます。

{context}
"""


def gh_json(args, timeout=30):
    try:
        r = subprocess.run(["gh"] + args, capture_output=True, text=True, timeout=timeout)
        return json.loads(r.stdout or "[]") if r.returncode == 0 else []
    except Exception:
        return []


def repo_context(repo):
    names = lambda x: ",".join(l["name"] for l in x.get("labels") or [])
    issues = gh_json(["issue", "list", "-R", repo, "--state", "open", "--limit", "80",
                      "--json", "number,title,labels"])
    prs = gh_json(["pr", "list", "-R", repo, "--state", "open", "--limit", "30",
                   "--json", "number,title,labels,isDraft,headRefName"])
    lines = ["## 開いている Issue (%d 件)" % len(issues)]
    lines += ["- #%d %s [%s]" % (i["number"], i["title"], names(i)) for i in issues]
    lines += ["", "## 開いている PR (%d 件)" % len(prs)]
    lines += ["- #%d %s [%s]%s (%s)" % (p["number"], p["title"], names(p),
                                         " Draft" if p.get("isDraft") else "",
                                         p.get("headRefName", "")) for p in prs]
    return "\n".join(lines)


def run_chat(repo, messages):
    transcript = "\n\n".join(
        ("ユーザー" if m["role"] == "user" else "あなた") + ": " + m["text"] for m in messages)
    prompt = ("これまでの会話です。最後のユーザーの発言に答えてください。\n\n"
              + transcript)
    system = CHAT_SYSTEM.format(repo=repo, context=repo_context(repo))
    clone = REPOS_DIR / repo.split("/")[1]
    with tempfile.TemporaryDirectory() as empty:
        cwd = str(clone) if (clone / ".git").is_dir() else empty
        r = subprocess.run(
            [CLAUDE_BIN, "-p", "--model", CHAT_MODEL, "--tools", "Read,Grep,Glob",
             "--strict-mcp-config", "--no-session-persistence", "--output-format", "json",
             "--append-system-prompt", system],
            input=prompt, capture_output=True, text=True, timeout=CHAT_TIMEOUT, cwd=cwd)
    raw = (r.stdout or "") + (r.stderr or "")
    if re.search(r"Failed to authenticate|OAuth session expired|OAuth token has expired|Please run /login", raw):
        raise RuntimeError("claude のログインが切れています (Mac mini で claude を起動して /login)")
    if re.search(r"usage limit reached|hit your limit", raw):
        raise RuntimeError("claude の使用量の上限に達しています")
    try:
        out = json.loads(r.stdout)
    except ValueError:
        raise RuntimeError((raw or "claude が何も返しませんでした").strip()[-300:])
    if out.get("is_error"):
        raise RuntimeError(str(out.get("result") or "claude がエラーを返しました")[-300:])
    text = out.get("result") or ""
    draft = None
    m = None
    for m in DRAFT_RE.finditer(text):
        pass
    if m:
        try:
            d = json.loads(m.group(1))
            if isinstance(d, dict) and isinstance(d.get("title"), str) and isinstance(d.get("body"), str):
                draft = {"title": d["title"].strip(), "body": d["body"].strip()}
                text = (text[:m.start()] + text[m.end():]).strip()
        except ValueError:
            pass
    return {"reply": text, "draft": draft, "cost": out.get("total_cost_usd")}


def valid_repo(repo):
    return isinstance(repo, str) and re.fullmatch(r"[A-Za-z0-9._-]+/[A-Za-z0-9._-]+", repo) \
        and repo in allowed_repos()


# 画面から実行してよい操作だけを並べる。ここに無いものは弾く。
# gh に渡す引数はこの表から組み立て、リクエストの文字列をそのまま
# コマンド行に流さない (番号は整数、リポジトリは許可リスト照合を通す)。
ACTIONS = {
    "approve": lambda repo, n: ["gh", "pr", "edit", str(n), "-R", repo,
                                "--remove-label", "review-findings"],
    "merge":   lambda repo, n: ["gh", "pr", "merge", str(n), "-R", repo,
                                "--merge", "--delete-branch"],
    "promote": lambda repo, n: ["gh", "issue", "edit", str(n), "-R", repo,
                                "--add-label", "automation"],
    "demote":  lambda repo, n: ["gh", "issue", "edit", str(n), "-R", repo,
                                "--remove-label", "automation"],
}


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=str(DASHBOARD_DIR), **kwargs)

    def log_message(self, fmt, *args):
        pass

    def _denied(self):
        err = access_error(self.headers.get("Host"),
                           self.headers.get("Tailscale-User-Login"))
        if err:
            self._json(403, {"error": err})
            return True
        return False

    def _json(self, code, payload):
        body = json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self._denied():
            return
        parsed = urlparse(self.path)

        if parsed.path == "/api/metrics":
            params = parse_qs(parsed.query)
            repo = params.get("repo", [""])[0]
            cwd = params.get("cwd", [str(Path.home())])[0]
            args = [COLLECT_SCRIPT] + ([repo] if repo else [])
            run_cwd = cwd if Path(cwd).is_dir() else str(Path.home())
            try:
                r = subprocess.run(args, capture_output=True, text=True,
                                   timeout=20, cwd=run_cwd)
                if r.returncode == 0:
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(r.stdout.encode())
                else:
                    self.send_error(500, "collect failed")
            except subprocess.TimeoutExpired:
                self.send_error(504, "collect timeout")
            return

        if parsed.path in ("/api/review", "/api/progress"):
            script = REVIEW_SCRIPT if parsed.path == "/api/review" else PROGRESS_SCRIPT
            try:
                r = subprocess.run([script], capture_output=True,
                                   text=True, timeout=120)
                if r.returncode == 0 and r.stdout.strip():
                    self.send_response(200)
                    self.send_header("Content-Type",
                                     "application/json; charset=utf-8")
                    self.end_headers()
                    self.wfile.write(r.stdout.encode())
                else:
                    self._json(500, {"error": (r.stderr or "no output")[-400:]})
            except subprocess.TimeoutExpired:
                self._json(504, {"error": "GitHub への問い合わせがタイムアウトしました"})
            return

        # レビュー画面はトークンを埋め込んで返す。localhost で開いている
        # 別ページから勝手に操作されないようにするため。
        page = {"/review": "review.html", "/review.html": "review.html",
                "/chat": "chat.html", "/chat.html": "chat.html",
                "/progress": "progress.html", "/progress.html": "progress.html"}.get(parsed.path)
        if page:
            path = DASHBOARD_DIR / page
            if not path.exists():
                self.send_error(404, "%s not found" % page)
                return
            html = (path.read_text(encoding="utf-8")
                    .replace("__UI_TOKEN__", TOKEN)
                    .replace("__REPOS_JSON__", json.dumps(sorted(allowed_repos()))))
            body = html.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return

        super().do_GET()

    def do_POST(self):
        if self._denied():
            return
        post_path = urlparse(self.path).path
        if post_path not in ("/api/action", "/api/chat"):
            self.send_error(404)
            return

        if self.headers.get("X-Harness-Token") != TOKEN:
            self._json(403, {"error": "トークンが一致しません。画面を開き直してください"})
            return

        try:
            length = int(self.headers.get("Content-Length", "0"))
            req = json.loads(self.rfile.read(length) or b"{}")
        except Exception:
            self._json(400, {"error": "リクエストを読めませんでした"})
            return

        if not isinstance(req, dict):
            self._json(400, {"error": "リクエストを読めませんでした"})
            return
        action = req.get("action", "")
        repo = req.get("repo", "")
        number = req.get("number")

        if post_path == "/api/chat":
            self._chat(repo, req.get("messages"))
            return
        if action == "create_issue":
            self._create_issue(repo, req.get("title"), req.get("body"), req.get("label"))
            return
        if action == "add_repo":
            self._add_repo(repo, req.get("create") is True, req.get("public") is True)
            return

        if action not in ACTIONS:
            self._json(400, {"error": "不明な操作: %s" % action})
            return
        if not isinstance(repo, str) or not re.fullmatch(
                r"[A-Za-z0-9._-]+/[A-Za-z0-9._-]+", repo):
            self._json(400, {"error": "リポジトリ名が不正です"})
            return
        if repo not in allowed_repos():
            self._json(403, {"error": "対象外のリポジトリ: %s" % repo})
            return
        if not isinstance(number, int) or number <= 0:
            self._json(400, {"error": "番号が不正です"})
            return

        try:
            r = subprocess.run(ACTIONS[action](repo, number),
                               capture_output=True, text=True, timeout=90)
        except subprocess.TimeoutExpired:
            self._json(504, {"error": "gh がタイムアウトしました"})
            return

        if r.returncode == 0:
            self._json(200, {"ok": True, "output": (r.stdout or "").strip()[-400:]})
        else:
            self._json(500, {"ok": False,
                             "error": (r.stderr or r.stdout or "失敗").strip()[-400:]})


    def _chat(self, repo, messages):
        if not valid_repo(repo):
            self._json(403, {"error": "対象外のリポジトリ: %s" % repo})
            return
        ok = (isinstance(messages, list) and 0 < len(messages) <= 40
              and all(isinstance(m, dict) and m.get("role") in ("user", "assistant")
                      and isinstance(m.get("text"), str) for m in messages)
              and messages[-1]["role"] == "user"
              and sum(len(m["text"]) for m in messages) <= 40000)
        if not ok:
            self._json(400, {"error": "会話が長すぎるか、形式が不正です。新しく始めてください"})
            return
        if not CHAT_SLOTS.acquire(blocking=False):
            self._json(429, {"error": "ほかの相談に答えている最中です。少し待ってから送ってください"})
            return
        try:
            self._json(200, run_chat(repo, messages))
        except subprocess.TimeoutExpired:
            self._json(504, {"error": "claude の返事が時間内に来ませんでした"})
        except Exception as e:
            self._json(502, {"error": str(e)})
        finally:
            CHAT_SLOTS.release()

    def _add_repo(self, repo, create, public):
        # 登録は許可リストを広げる操作なので、許可リストでは絞れない。
        # 名前の形を確かめ、あとは harness-repo add が GitHub 側の権限 (push できるか) を見る
        if not isinstance(repo, str) or not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo) \
                or repo.split("/")[1] in (".", ".."):
            self._json(400, {"error": "owner/repo の形で書いてください"})
            return
        args = [REPO_SCRIPT, "add", repo]
        if create:
            args += ["--create", "--public" if public else "--private"]
        try:
            r = subprocess.run(args, capture_output=True, text=True, timeout=300)
        except subprocess.TimeoutExpired:
            self._json(504, {"error": "登録がタイムアウトしました (clone に時間がかかっている可能性があります)"})
            return
        log = re.sub(r"\x1b\[[0-9;]*m", "", r.stderr or "").strip()
        if r.returncode == 0:
            name = (r.stdout or "").strip().splitlines()[-1:] or [repo]
            allowed_repos(refresh=True)
            self._json(200, {"ok": True, "repo": name[0], "log": log[-1500:]})
        else:
            self._json(400, {"ok": False, "error": log[-400:] or "登録できませんでした"})

    def _create_issue(self, repo, title, body, label):
        if not valid_repo(repo):
            self._json(403, {"error": "対象外のリポジトリ: %s" % repo})
            return
        if not isinstance(title, str) or not title.strip() or len(title) > 200 or "\n" in title:
            self._json(400, {"error": "タイトルは1行・200文字までです"})
            return
        if not isinstance(body, str) or len(body) > 30000:
            self._json(400, {"error": "本文が長すぎます"})
            return
        if label not in ISSUE_LABELS:
            self._json(400, {"error": "ラベルは idea か automation です"})
            return
        if label == "idea":  # まだ無いリポジトリでも作れるように (あれば何もしない)
            subprocess.run(["gh", "label", "create", "idea", "-R", repo, "--color", "FBCA04",
                            "--description", "思いつき置き場"], capture_output=True, timeout=30)
        body = body.rstrip() + "\n\n---\n（ダッシュボードのチャットから作成）\n"
        try:
            # --title=値 の形で渡す。"-" で始まるタイトルをオプションと取り違えさせない
            r = subprocess.run(["gh", "issue", "create", "-R", repo, "--title=" + title.strip(),
                                "--label=" + label, "--body-file", "-"],
                               input=body, capture_output=True, text=True, timeout=60)
        except subprocess.TimeoutExpired:
            self._json(504, {"error": "gh がタイムアウトしました"})
            return
        if r.returncode == 0:
            self._json(200, {"ok": True, "url": (r.stdout or "").strip().splitlines()[-1:][0]
                             if (r.stdout or "").strip() else ""})
        else:
            self._json(500, {"ok": False, "error": (r.stderr or r.stdout or "失敗").strip()[-400:]})


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    # /api/review は GitHub への問い合わせで数十秒かかることがある。
    # 1本ずつ捌くと、その間スマホから開いた画面が固まる。
    daemon_threads = True
    # launchd の KeepAlive で再起動したとき、直前のソケットが残っていても bind できるように
    allow_reuse_address = True


with Server(("127.0.0.1", PORT), Handler) as httpd:
    print("🚀 Harness Dashboard", flush=True)
    print("   メトリクス : http://localhost:%d/" % PORT)
    print("   レビュー   : http://localhost:%d/review" % PORT)
    print("   進捗       : http://localhost:%d/progress" % PORT)
    print("   相談       : http://localhost:%d/chat" % PORT)
    for h in sorted(REMOTE_HOSTS):
        print("   Tailscale  : https://%s/ (許可: %s)" % (h, " ".join(sorted(ALLOWED_LOGINS)) or "なし"))
    print("   停止: Ctrl+C", flush=True)
    httpd.serve_forever()
PYEOF
)

# 静的ファイルはリポジトリ側を正として毎回配り直す
mkdir -p "$DASHBOARD_DIR"
cp "$HARNESS_ROOT/web/index.html" "$DASHBOARD_DIR/index.html" \
  || harness_die "$HARNESS_ROOT/web/index.html が見つかりません"
cp "$HARNESS_ROOT/web/review.html" "$DASHBOARD_DIR/review.html" \
  || harness_die "$HARNESS_ROOT/web/review.html が見つかりません"
cp "$HARNESS_ROOT/web/progress.html" "$DASHBOARD_DIR/progress.html" \
  || harness_die "$HARNESS_ROOT/web/progress.html が見つかりません"
cp "$HARNESS_ROOT/web/chat.html" "$DASHBOARD_DIR/chat.html" \
  || harness_die "$HARNESS_ROOT/web/chat.html が見つかりません"

# チャット欄が読む clone は nightly と同じ場所 (config.sh の REPOS_DIR)
CHAT_REPOS_DIR=$(
  REPOS_DIR=""
  # shellcheck source=/dev/null
  [ -f "$HARNESS_DIR/nightly/config.sh" ] && . "$HARNESS_DIR/nightly/config.sh" >/dev/null 2>&1
  printf '%s' "${REPOS_DIR:-$HOME/repos}"
)

COLLECT_SCRIPT="$(command -v harness-collect-metrics || echo "$HARNESS_ROOT/bin/harness-collect-metrics.sh")"
REVIEW_SCRIPT="$HARNESS_ROOT/bin/harness-review-data.sh"
PROGRESS_SCRIPT="$HARNESS_ROOT/bin/harness-progress-data.sh"
REPO_SCRIPT="$HARNESS_ROOT/bin/harness-repo.sh"

# 画面から GitHub を操作できるので、同じ localhost の別ページから
# 勝手に叩かれないよう、起動ごとのトークンを要求する。
UI_TOKEN=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')
ALLOWED_REPOS=$("$REVIEW_SCRIPT" --repos 2>/dev/null | tr '\n' ' ')
# 空でも起動する (進捗画面の「リポジトリを追加」から最初の1つを登録できる)
if [ -n "$(printf '%s' "$ALLOWED_REPOS" | tr -d ' ')" ]; then
  echo "   対象リポジトリ: $ALLOWED_REPOS"
else
  echo "   対象リポジトリ: まだありません (harness-repo add owner/repo か、進捗画面から登録)"
fi

# Tailscale 経由で開けるようにする。名前と持ち主は tailscale から取るので、
# 普段は設定不要。tailscale が無い・止まっているときは localhost だけになる。
# 上書きしたいときは env.sh に HARNESS_DASHBOARD_HOSTS / HARNESS_DASHBOARD_LOGINS。
tailscale_cli() {
  if command -v tailscale >/dev/null 2>&1; then
    command -v tailscale
  elif [ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]; then
    echo /Applications/Tailscale.app/Contents/MacOS/Tailscale
  fi
}
REMOTE_HOSTS="${HARNESS_DASHBOARD_HOSTS:-}"
ALLOWED_LOGINS="${HARNESS_DASHBOARD_LOGINS:-}"
if [ -z "$REMOTE_HOSTS" ] || [ -z "$ALLOWED_LOGINS" ]; then
  ts=$(tailscale_cli)
  if [ -n "$ts" ] && ts_json=$("$ts" status --json 2>/dev/null); then
    [ -n "$REMOTE_HOSTS" ] || REMOTE_HOSTS=$(printf '%s' "$ts_json" \
      | jq -r '.Self.DNSName // empty | sub("\\.$"; "")' 2>/dev/null)
    # 開けるのはこのマシンの持ち主の端末だけ。tailnet を共有している他人や
    # タグ付きの端末 (サーバー類) からは開けない
    [ -n "$ALLOWED_LOGINS" ] || ALLOWED_LOGINS=$(printf '%s' "$ts_json" \
      | jq -r '.User[(.Self.UserID|tostring)].LoginName // empty' 2>/dev/null)
  fi
fi

# 埋まっていると launchd が延々と再起動するだけなので、理由をはっきり出して止まる
if lsof -nP -iTCP:"$PORT" -sTCP:LISTEN >/dev/null 2>&1; then
  harness_die "ポート $PORT は別のプロセスが使っています (lsof -nP -iTCP:$PORT -sTCP:LISTEN)。HARNESS_DASHBOARD_PORT で変えてください"
fi

PORT="$PORT" \
DASHBOARD_DIR="$DASHBOARD_DIR" \
COLLECT_SCRIPT="$COLLECT_SCRIPT" \
REVIEW_SCRIPT="$REVIEW_SCRIPT" \
PROGRESS_SCRIPT="$PROGRESS_SCRIPT" \
REPO_SCRIPT="$REPO_SCRIPT" \
CHAT_REPOS_DIR="$CHAT_REPOS_DIR" \
CHAT_MODEL="${HARNESS_CHAT_MODEL:-sonnet}" \
UI_TOKEN="$UI_TOKEN" \
ALLOWED_REPOS="$ALLOWED_REPOS" \
REMOTE_HOSTS="$REMOTE_HOSTS" \
ALLOWED_LOGINS="$ALLOWED_LOGINS" \
  exec python3 -c "$SERVER_PY"
