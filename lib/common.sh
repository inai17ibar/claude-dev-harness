#!/bin/bash
# common.sh — 全スクリプト共通のユーティリティ。
#
# 制約: macOS 標準の /bin/bash は 3.2 なので、bash 4+ 専用の機能
# (wait -n, declare -A, ${var^^}, mapfile など) は使わない。
# Homebrew の bash 5 は /usr/local/bin にある x86_64 ビルドで、
# arm64 環境では別の問題を招くため依存しない (docs/troubleshooting.md 参照)。

# ---- 既定値 -------------------------------------------------------------
HARNESS_DIR="${CLAUDE_HARNESS_DIR:-$HOME/.claude-harness}"
WORKTREES_BASE="${WORKTREES_BASE:-$HOME/worktrees}"
# shellcheck disable=SC2034  # 読み込む側のスクリプトで使う
LOG_DIR="$HARNESS_DIR/logs"
CLAUDE_MODEL="${CLAUDE_MODEL:-claude-opus-5}"
# 1 エージェントの上限秒数。0 で無制限。応答不能なエージェントが
# 並行枠を占有し続けるのを防ぐ。
AGENT_TIMEOUT="${AGENT_TIMEOUT:-3600}"

# ---- 対象リポジトリ ------------------------------------------------------
# 登録簿。harness-repo add が1行1つで書く。nightly の config.sh の REPOS と合わせて使う。
# config.sh を機械で書き換えないために分けている (人が書いた配列やコメントを壊さない)。
HARNESS_REPOS_FILE="$HARNESS_DIR/repos.txt"

# harness_repo_list [repo...] — 引数 (config.sh の REPOS) と登録簿を合わせ、
#   重複を除いて1行1つで出す (順番は引数が先)。行末の # 以降はコメント。
harness_repo_list() {
  {
    [ $# -gt 0 ] && printf '%s\n' "$@"
    # 登録簿が無いのは普通のこと。[ -f ] の失敗を関数の戻り値にしない (pipefail で失敗扱いになる)
    if [ -f "$HARNESS_REPOS_FILE" ]; then sed 's/#.*//; s/[[:space:]]//g' "$HARNESS_REPOS_FILE"; fi
  } | awk 'NF && !seen[$0]++'
}

# ---- ログ ---------------------------------------------------------------
harness_log() { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
harness_die() { printf '❌ %s\n' "$*" >&2; exit 1; }

# ---- 依存チェック -------------------------------------------------------
harness_require() {
  local missing=""
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || missing="$missing $cmd"
  done
  [ -z "$missing" ] || harness_die "次のコマンドが必要です:$missing"
}

# ---- Git --------------------------------------------------------------
harness_require_git_repo() {
  git rev-parse --git-dir >/dev/null 2>&1 || harness_die "Gitリポジトリ内で実行してください"
}

# リポジトリの識別子。worktree ディレクトリ名の衝突回避に使う。
# worktree の中から呼んでも同じ値になるよう remote URL を優先する。
harness_repo_slug() {
  local url name
  url=$(git config --get remote.origin.url 2>/dev/null || true)
  if [ -n "$url" ]; then
    name=$(basename "$url" .git)
  else
    name=$(basename "$(git rev-parse --show-toplevel 2>/dev/null || echo repo)")
  fi
  printf '%s' "$name" | LC_ALL=C tr -c 'A-Za-z0-9._-' '-'
}

# 既定ブランチ。origin/HEAD が無いリポジトリでも動くようフォールバックする。
harness_default_branch() {
  local ref
  ref=$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null) && {
    printf '%s' "${ref#refs/remotes/origin/}"
    return 0
  }
  for ref in main master; do
    if git show-ref --verify --quiet "refs/heads/$ref"; then
      printf '%s' "$ref"
      return 0
    fi
  done
  git rev-parse --abbrev-ref HEAD 2>/dev/null || printf 'main'
}

# ---- 並行実行 -----------------------------------------------------------
# bash 3.2 には `wait -n` が無い。生きている PID を数え、上限を下回るまで
# 短い sleep を挟んでポーリングする。`wait -n` を || true で握り潰すと
# 3.2 ではビジーループになって CPU を焼くため、その形は使わない。
#
# 使い方: harness_throttle <上限> <pid...>
#   標準出力に「まだ生きている PID」を空白区切りで返す。
harness_throttle() {
  local limit=$1
  shift
  local alive pid
  while :; do
    alive=""
    for pid in "$@"; do
      if kill -0 "$pid" 2>/dev/null; then
        alive="$alive $pid"
      fi
    done
    # shellcheck disable=SC2086
    set -- $alive
    [ "$#" -lt "$limit" ] && break
    sleep 1
  done
  printf '%s' "${alive# }"
}

# ---- タイムアウト付き実行 ------------------------------------------------
# macOS には GNU coreutils の timeout が無いことが多い。
# gtimeout があれば使い、無ければポーリングで打ち切る。
# 応答不能になったエージェントを放置すると並行枠を食い潰すため必要。

# プロセスとその子孫を終わらせる。バックグラウンドジョブは
# スクリプト本体と同じプロセスグループなので、グループ kill は使えない。
harness_kill_tree() {
  local pid=$1 child
  for child in $(pgrep -P "$pid" 2>/dev/null); do
    harness_kill_tree "$child"
  done
  kill -TERM "$pid" 2>/dev/null || true
}

# 使い方: harness_run_with_timeout <秒> <コマンド...>
#   打ち切った場合は 124 を返す (GNU timeout と同じ)
harness_run_with_timeout() {
  local secs=$1
  shift

  if [ -z "$secs" ] || [ "$secs" -le 0 ] 2>/dev/null; then
    "$@"
    return $?
  fi

  "$@" &
  local pid=$! waited=0 step=2
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge "$secs" ]; then
      harness_kill_tree "$pid"
      sleep 2
      kill -KILL "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      return 124
    fi
    sleep "$step"
    waited=$((waited + step))
  done
  wait "$pid"
}

# ---- 一時的な失敗のリトライ ----------------------------------------------
# GitHub の API は 502 や GraphQL の "Something went wrong" を返すことがある。
# 失敗して困る操作 (マージを止める、など) は数回試す。
#
# 使い方: harness_retry <試行回数> <待ち秒> <コマンド...>
#   最後の試行の標準エラーは握り潰さずに返す。
harness_retry() {
  local attempts=$1 delay=$2
  shift 2
  local i=1 out rc
  while :; do
    # if の中で実行すると、分岐が走らなかったときの $? は if 文自体の
    # 終了コード (=0) になり、元の失敗コードが失われる。
    out=$("$@" 2>&1)
    rc=$?
    if [ "$rc" -eq 0 ]; then
      [ -n "$out" ] && printf '%s\n' "$out"
      return 0
    fi
    if [ "$i" -ge "$attempts" ]; then
      printf '%s\n' "$out" >&2
      return "$rc"
    fi
    i=$((i + 1))
    sleep "$delay"
  done
}

# harness_claude_failure_reason <ログ> — claude が仕事を始める前に失敗したかを判定する。
#   auth  = ログインが切れている (claude auth status は「ログイン済み」と答えることがある)
#   limit = プランの使用量の上限に達した
#   どちらでもなければ何も出さず 1。
# claude はこれらを出しても終了コード 0 で返ることがあり、エージェントは
# 「完了・コミット無し」に見える。2026-12-08 から3週間、全実行がこれで空振りしていた。
#
# 失敗時の claude は1〜2行しか出さない。長い出力はエージェントが仕事をした結果で、
# 本文に「rate_limit_error」などが出てくることもある (レート制限の Issue など) ので見ない。
harness_claude_failure_reason() {
  local f="$1" lines
  [ -f "$f" ] || return 1
  lines=$(grep -cvE '^[[:space:]]*$|^AGENT_(DONE|TIMEOUT|FAILED):' "$f")
  [ "${lines:-0}" -le 3 ] || return 1
  if grep -qiE 'Failed to authenticate|OAuth session expired|OAuth token has expired|Invalid API key|Please run /login|authentication_error' "$f"; then
    echo auth
  elif grep -qiE 'usage limit reached|hit your limit|rate_limit_error' "$f"; then
    echo limit
  else
    return 1
  fi
}

# ---- Tailscale -------------------------------------------------------------
# tailscale の CLI。PATH に無ければ Mac アプリ同梱のもの。どちらも無ければ空。
harness_tailscale_cli() {
  if command -v tailscale >/dev/null 2>&1; then
    command -v tailscale
  elif [ -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]; then
    echo /Applications/Tailscale.app/Contents/MacOS/Tailscale
  fi
}

# tailscale serve 経由で開くときのホスト名と、開いてよい持ち主。
# HARNESS_TS_HOSTS / HARNESS_TS_LOGINS に入れる。env.sh の
# HARNESS_DASHBOARD_HOSTS / HARNESS_DASHBOARD_LOGINS があればそちらを使う。
# 開けるのはこのマシンの持ち主の端末だけ (tailnet を共有している他人やタグ付き端末は不可)。
harness_tailscale_identity() {
  HARNESS_TS_HOSTS="${HARNESS_DASHBOARD_HOSTS:-}"
  HARNESS_TS_LOGINS="${HARNESS_DASHBOARD_LOGINS:-}"
  if [ -z "$HARNESS_TS_HOSTS" ] || [ -z "$HARNESS_TS_LOGINS" ]; then
    local ts ts_json
    ts=$(harness_tailscale_cli)
    if [ -n "$ts" ] && ts_json=$("$ts" status --json 2>/dev/null); then
      [ -n "$HARNESS_TS_HOSTS" ] || HARNESS_TS_HOSTS=$(printf '%s' "$ts_json" \
        | jq -r '.Self.DNSName // empty | sub("\\.$"; "")' 2>/dev/null)
      [ -n "$HARNESS_TS_LOGINS" ] || HARNESS_TS_LOGINS=$(printf '%s' "$ts_json" \
        | jq -r '.User[(.Self.UserID|tostring)].LoginName // empty' 2>/dev/null)
    fi
  fi
  return 0
}
