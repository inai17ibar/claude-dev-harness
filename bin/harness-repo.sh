#!/bin/bash
# harness-repo.sh — harness が面倒を見るリポジトリを登録する。
#
# 使い方:
#   harness-repo list                          登録済みのリポジトリ
#   harness-repo add owner/repo                既にある GitHub リポジトリを登録する
#   harness-repo add owner/repo --create       GitHub に作ってから登録する (private)
#   harness-repo add owner/repo --create --public
#   harness-repo remove owner/repo             登録簿 (repos.txt) から外す
#
# 登録すると、次の nightly から automation の Issue を拾い、朝のまとめ・進捗画面・
# レビュー画面・チャット欄にも出る。やること:
#   1. GitHub にあるか (無ければ --create で作る)、push できる権限があるかを確かめる
#   2. harness が使うラベルを作る (既にあるものは色も説明も変えない)
#   3. 登録簿 $CLAUDE_HARNESS_DIR/repos.txt に足す (config.sh は書き換えない)
#   4. nightly と同じ場所 (config.sh の REPOS_DIR) に clone する。チャット欄が
#      すぐにコードを読めるように。nightly も無ければ自分で clone するので、
#      失敗しても登録は取り消さない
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

usage() { sed -n '3,9p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

# config.sh の REPOS と REPOS_DIR。サブシェルで読み、ほかの変数を持ち込まない
config_repos() {
  (
    REPOS=""
    # shellcheck source=/dev/null
    [ -f "$HARNESS_DIR/nightly/config.sh" ] && . "$HARNESS_DIR/nightly/config.sh" >/dev/null 2>&1
    # shellcheck disable=SC2128
    printf '%s\n' ${REPOS[@]+"${REPOS[@]}"}
  )
}
repos_dir() {
  (
    REPOS_DIR=""
    # shellcheck source=/dev/null
    [ -f "$HARNESS_DIR/nightly/config.sh" ] && . "$HARNESS_DIR/nightly/config.sh" >/dev/null 2>&1
    printf '%s' "${REPOS_DIR:-$HOME/repos}"
  )
}
all_repos() {
  # shellcheck disable=SC2046
  harness_repo_list $(config_repos)
}

valid_name() {
  printf '%s' "$1" | grep -qE '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' \
    && case "$1" in */.|*/..) return 1 ;; *) return 0 ;; esac
}

# harness が付け外しするラベル。色は spawn-agents が作るものと揃える
LABELS="automation|1D76DB|夜間ジョブが実装する
idea|FBCA04|思いつき置き場。選別して automation にする
review-pending|C5DEF5|自動レビュー中 (終わるまでマージしない)
review-findings|FBCA04|自動レビューの指摘あり。読んで外すとマージに進む
needs-attention|D93F0B|harness が人手を求めている
needs-device-check|D4C5F9|実機での確認が要る"

cmd_list() {
  local cfg
  cfg=" $(config_repos | tr '\n' ' ') "
  all_repos | while IFS= read -r r; do
    case "$cfg" in
      *" $r "*) printf '%s\t(config.sh)\n' "$r" ;;
      *) printf '%s\n' "$r" ;;
    esac
  done
}

cmd_add() {
  local repo="" create=false visibility="--private" info perm name dir url
  while [ $# -gt 0 ]; do
    case "$1" in
      --create) create=true ;;
      --public) visibility="--public" ;;
      --private) visibility="--private" ;;
      -h|--help) usage ;;
      -*) harness_die "知らないオプション: $1" ;;
      *) [ -z "$repo" ] || harness_die "リポジトリは1つずつ登録してください"; repo="$1" ;;
    esac
    shift
  done
  [ -n "$repo" ] || usage 2
  valid_name "$repo" || harness_die "owner/repo の形で書いてください: $repo"
  harness_require gh jq

  if ! info=$(gh repo view "$repo" --json nameWithOwner,viewerPermission,url 2>/dev/null); then
    $create || harness_die "$repo が GitHub に見つかりません (新しく作るなら --create)"
    harness_log "🆕 GitHub に作成: $repo (${visibility#--})"
    gh repo create "$repo" "$visibility" --add-readme >/dev/null \
      || harness_die "$repo を作れませんでした"
    info=$(gh repo view "$repo" --json nameWithOwner,viewerPermission,url 2>/dev/null) \
      || harness_die "作った $repo を読めませんでした"
  elif $create; then
    harness_log "ℹ️  $repo は既にあるので、作らずに登録します"
  fi

  # 大文字小文字や改名を GitHub 側の正式名に揃える (登録簿の重複を防ぐ)
  name=$(printf '%s' "$info" | jq -r .nameWithOwner)
  perm=$(printf '%s' "$info" | jq -r '.viewerPermission // ""')
  url=$(printf '%s' "$info" | jq -r .url)
  case "$perm" in
    ADMIN|MAINTAIN|WRITE) ;;
    *) harness_die "$name に push できません (権限: ${perm:-不明})。エージェントがブランチを作れないので登録しません" ;;
  esac

  harness_log "🏷️  ラベルを用意"
  printf '%s\n' "$LABELS" | while IFS='|' read -r label color desc; do
    if gh label create "$label" --repo "$name" --color "$color" --description "$desc" >/dev/null 2>&1; then
      harness_log "   + $label"
    fi
  done

  if all_repos | grep -qxF "$name"; then
    harness_log "ℹ️  $name は登録済みです"
  else
    mkdir -p "$HARNESS_DIR"
    printf '%s\n' "$name" >> "$HARNESS_REPOS_FILE"
    harness_log "📝 登録: $name → $HARNESS_REPOS_FILE"
  fi

  dir="$(repos_dir)/${name#*/}"
  if [ -d "$dir/.git" ]; then
    harness_log "📂 clone 済み: $dir"
  elif [ -e "$dir" ]; then
    harness_log "⚠️  $dir が別の用途で使われているので clone しません (nightly も同じ場所を使います)"
  else
    mkdir -p "$(dirname "$dir")"
    if gh repo clone "$name" "$dir" -- -q >/dev/null 2>&1; then
      harness_log "📥 clone: $dir"
    else
      harness_log "⚠️  clone できませんでした。nightly が初回に clone します"
    fi
  fi

  cat >&2 << EOF

✅ $name を登録しました。
   - 実装させたい Issue に automation を付けると、次の nightly で実装します
   - 思いつきは idea に。週の監査や選別で automation に回せます
   - 自動マージさせたいときは templates/auto-merge.yml を .github/workflows/ に置きます
   $url
EOF
  printf '%s\n' "$name"
}

cmd_remove() {
  local repo="${1:-}" tmp
  [ -n "$repo" ] || usage 2
  if config_repos | grep -qxiF "$repo"; then
    harness_die "$repo は config.sh の REPOS に書かれています。そちらから消してください"
  fi
  if [ ! -f "$HARNESS_REPOS_FILE" ] || ! grep -qixF "$repo" "$HARNESS_REPOS_FILE"; then
    harness_die "$repo は登録されていません"
  fi
  tmp=$(mktemp)
  grep -vixF "$repo" "$HARNESS_REPOS_FILE" > "$tmp"
  mv "$tmp" "$HARNESS_REPOS_FILE"
  harness_log "🗑️  登録から外しました: $repo (GitHub のリポジトリと clone はそのまま)"
}

case "${1:-}" in
  list) shift; cmd_list "$@" ;;
  add) shift; cmd_add "$@" ;;
  remove|rm) shift; cmd_remove "$@" ;;
  -h|--help|"") usage ;;
  *) usage 2 ;;
esac
