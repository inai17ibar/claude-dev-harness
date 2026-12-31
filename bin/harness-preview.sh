#!/bin/bash
# harness-preview.sh — PR やブランチを Mac mini でビルドし、Tailscale の URL で見られるようにする。
#
# 使い方:
#   harness-preview start owner/repo [--pr N [--comment] | --ref BRANCH]   既定ブランチなら省略
#                                      --comment: 用意できたら (失敗したら) PR にコメントする
#   harness-preview stop PORT
#   harness-preview list                                       JSON
#
# ビルドと起動の手順は、リポジトリの .harness/preview.json (レシピ) に書く。
# ~/.claude-harness/previews/recipes/<名前>.json があればそちらを優先する。
#
#   {"kind": "web",                       ← アプリを起動して見せる
#    "setup": ["npm ci"], "build": ["npm run build"],
#    "start": "npx next start -p $PORT",  ← 127.0.0.1:$PORT で待ち受けること
#    "ready_path": "/", "env_files": [".env.local"]}
#
#   {"kind": "file",                      ← ビルドしたファイルを配る (APK など)
#    "build": ["./gradlew assembleDebug"],
#    "files": ["app/build/outputs/apk/debug/app-debug.apk"]}
#
#   iOS は file で .ipa を配る (ビルドは bin/harness-ios-build.sh)。.ipa があると、
#   一覧のページに iPhone からそのままインストールするボタン (itms-services) が出る。
#
# ビルド (setup と build) は同時に 1 つずつ。nightly が PR を続けて作ると、
# 残りは前のビルドが終わるのを待つ。
# 1 つのプレビューが 1 つの枠 (HARNESS_PREVIEW_PORTS、既定 9001 9002 9003) を使う。
#   https://<マシン>.ts.net:<枠>/  ← tailscale serve
#     → 127.0.0.1:<枠+10000>       ← 持ち主の Tailscale ログインだけ通す中継
#       → 127.0.0.1:<枠+20000>     ← アプリ ($PORT)
# 枠ごとに監督プロセスが 1 つ付き、止めるとき (stop・期限・アプリが落ちた) に
# tailscale serve・アプリ・worktree を片付ける。
#
# ビルドするのは PR のコードそのもの。nightly のエージェントと同じく、自分のリポジトリ
# だけを前提にしている。フォークからの PR は扱わない。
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
SELF="$HARNESS_ROOT/bin/harness-preview.sh"
# shellcheck source=../lib/common.sh
. "$HARNESS_ROOT/lib/common.sh"

# JAVA_HOME など、ビルドに要る環境は nightly と同じ env.sh から
if [ -f "$HARNESS_DIR/env.sh" ]; then
  # shellcheck source=/dev/null
  . "$HARNESS_DIR/env.sh"
fi

harness_require python3
harness_require git

PREVIEW_REPOS_DIR=$(
  REPOS_DIR=""
  # shellcheck source=/dev/null
  [ -f "$HARNESS_DIR/nightly/config.sh" ] && . "$HARNESS_DIR/nightly/config.sh" >/dev/null 2>&1
  printf '%s' "${REPOS_DIR:-$HOME/repos}"
)

case "${1:-}" in
  _supervise|start|stop|list) ;;
  *) sed -n '2,9p' "$SELF" | sed 's/^# \{0,1\}//' >&2; exit 2 ;;
esac

if [ "$1" != "list" ]; then
  harness_tailscale_identity
fi

PY=$(cat << 'PYEOF'
import fcntl, glob as globmod, html, http.client, http.server, json, os, plistlib, re, shutil, signal
import socketserver, subprocess, sys, threading, time, zipfile
from datetime import datetime
from pathlib import Path
from urllib.parse import quote, unquote

HARNESS_DIR = Path(os.environ["HARNESS_DIR"])
PDIR = Path(os.environ.get("HARNESS_PREVIEW_DIR") or HARNESS_DIR / "previews")
REPOS_DIR = Path(os.environ["PREVIEW_REPOS_DIR"])
PORTS = [int(p) for p in (os.environ.get("HARNESS_PREVIEW_PORTS") or "9001 9002 9003").split()]
TTL = float(os.environ.get("HARNESS_PREVIEW_TTL_HOURS") or "12") * 3600
BUILD_TIMEOUT = int(os.environ.get("HARNESS_PREVIEW_BUILD_TIMEOUT") or "1200")
TS = os.environ.get("TS_CLI", "")
HOSTS = set(os.environ.get("HARNESS_TS_HOSTS", "").split())
LOGINS = set(os.environ.get("HARNESS_TS_LOGINS", "").split())
SELF = os.environ["SELF"]
REPO_RE = re.compile(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+")
REF_RE = re.compile(r"[A-Za-z0-9._/-]+")
LIVE = {"queued", "building", "running"}


def now():
    return datetime.now().astimezone().isoformat(timespec="seconds")


def die(msg, code=1):
    print(json.dumps({"ok": False, "error": msg}, ensure_ascii=False))
    sys.exit(code)


def slot_dir(port):
    return PDIR / str(port)


def read_meta(port):
    try:
        return json.loads((slot_dir(port) / "meta.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def write_meta(port, meta):
    d = slot_dir(port)
    d.mkdir(parents=True, exist_ok=True)
    tmp = d / "meta.json.tmp"
    tmp.write_text(json.dumps(meta, ensure_ascii=False), encoding="utf-8")
    tmp.replace(d / "meta.json")


def pid_alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except (OSError, ValueError, TypeError):
        return False


def effective(meta):
    """監督プロセスが死んでいるのに途中の状態のままなら、落ちたものとして扱う。"""
    if meta and meta.get("state") in LIVE and meta.get("state") != "queued" \
            and not pid_alive(meta.get("pid")):
        meta = dict(meta, state="failed", error=meta.get("error") or "監督プロセスが止まっています")
    return meta


def log_tail(port, n=40):
    try:
        lines = (slot_dir(port) / "build.log").read_text(encoding="utf-8", errors="replace").splitlines()
        return "\n".join(lines[-n:])
    except OSError:
        return ""


def git(clone, *args, timeout=300):
    return subprocess.run(["git", "-C", str(clone)] + list(args), capture_output=True,
                          text=True, timeout=timeout)


def recipe_source(repo):
    """レシピの在りか。上書き用のファイル、なければ clone の既定ブランチ。"""
    name = repo.split("/")[1]
    override = PDIR / "recipes" / ("%s.json" % name)
    if override.is_file():
        return "override"
    clone = REPOS_DIR / name
    if (clone / ".git").exists() and git(clone, "cat-file", "-e",
                                         "refs/remotes/origin/HEAD:.harness/preview.json",
                                         timeout=10).returncode == 0:
        return "repo"
    return None


# ---- list / stop ---------------------------------------------------------
def cmd_list(repos):
    slots = []
    for p in PORTS:
        m = effective(read_meta(p))
        if m:
            m["log"] = log_tail(p)
            slots.append(m)
    enabled = {r: recipe_source(r) for r in repos if REPO_RE.fullmatch(r)}
    print(json.dumps({"ports": PORTS, "slots": slots,
                      "enabled": sorted(r for r, s in enabled.items() if s)}, ensure_ascii=False))


def stop_slot(port, wait=20):
    m = read_meta(port)
    if not m:
        return False
    pid = m.get("pid")
    if m.get("state") in LIVE and pid_alive(pid):
        try:
            os.kill(int(pid), signal.SIGTERM)
        except OSError:
            pass
        end = time.time() + wait
        while time.time() < end and pid_alive(pid):
            time.sleep(0.3)
    m = read_meta(port) or m
    if m.get("state") in LIVE:
        write_meta(port, dict(m, state="stopped", finished=now()))
    return True


def cmd_stop(port):
    if port not in PORTS:
        die("枠ではありません: %s" % port)
    if not stop_slot(port):
        die("この枠にはプレビューがありません")
    print(json.dumps({"ok": True, "port": port}))


# ---- start ---------------------------------------------------------------
def cmd_start(repo, pr, ref, comment=False):
    if not REPO_RE.fullmatch(repo) or repo.split("/")[1] in (".", ".."):
        die("owner/repo の形で指定してください")
    clone = REPOS_DIR / repo.split("/")[1]
    if not (clone / ".git").exists():
        die("clone がありません: %s (harness-repo add %s)" % (clone, repo))
    if pr is not None:
        r = subprocess.run(["gh", "pr", "view", str(pr), "-R", repo, "--json",
                            "number,title,headRefName,isCrossRepository,state"],
                           capture_output=True, text=True, timeout=60)
        if r.returncode != 0:
            die("PR を取れませんでした: %s" % (r.stderr or r.stdout).strip()[-200:])
        info = json.loads(r.stdout)
        if info.get("isCrossRepository"):
            die("フォークからの PR はプレビューしません")
        target = {"pr": pr, "fetch": "pull/%d/head" % pr,
                  "label": "PR #%d" % pr, "title": info.get("title", ""),
                  "branch": info.get("headRefName", "")}
    else:
        if ref is None:
            head = git(clone, "symbolic-ref", "--short", "refs/remotes/origin/HEAD", timeout=10)
            ref = head.stdout.strip().split("/", 1)[-1] if head.returncode == 0 else "main"
        if not REF_RE.fullmatch(ref) or ref.startswith("-") or ".." in ref:
            die("ブランチ名が不正です")
        target = {"ref": ref, "fetch": ref, "label": ref, "title": "", "branch": ref}

    PDIR.mkdir(parents=True, exist_ok=True)
    with open(PDIR / ".lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        metas = {p: effective(read_meta(p)) for p in PORTS}
        same = [p for p, m in metas.items() if m and m["repo"] == repo
                and m["target"].get("fetch") == target["fetch"]]
        free = [p for p, m in metas.items() if not m or m["state"] not in LIVE]
        if same:
            port = same[0]
        elif free:
            port = free[0]
        else:  # 枠が埋まっていたら、いちばん古いものを止める
            port = min(PORTS, key=lambda p: metas[p].get("created", ""))
        stop_slot(port)
        d = slot_dir(port)
        d.mkdir(parents=True, exist_ok=True)
        (d / "build.log").write_text("", encoding="utf-8")
        meta = {"port": port, "repo": repo, "target": target, "state": "queued",
                "created": now(), "url": None, "error": None, "pid": None,
                "comment": bool(comment and pr is not None)}
        write_meta(port, meta)
        with open(d / "build.log", "ab") as log:
            p = subprocess.Popen([SELF, "_supervise", str(port)], stdin=subprocess.DEVNULL,
                                 stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        meta["pid"] = p.pid
        write_meta(port, meta)
    print(json.dumps(dict(meta, ok=True), ensure_ascii=False))


# ---- 監督プロセス ----------------------------------------------------------
STOP = threading.Event()
CHILD = {"p": None}


def on_term(signum, frame):
    STOP.set()
    kill_group(CHILD["p"])


def kill_group(p, grace=5):
    if not p or p.poll() is not None:
        return
    try:
        os.killpg(p.pid, signal.SIGTERM)
    except OSError:
        return
    end = time.time() + grace
    while time.time() < end and p.poll() is None:
        time.sleep(0.2)
    if p.poll() is None:
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except OSError:
            pass


def say(msg):
    print("[%s] %s" % (time.strftime("%H:%M:%S"), msg), flush=True)


class Fail(Exception):
    pass


def access_error(host_header, login):
    host = (host_header or "").strip().lower()
    host = host.split("]")[0] + "]" if host.startswith("[") else host.rsplit(":", 1)[0]
    if host in ("localhost", "127.0.0.1"):
        return None
    if host in HOSTS:
        if login and login in LOGINS:
            return None
        return "この端末のユーザー (%s) には開く権限がありません" % (login or "不明")
    return "想定外のホスト名です: %s" % (host or "(なし)")


HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te",
       "trailers", "transfer-encoding", "upgrade", "host"}


def make_proxy(app_port, files, meta):
    class Proxy(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *a):
            pass

        def _plain(self, code, text):
            body = text.encode()
            self.send_response(code)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _handle(self):
            err = access_error(self.headers.get("Host"), self.headers.get("Tailscale-User-Login"))
            if err:
                return self._plain(403, err)
            if files is not None:
                return self._files()
            if self.headers.get("Upgrade"):
                return self._plain(501, "WebSocket はプレビューでは使えません")
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else None
            headers = {k: v for k, v in self.headers.items()
                       if k.lower() not in HOP and not k.lower().startswith("tailscale-")}
            headers["Host"] = "127.0.0.1:%d" % app_port
            headers["X-Forwarded-Host"] = self.headers.get("Host", "")
            headers["X-Forwarded-Proto"] = "https"
            # アプリには 127.0.0.1 で開かれたように見せる。Origin を確かめるアプリ
            # (CSRF 対策) が、プレビューの URL からの POST を弾かないように。
            # 書き換えるのはこのプレビュー自身の URL から来たものだけ。よそのサイトの
            # Origin はそのまま渡し、アプリに弾かせる
            if headers.get("Origin") == "https://" + self.headers.get("Host", ""):
                headers["Origin"] = "http://127.0.0.1:%d" % app_port
            try:
                conn = http.client.HTTPConnection("127.0.0.1", app_port, timeout=300)
                conn.request(self.command, self.path, body=body, headers=headers)
                resp = conn.getresponse()
            except OSError as e:
                return self._plain(502, "アプリに届きませんでした: %s" % e)
            self.send_response(resp.status, resp.reason)
            for k, v in resp.getheaders():
                if k.lower() not in HOP and k.lower() != "content-length":
                    self.send_header(k, v)
            no_body = self.command == "HEAD" or resp.status in (204, 304) or resp.status < 200
            clen = resp.getheader("Content-Length")
            if no_body:
                if clen is not None:
                    self.send_header("Content-Length", clen)
                self.end_headers()
            elif clen is not None:
                self.send_header("Content-Length", clen)
                self.end_headers()
                while True:
                    chunk = resp.read(65536)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
            else:
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                while True:
                    chunk = resp.read1(65536) if hasattr(resp, "read1") else resp.read(65536)
                    if not chunk:
                        break
                    self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                    self.wfile.flush()
                self.wfile.write(b"0\r\n\r\n")
            conn.close()

        def _base(self):
            return "https://%s" % self.headers.get("Host", "")

        def _files(self):
            path = unquote(self.path.split("?", 1)[0])
            if path in ("/", ""):
                def row(i, f):
                    li = '<li><a href="/files/%d/%s">%s</a> <small>%.1f MB</small>' \
                         % (i, quote(f.name), html.escape(f.name), f.stat().st_size / 1e6)
                    if f.suffix == ".ipa" and ios_info(f):
                        man = quote("%s/manifest/%d.plist" % (self._base(), i), safe="")
                        li += ('<br><a href="itms-services://?action=download-manifest&amp;url=%s" '
                               'style="display:inline-block;margin:8px 0;padding:10px 16px;'
                               'background:#0a84ff;color:#fff;border-radius:8px;text-decoration:none">'
                               'iPhone にインストール</a><br><small style="color:#666">iPhone の Safari で開いてください。'
                               'ホーム画面にアプリが現れます。開発用の署名なので、登録済みの端末にだけ入ります</small>') % man
                    return li + "</li>"
                rows = "".join(row(i, f) for i, f in enumerate(files))
                page = ("<!DOCTYPE html><meta charset=utf-8><meta name=viewport "
                        "content='width=device-width,initial-scale=1'><title>%s</title>"
                        "<body style='font-family:-apple-system,sans-serif;padding:20px'>"
                        "<h1 style='font-size:18px'>%s %s</h1><ul style='font-size:17px;line-height:2'>%s</ul>"
                        "<p style='color:#666;font-size:13px'>%s ビルド</p>"
                        % (html.escape(meta["repo"]), html.escape(meta["repo"]),
                           html.escape(meta["target"]["label"]), rows, html.escape(meta.get("sha", "")[:7])))
                return self._plain_html(page)
            m = re.fullmatch(r"/manifest/(\d+)\.plist", path)
            if m and int(m.group(1)) < len(files) and ios_info(files[int(m.group(1))]):
                i = int(m.group(1))
                f, info = files[i], ios_info(files[i])
                body = plistlib.dumps({"items": [{
                    "assets": [{"kind": "software-package",
                                "url": "%s/files/%d/%s" % (self._base(), i, quote(f.name))}],
                    "metadata": {"bundle-identifier": info["bundle_id"],
                                 "bundle-version": info["version"],
                                 "kind": "software", "title": info["title"]}}]})
                self.send_response(200)
                self.send_header("Content-Type", "application/xml")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if self.command != "HEAD":
                    self.wfile.write(body)
                return
            m = re.fullmatch(r"/files/(\d+)/[^/]+", path)
            if not m or int(m.group(1)) >= len(files):
                return self._plain(404, "ありません")
            f = files[int(m.group(1))]
            ctype = "application/vnd.android.package-archive" if f.suffix == ".apk" \
                else "application/octet-stream"
            self.send_response(200)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(f.stat().st_size))
            self.send_header("Content-Disposition", "attachment; filename=\"%s\"" % f.name)
            self.end_headers()
            if self.command != "HEAD":
                with open(f, "rb") as fh:
                    shutil.copyfileobj(fh, self.wfile)

        def _plain_html(self, page):
            body = page.encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)

        do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = do_OPTIONS = _handle

    class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
        daemon_threads = True
        allow_reuse_address = True

        def server_bind(self):
            # HTTPServer は bind のたびに socket.getfqdn() で逆引きする。名前解決の
            # 設定によってはこれが 35 秒かかり、その間 listen しない (Mac mini で実測)
            socketserver.TCPServer.server_bind(self)
            self.server_name, self.server_port = self.server_address[:2]

    return Server, Proxy


_IOS = {}


def ios_info(f):
    """.ipa の中の Info.plist から、インストールの manifest に書く値を読む。"""
    if f.suffix != ".ipa":
        return None
    if f not in _IOS:
        info = None
        try:
            with zipfile.ZipFile(f) as z:
                names = [n for n in z.namelist()
                         if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n)]
                if names:
                    d = plistlib.loads(z.read(names[0]))
                    info = {"bundle_id": d.get("CFBundleIdentifier", ""),
                            "version": str(d.get("CFBundleShortVersionString") or d.get("CFBundleVersion") or "1"),
                            "title": d.get("CFBundleDisplayName") or d.get("CFBundleName") or f.stem}
                    if not info["bundle_id"]:
                        info = None
        except (OSError, zipfile.BadZipFile, ValueError, plistlib.InvalidFileException):
            info = None
        _IOS[f] = info
    return _IOS[f]


def pr_comment(meta, text):
    """--comment で始めたプレビューの結果を PR に書く。公開リポジトリには URL を書かない
    (Tailscale のマシン名が分かる)。"""
    if not meta.get("comment") or not meta["target"].get("pr"):
        return
    try:
        r = subprocess.run(["gh", "repo", "view", meta["repo"], "--json", "isPrivate",
                            "--jq", ".isPrivate"], capture_output=True, text=True, timeout=30)
        private = r.stdout.strip() == "true"
        if not private:
            text = re.sub(r"https://\S+", "（ダッシュボードの進捗画面から開けます）", text)
        subprocess.run(["gh", "pr", "comment", str(meta["target"]["pr"]), "-R", meta["repo"],
                        "--body-file", "-"], input=text + "\n\n🤖 Claude Dev Harness のプレビュー",
                       capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.TimeoutExpired):
        say("PR にコメントできませんでした")


def run_step(cmd, cwd, env, deadline):
    say("$ " + cmd)
    p = subprocess.Popen(["/bin/bash", "-c", cmd], cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                         stdout=sys.stdout, stderr=subprocess.STDOUT, start_new_session=True)
    CHILD["p"] = p
    while p.poll() is None:
        if STOP.is_set():
            kill_group(p)
            raise Fail("止めました")
        if time.time() > deadline:
            kill_group(p)
            raise Fail("ビルドが %d 秒で終わりませんでした" % BUILD_TIMEOUT)
        time.sleep(0.5)
    CHILD["p"] = None
    if p.returncode != 0:
        raise Fail("失敗しました (終了コード %d): %s" % (p.returncode, cmd))


def load_recipe(repo, src):
    override = PDIR / "recipes" / ("%s.json" % repo.split("/")[1])
    path = override if override.is_file() else src / ".harness" / "preview.json"
    if not path.is_file():
        raise Fail("レシピがありません (.harness/preview.json)。README の「プレビュー」を参照")
    try:
        r = json.loads(path.read_text(encoding="utf-8"))
    except ValueError as e:
        raise Fail("レシピの JSON が読めません: %s" % e)
    strs = lambda k: isinstance(r.get(k, []), list) and all(isinstance(x, str) for x in r.get(k, []))
    if r.get("kind") not in ("web", "file") or not strs("setup") or not strs("build") \
            or not strs("env_files"):
        raise Fail("レシピの形が不正です (kind は web か file、setup / build は文字列の配列)")
    if r["kind"] == "web" and not isinstance(r.get("start"), str):
        raise Fail("web のレシピには start が要ります")
    if r["kind"] == "file" and not (isinstance(r.get("files"), list) and r["files"]
                                    and all(isinstance(x, str) for x in r["files"])):
        raise Fail("file のレシピには files が要ります")
    say("レシピ: %s" % ("~/.claude-harness/previews/recipes" if path == override else ".harness/preview.json"))
    return r


def inside(base, rel):
    p = (base / rel).resolve()
    return p if str(p).startswith(str(base.resolve()) + os.sep) else None


def supervise(port):
    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, on_term)
    meta = read_meta(port)
    meta.update(pid=os.getpid(), state="building", started=now())
    write_meta(port, meta)
    repo = meta["repo"]
    clone = REPOS_DIR / repo.split("/")[1]
    src = slot_dir(port) / "src"
    proxy_port, app_port = port + 10000, port + 20000
    host = sorted(HOSTS)[0] if HOSTS else None
    url = "https://%s:%d/" % (host, port) if (host and TS) else "http://127.0.0.1:%d/" % proxy_port
    app = server = None
    served = False
    final = {"state": "stopped"}
    try:
        say("%s %s を取ってきます" % (repo, meta["target"]["label"]))
        r = git(clone, "fetch", "--quiet", "origin", meta["target"]["fetch"])
        if r.returncode != 0:
            raise Fail("git fetch に失敗: %s" % r.stderr.strip()[-200:])
        sha = git(clone, "rev-parse", "FETCH_HEAD", timeout=10).stdout.strip()
        meta["sha"] = sha
        write_meta(port, meta)
        if src.exists():
            git(clone, "worktree", "remove", "--force", str(src))
            shutil.rmtree(src, ignore_errors=True)
        git(clone, "worktree", "prune")
        r = git(clone, "worktree", "add", "--detach", str(src), sha)
        if r.returncode != 0:
            raise Fail("worktree を作れません: %s" % r.stderr.strip()[-200:])
        say("%s を %s に展開しました" % (sha[:7], src))

        recipe = load_recipe(repo, src)
        for rel in recipe.get("env_files", []):
            s, t = inside(clone, rel), inside(src, rel)
            if s and t and s.is_file():
                t.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(s, t)
                say("%s を clone から写しました" % rel)
        # レシピから harness-ios-build などを名前で呼べるように (launchd や nightly の PATH は短い)
        path = os.pathsep.join([str(Path.home() / ".local" / "bin"), os.environ.get("PATH", "")])
        env = dict(os.environ, PORT=str(app_port), HOST="127.0.0.1", HARNESS_PREVIEW="1",
                   HARNESS_PREVIEW_URL=url, PATH=path)
        # ビルドは同時に 1 つずつ (Mac mini では nightly のエージェントも動いている)
        with open(PDIR / ".build-lock", "w") as build_lock:
            waited = False
            while True:
                try:
                    fcntl.flock(build_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    if not waited:
                        say("ほかのプレビューのビルドが終わるのを待っています")
                        waited = True
                    if STOP.is_set():
                        raise Fail("止めました")
                    time.sleep(1)
            deadline = time.time() + BUILD_TIMEOUT
            for cmd in recipe.get("setup", []) + recipe.get("build", []):
                run_step(cmd, src, env, deadline)

        files = None
        if recipe["kind"] == "file":
            files = []
            for pat in recipe["files"]:
                for f in sorted(globmod.glob(str(src / pat))):
                    if inside(src, os.path.relpath(f, src)) and Path(f).is_file():
                        files.append(Path(f))
            if not files:
                raise Fail("ビルドしたはずのファイルがありません: %s" % ", ".join(recipe["files"]))
            meta["files"] = [f.name for f in files]
        else:
            say("$ " + recipe["start"])
            app = subprocess.Popen(["/bin/bash", "-c", recipe["start"]], cwd=src, env=env,
                                   stdin=subprocess.DEVNULL, stdout=sys.stdout,
                                   stderr=subprocess.STDOUT, start_new_session=True)
            CHILD["p"] = app
            ready_at = time.time() + int(recipe.get("ready_timeout", 180))
            path = recipe.get("ready_path", "/")
            while True:
                if STOP.is_set():
                    raise Fail("止めました")
                if app.poll() is not None:
                    raise Fail("アプリが起動中に止まりました (終了コード %s)" % app.returncode)
                try:
                    c = http.client.HTTPConnection("127.0.0.1", app_port, timeout=5)
                    c.request("GET", path)
                    c.getresponse().read()
                    break
                except OSError:
                    pass
                if time.time() > ready_at:
                    raise Fail("アプリが %s で応答しません" % path)
                time.sleep(1)

        Server, Proxy = make_proxy(app_port, files, meta)
        server = Server(("127.0.0.1", proxy_port), Proxy)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        if TS and host:
            r = subprocess.run([TS, "serve", "--bg", "--https=%d" % port,
                                "http://127.0.0.1:%d" % proxy_port],
                               capture_output=True, text=True, timeout=30)
            if r.returncode != 0:
                raise Fail("tailscale serve に失敗: %s" % (r.stderr or r.stdout).strip()[-200:])
            served = True
        meta.update(state="running", url=url, ready=now())
        write_meta(port, meta)
        say("公開しました: %s" % url)
        names = meta.get("files") or []
        how = ("iPhone の Safari で開き、「iPhone にインストール」を押してください。"
               if any(n.endswith(".ipa") for n in names) else
               "Android の端末で開き、APK をダウンロードしてインストールしてください。"
               if any(n.endswith(".apk") for n in names) else
               "Tailscale につないだ端末のブラウザで開けます。")
        pr_comment(meta, "### 🔍 プレビューを用意しました\n\n%s\n\n%s\n\n"
                         "`%s` をビルドしたものです。%g 時間たつか、ほかのプレビューに枠を譲ると閉じます。"
                         "ダッシュボードの進捗画面から作り直せます。"
                   % (url, how, meta.get("sha", "")[:7], TTL / 3600))

        until = time.time() + TTL
        while not STOP.is_set():
            if app is not None and app.poll() is not None:
                raise Fail("アプリが止まりました (終了コード %s)" % app.returncode)
            if time.time() > until:
                say("期限 (%g 時間) が来たので止めます" % (TTL / 3600))
                final = {"state": "stopped", "error": "期限切れで止めました"}
                break
            STOP.wait(2)
    except Fail as e:
        say("❌ %s" % e)
        final = {"state": "stopped" if STOP.is_set() else "failed",
                 "error": None if STOP.is_set() else str(e)}
        # 公開する前に失敗したときだけ。ログは PR に貼らない (秘密が混じりうる)
        if final["state"] == "failed" and meta.get("state") != "running":
            pr_comment(meta, "### ⚠️ プレビューのビルドに失敗しました\n\n%s\n\n"
                             "ログはダッシュボードの進捗画面で見られます。" % e)
    except Exception as e:  # 片付けは必ずやる
        say("❌ %r" % e)
        final = {"state": "failed", "error": repr(e)[-300:]}
    finally:
        if served:
            subprocess.run([TS, "serve", "--https=%d" % port, "off"], capture_output=True, timeout=30)
        kill_group(app)
        kill_group(CHILD["p"])
        if server:
            server.shutdown()
        git(clone, "worktree", "remove", "--force", str(src))
        shutil.rmtree(src, ignore_errors=True)
        git(clone, "worktree", "prune")
        meta = read_meta(port) or meta
        meta.update(final, url=None, finished=now())
        write_meta(port, meta)
        say("片付けました")


args = sys.argv[1:]
cmd = args.pop(0)
if cmd == "list":
    cmd_list(args)
elif cmd == "stop":
    try:
        cmd_stop(int(args[0]))
    except (IndexError, ValueError):
        die("使い方: harness-preview stop PORT", 2)
elif cmd == "_supervise":
    supervise(int(args[0]))
else:
    usage = "使い方: harness-preview start owner/repo [--pr N [--comment] | --ref BRANCH]"
    if not args:
        die(usage, 2)
    repo, pr, ref = args[0], None, None
    rest = args[1:]
    comment = rest[-1:] == ["--comment"]
    if comment:
        rest = rest[:-1]
    if rest[:1] == ["--pr"] and len(rest) == 2 and rest[1].isdigit() and int(rest[1]) > 0:
        pr = int(rest[1])
    elif rest[:1] == ["--ref"] and len(rest) == 2 and not comment:
        ref = rest[1]
    elif rest or comment:
        die(usage, 2)
    cmd_start(repo, pr, ref, comment)
PYEOF
)

if [ "$1" = "list" ] && [ $# -eq 1 ]; then
  # 引数が無ければ、登録済みのリポジトリのうちレシピがあるものを調べる
  # shellcheck disable=SC2046
  set -- list $("$HARNESS_ROOT/bin/harness-review-data.sh" --repos 2>/dev/null)
fi

HARNESS_DIR="$HARNESS_DIR" PREVIEW_REPOS_DIR="$PREVIEW_REPOS_DIR" SELF="$SELF" \
TS_CLI="${HARNESS_TS_CLI-$(harness_tailscale_cli)}" \
HARNESS_TS_HOSTS="${HARNESS_TS_HOSTS:-}" HARNESS_TS_LOGINS="${HARNESS_TS_LOGINS:-}" \
  exec python3 -c "$PY" "$@"
