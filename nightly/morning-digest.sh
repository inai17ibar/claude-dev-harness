#!/bin/bash
# morning-digest.sh — 朝に「夜のうちに何が立ったか」を1通にまとめて知らせる。
# launchd から 7:30 に呼ばれる (com.harness.morning-digest)。
#
# nightly の通知は「人が動く必要があるとき」だけ鳴る。成功した PR は黙って
# 並ぶので、朝にまとめて見に行けるよう、エージェントの未マージ PR を状態ごとに
# 1行ずつ並べる。読むだけで、GitHub は何も書き換えない。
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
# shellcheck source=../lib/nightly.sh
. "$HARNESS_ROOT/lib/nightly.sh"

NIGHTLY_DIR="$HARNESS_DIR/nightly"
CONFIG_FILE="$NIGHTLY_DIR/config.sh"
NOTIFY="$HARNESS_ROOT/lib/notify.sh"
mkdir -p "$NIGHTLY_DIR/logs"

if [ -f "$HARNESS_DIR/env.sh" ]; then
  # shellcheck disable=SC1091
  . "$HARNESS_DIR/env.sh"
fi
REPOS=""
LABEL_FILTER="automation"
if [ -f "$CONFIG_FILE" ]; then
  # shellcheck disable=SC1090
  . "$CONFIG_FILE"
fi
# shellcheck disable=SC2128
REPO_LIST=$(harness_repo_list ${REPOS[@]+"${REPOS[@]}"} | tr '\n' ' ')
[ -n "${REPO_LIST// /}" ] || { echo "REPOS が未設定です ($CONFIG_FILE)" >&2; exit 2; }

DRY_RUN=false
[ "${1:-}" = "--dry-run" ] && DRY_RUN=true

body=""
first_url=""
total_new=0
for repo in $REPO_LIST; do
  prs=$(gh pr list --repo "$repo" --state open --limit 100 \
    --json number,title,url,isDraft,labels,createdAt,headRefName,statusCheckRollup 2>/dev/null) || {
    body="${body}${repo}: PR 一覧を取れませんでした
"
    continue
  }
  lines=$(printf '%s' "$prs" | digest_classify)
  new=$(printf '%s' "$prs" | digest_since)
  total_new=$((total_new + ${new:-0}))
  queued=$(gh issue list --repo "$repo" --state open --label "$LABEL_FILTER" --limit 100 \
    --json number -q 'length' 2>/dev/null || echo "?")
  ideas=$(gh issue list --repo "$repo" --state open --label idea --limit 200 \
    --json number -q 'length' 2>/dev/null || echo "?")
  body="${body}── $(basename "$repo") (新しい PR ${new:-0} 件 / 実装待ち ${queued} / idea ${ideas})
"
  if [ -z "$lines" ]; then
    body="${body}  未マージのエージェント PR はありません
"
  else
    while IFS=$'\t' read -r k t u; do
      body="${body}  ${k#* } ${t}
    ${u}
"
      [ -n "$first_url" ] || first_url="$u"
    done <<EOF
$lines
EOF
  fi
done

usage=""
if [ -f "$HARNESS_DIR/usage/latest.json" ]; then
  usage=$(jq -r '[(.rate_limits.five_hour.used_percentage // "?" | tostring) as $f
    | (.rate_limits.seven_day.used_percentage // "?" | tostring) as $w
    | "使用量 (\(.captured_at | localtime | strftime("%m/%d %H:%M")) 時点): 5時間枠 \($f)% / 週 \($w)%"] | .[0]' \
    "$HARNESS_DIR/usage/latest.json" 2>/dev/null || true)
fi

msg="${body}${usage:+
${usage}}"
out="$NIGHTLY_DIR/logs/digest-$(date '+%Y%m%d').txt"
printf '🌅 朝のまとめ (%s)\n%s\n' "$(date '+%m/%d %H:%M')" "$msg" | tee "$out"

if $DRY_RUN; then
  exit 0
fi
if [ -x "$NOTIFY" ]; then
  "$NOTIFY" -t "朝のまとめ: 新しい PR ${total_new} 件" -p default ${first_url:+-u "$first_url"} "$msg" || true
fi
