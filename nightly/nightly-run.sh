#!/bin/bash
# nightly-run.sh — 夜間自律実行のオーケストレーター。
# launchd から呼ばれる。安全チェック → Issue収集 → spawn-agents → サマリー通知。
#
# 集計は spawn-agents が出す HARNESS_EVENT: マーカーを数える。
# 以前は "✅ PR作成" のような日本語のログ文言を grep していたため、
# 文言を1文字直すと黙って 0 件と報告される作りだった。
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
# shellcheck source=../lib/usage.sh
. "$HARNESS_ROOT/lib/usage.sh"
# shellcheck source=../lib/nightly.sh
. "$HARNESS_ROOT/lib/nightly.sh"

NIGHTLY_DIR="$HARNESS_DIR/nightly"
NIGHTLY_LOG_DIR="$NIGHTLY_DIR/logs"
CONFIG_FILE="$NIGHTLY_DIR/config.sh"
NOTIFY="$HARNESS_ROOT/lib/notify.sh"
mkdir -p "$NIGHTLY_LOG_DIR"

# launchd はログインシェルの環境を継承しない。SLACK_WEBHOOK_URL のような
# 秘密は plist に焼かず、このファイルに置く。
if [ -f "$HARNESS_DIR/env.sh" ]; then
  # shellcheck disable=SC1091
  . "$HARNESS_DIR/env.sh"
fi

TIMESTAMP=$(date '+%Y%m%d_%H%M%S')
RUN_LOG="$NIGHTLY_LOG_DIR/run-${TIMESTAMP}.log"
SUMMARY_FILE="$NIGHTLY_LOG_DIR/summary-${TIMESTAMP}.txt"

exec > >(tee -a "$RUN_LOG") 2>&1
log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
# notify <本文> [priority] [URL]
notify() {
  [ -x "$NOTIFY" ] || return 0
  "$NOTIFY" -t "Nightly Harness" -p "${2:-default}" ${3:+-u "$3"} "$1" 2>/dev/null || true
}

# auto-merge.yml は GITHUB_TOKEN でマージするため、PR 本文の「Closes #N」が効かず
# Issue が開いたまま残る (issues: write を足しても閉じなかった。2026-10-19 #73)。
# 放っておくと解決済みの Issue に毎回エージェントが起動し、PR 作成で失敗する。
# 収集時にマージ済みの PR を持つ Issue を見つけ、閉じて対象から外す。
# shellcheck disable=SC2016 # $owner などは GraphQL の変数で、シェルでは展開しない
MERGED_ISSUES_QUERY='
query($owner: String!, $name: String!, $label: String!, $limit: Int!) {
  repository(owner: $owner, name: $name) {
    issues(states: OPEN, labels: [$label], first: $limit,
           orderBy: {field: CREATED_AT, direction: DESC}) {
      nodes {
        number
        closedByPullRequestsReferences(first: 5, includeClosedPrs: true) {
          nodes { number state }
        }
      }
    }
  }
}'

# merged_issue_prs — 上のクエリの応答 (stdin) から、マージ済みの PR を持つ
# Issue を "Issue番号<TAB>PR番号" で1行ずつ出す。
merged_issue_prs() {
  jq -r '.data.repository.issues.nodes[]?
    | .number as $issue
    | [.closedByPullRequestsReferences.nodes[]? | select(.state == "MERGED")][0]
    | select(. != null)
    | "\($issue)\t\(.number)"'
}

log "================================="
log "🌙 Nightly Harness 実行開始"
log "================================="

# ---- 既定値 (config.sh で上書きされる) ----
REPOS=""                      # 空白区切りの owner/repo。配列でも書ける
LABEL_FILTER="automation"
MAX_ISSUES_PER_REPO=5
MAX_PARALLEL=2
MODEL="$CLAUDE_MODEL"
MIN_BATTERY=30
DRY_RUN=false
REPOS_DIR="${REPOS_DIR:-$HOME/repos}"

# ---- 夜の時間帯と使用量 (既定は従来どおりの動き) ----
# 夜の時間帯 [開始時, 終了時)。夜は枠を使い切る側、昼は手作業に残す側に倒す。
NIGHT_START=0
NIGHT_END=8
# 1回の起動で回す周回数の上限。周回ごとに使用量を見て、余っていれば次の Issue に進む
NIGHT_MAX_ROUNDS=1
DAY_MAX_ROUNDS=1
# 夜の並行数。空なら MAX_PARALLEL と同じ
NIGHT_MAX_PARALLEL=""
# 使用量を見るか。見られないとき (API キー運用など) は周回せず従来どおり1周だけ
USAGE_AWARE=false
# 5時間枠がこの % 以上なら次の周回を始めない。昼は自分の手作業に残すため低め
NIGHT_FIVE_HOUR_CAP=90
DAY_FIVE_HOUR_CAP=50
# 週の枠がこの % 以上なら始めない
WEEK_CAP=95
# 週の枠を「経過した割合 + この値」より多く使っていたら始めない。-1 で判定しない
WEEK_PACE_MARGIN=15
# 使用量の問い合わせに使うモデル (1往復だけ)
USAGE_PROBE_MODEL="haiku"
# 実行前に claude のログインを確かめる1往復に使うモデル
AUTH_CHECK_MODEL="haiku"
# ステータスラインのスナップショットがこの秒数以内なら問い合わせを省く
USAGE_SNAPSHOT_FILE="$HOME/.claude/stream-deck-usage.json"
USAGE_SNAPSHOT_MAX_AGE=600

# ---- idea の自動選択 (既定は無効 = 人が automation を付ける) ----
# >0 にすると、夜の時間帯に automation の列が空いた分だけ、idea から優先度順に
# この件数/24時間まで automation を付けて実装に回す。PR はマージしない (人が朝に判断する)
AUTO_PICK_MAX_PER_DAY=0
# エージェントの未マージ PR がこの件数以上あれば選ばない (朝に見られる量に抑える)
AUTO_PICK_MAX_OPEN_PRS=5
# このラベルが付いたものは選ばない
AUTO_PICK_EXCLUDE_LABELS="hold wontfix needs-human"
# 本文がこの字数未満のものは選ばない (エージェントは本文だけを仕様として読む)
AUTO_PICK_MIN_BODY=120
# タイトルにこの語を含むものを少し優先する (データ消失系を先に)
AUTO_PICK_BOOST_WORDS="消え 消す 消し 削除 壊れ 失わ 上書き"
# auto-merge.yml を置いたリポジトリでは、自動で選んだものがレビュー後にそのまま
# マージされてしまうので既定では選ばない。それでよければ true
AUTO_PICK_ALLOW_AUTOMERGE=false

if [ -f "$CONFIG_FILE" ]; then
  log "📝 設定読み込み: $CONFIG_FILE"
  # shellcheck disable=SC1090
  . "$CONFIG_FILE"
else
  log "⚠️  設定ファイルがありません: $CONFIG_FILE"
  log "    $HARNESS_ROOT/nightly/config.example.sh をコピーして編集してください"
  exit 2
fi

# config.sh は REPOS=( ... ) の配列でも REPOS="a b" の文字列でも書ける。
# bash 3.2 では空配列を "${REPOS[@]}" で展開すると set -u で落ちるため文字列に正規化する。
# harness-repo add で登録したもの (repos.txt) も合わせる。
# shellcheck disable=SC2128
REPO_LIST=$(harness_repo_list ${REPOS[@]+"${REPOS[@]}"} | tr '\n' ' ')
# shellcheck disable=SC2086
set -- $REPO_LIST
REPO_COUNT=$#

# ---- 安全チェック ----
log ""
log "🔒 安全チェック..."

if command -v pmset >/dev/null 2>&1; then
  battery=$(pmset -g batt 2>/dev/null | grep -o '[0-9]\+%' | head -1 | tr -d '%')
  on_ac=$(pmset -g batt 2>/dev/null | grep -c "AC Power")
  if [ -n "$battery" ] && [ "${on_ac:-0}" -eq 0 ] && [ "$battery" -lt "$MIN_BATTERY" ]; then
    log "❌ バッテリー残量 ${battery}% < ${MIN_BATTERY}%"
    notify "🔋 Nightly中止: バッテリー残量 ${battery}%"
    exit 2
  fi
fi
log "  ✅ 電源OK"

# ICMP を塞ぐネットワークがあるうえ、スリープ復帰直後は経路がまだ立っていない
# ことがある (2026-09-13 12:00 の実行が ping 失敗で中断した)。
# 実際に使う HTTPS で確かめ、数回リトライする。
net_ok=false
for attempt in 1 2 3; do
  if curl -sS -o /dev/null --max-time 10 https://api.github.com 2>/dev/null; then
    net_ok=true
    break
  fi
  if [ "$attempt" -lt 3 ]; then
    log "  ⏳ api.github.com に到達できない (試行 ${attempt}/3)。10秒待って再試行"
    sleep 10
  fi
done
if ! $net_ok; then
  log "❌ ネット接続なし (api.github.com に到達できない)"
  notify "🌐 Nightly中止: ネット未接続"
  exit 3
fi
log "  ✅ ネット接続OK"

for cmd in gh spawn-agents claude jq git curl; do
  command -v "$cmd" >/dev/null 2>&1 || { log "❌ 必須コマンドなし: $cmd"; exit 4; }
done
log "  ✅ 必須コマンド揃っている"

if ! gh auth status >/dev/null 2>&1; then
  log "❌ gh 認証が切れています"
  notify "🔐 Nightly中止: gh認証切れ"
  exit 5
fi
log "  ✅ gh 認証OK"

# claude のログインを実際の1往復で確かめる。claude auth status は、トークンの期限が
# 切れて更新できない状態でも「ログイン済み」と答える。しかもエージェントはその状態で
# 終了コード 0 を返すので、2026-12-08 から3週間、全実行が「完了・コミット無し」で
# 空振りしていた。launchd のジョブはキーチェーンを、SSH の claude はファイルを読むので、
# SSH で動くことを確かめても当てにならない。このジョブの中で確かめる。
claude_auth_probe() {
  local dir
  dir=$(mktemp -d)
  ( cd "$dir" && claude -p --model "$AUTH_CHECK_MODEL" --no-session-persistence \
      "Reply with just OK" < /dev/null )
  rmdir "$dir" 2>/dev/null || true
}
AUTH_LOG="$NIGHTLY_DIR/last-auth-check.log"
AUTH_MARK="$NIGHTLY_DIR/.claude-auth-failed"
harness_run_with_timeout 120 claude_auth_probe > "$AUTH_LOG" 2>&1
auth_rc=$?
if auth_reason=$(harness_claude_failure_reason "$AUTH_LOG"); then
  if [ "$auth_reason" = "auth" ]; then
    log "❌ claude のログインが切れています ($(head -1 "$AUTH_LOG"))"
    # 2時間おきに走るので、同じ切れ方では1回だけ鳴らす。直ったら印を消す
    if [ ! -f "$AUTH_MARK" ]; then
      notify "🔐 Nightly中止: claude のログインが切れています。Mac mini の画面のターミナルで claude を起動して /login してください (SSH からだとキーチェーンが更新されません)" high
      date '+%Y-%m-%d %H:%M:%S' > "$AUTH_MARK"
    fi
    # failed にしない。下の「3回連続失敗で停止」に数えると、ログインし直しても
    # 止まったままになる (2026-12-30 06:03 に実際そうなった)。ログイン切れは上で知らせている
    echo "FINAL_STATUS=auth_failed" >> "$RUN_LOG"
    exit 5
  fi
  log "⏸️  claude の使用量が上限に達しています。今回は見送ります"
  echo "FINAL_STATUS=no_work" >> "$RUN_LOG"
  exit 0
fi
if [ -f "$AUTH_MARK" ]; then
  rm -f "$AUTH_MARK"
  notify "✅ claude のログインが戻りました。Nightly を再開します"
fi
if [ "$auth_rc" -eq 0 ]; then
  log "  ✅ claude 認証OK"
else
  # 認証以外の理由 (モデル名の変更など) で確認だけ失敗したときは止めない。
  # エージェント側でも同じ判定をして、失敗として数える
  log "  ⚠️  claude の確認が終了コード ${auth_rc} で終わった (認証切れではない)。続行します: $(tail -1 "$AUTH_LOG")"
fi

if [ "$REPO_COUNT" -eq 0 ]; then
  log "❌ REPOS が未設定です ($CONFIG_FILE を編集してください)"
  exit 6
fi

# 直近3回が連続失敗なら手動確認まで止める。
# ログイン切れの失敗は数えない。原因がはっきりしていて別に知らせており、
# ログインし直せばそのまま再開してほしい (auth_failed を入れる前のログも同じ扱いにする)
fail_count=0
for f in $(ls -t "$NIGHTLY_LOG_DIR"/run-*.log 2>/dev/null | head -4); do
  [ "$f" = "$RUN_LOG" ] && continue
  grep -q "^FINAL_STATUS=failed" "$f" 2>/dev/null || continue
  grep -q "claude のログインが切れています" "$f" 2>/dev/null && continue
  fail_count=$((fail_count + 1))
done
if [ "$fail_count" -ge 3 ]; then
  log "❌ 直近3回連続失敗。手動確認まで停止します"
  notify "🛑 Nightly停止: 3回連続失敗"
  exit 7
fi

# ---- 二重起動の防止 ----
# 周回すると1回の起動が次の起動時刻 (2時間後) をまたぐことがある
LOCK_DIR="$NIGHTLY_DIR/.lock"
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  old_pid=$(cat "$LOCK_DIR/pid" 2>/dev/null || true)
  if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
    log "⏭️  前回の実行がまだ動いている (pid $old_pid)。今回は見送る"
    echo "FINAL_STATUS=no_work" >> "$RUN_LOG"
    exit 0
  fi
  rm -rf "$LOCK_DIR"
  mkdir "$LOCK_DIR" || { log "❌ ロックを取れない: $LOCK_DIR"; exit 8; }
fi
echo "$$" > "$LOCK_DIR/pid"

TMP_PLAN=$(mktemp)
trap 'rm -f "$TMP_PLAN"; rm -rf "$LOCK_DIR"' EXIT

USAGE_DIR="$HARNESS_DIR/usage"
AUTO_PICK_LEDGER="$NIGHTLY_DIR/autopick.tsv"
HANDLED=""          # この起動で既に spawn-agents に渡した "repo#番号"
TARGET_TOTAL=0
ROUND=0
STOP_REASON=""
USAGE_START=""
USAGE_LAST=""

is_night() { usage_hour_in "$(date '+%H')" "$NIGHT_START" "$NIGHT_END"; }

# check_usage — 次の周回を始めてよいか。0=始める 1=止める 2=分からない
check_usage() {
  local line five fr week wr cap verdict rc
  $USAGE_AWARE || return 2
  if ! line=$(usage_read "$USAGE_SNAPSHOT_FILE" "$USAGE_SNAPSHOT_MAX_AGE" \
      "$USAGE_PROBE_MODEL" "$USAGE_DIR/last-probe.jsonl" "$USAGE_DIR/latest.json"); then
    log "  📉 使用量を読めませんでした (生ログ: $USAGE_DIR/last-probe.jsonl)"
    return 2
  fi
  # shellcheck disable=SC2086
  set -- $line
  five=$1 fr=$2 week=$3 wr=$4
  [ -n "$USAGE_START" ] || USAGE_START="5h ${five}% / 週 ${week}%"
  USAGE_LAST="5h ${five}% / 週 ${week}%"
  if is_night; then cap=$NIGHT_FIVE_HOUR_CAP; else cap=$DAY_FIVE_HOUR_CAP; fi
  verdict=$(usage_decide "$(date +%s)" "$five" "$week" "$wr" "$cap" "$WEEK_CAP" "$WEEK_PACE_MARGIN")
  rc=$?
  log "  📈 使用量: 5時間枠 ${five}% (リセット ${fr}) / 週 ${week}% (リセット ${wr}) → ${verdict}"
  [ "$rc" -eq 1 ] && STOP_REASON="${verdict#stop }"
  return "$rc"
}

# auto_pick <repo> <いま列にある件数> — 夜だけ、空いた分を idea から選んで automation を付ける
auto_pick() {
  local repo="$1" queued="$2" room used open_prs prs attempted picks num
  [ "${AUTO_PICK_MAX_PER_DAY:-0}" -gt 0 ] 2>/dev/null || return 0
  is_night || return 0
  room=$((MAX_ISSUES_PER_REPO - queued))
  [ "$room" -gt 0 ] || return 0
  used=$(nightly_ledger_count "$AUTO_PICK_LEDGER" "$repo" 86400)
  [ $((AUTO_PICK_MAX_PER_DAY - used)) -lt "$room" ] && room=$((AUTO_PICK_MAX_PER_DAY - used))
  if [ "$room" -le 0 ]; then
    log "    🤖 自動選択: 24時間の上限 ${AUTO_PICK_MAX_PER_DAY} 件に達している"
    return 0
  fi
  if [ "$AUTO_PICK_ALLOW_AUTOMERGE" != "true" ] \
     && gh api "repos/$repo/contents/.github/workflows/auto-merge.yml" --silent >/dev/null 2>&1; then
    log "    🤖 自動選択: $repo には auto-merge.yml があり、選んだものが人を通らずマージされるので選ばない"
    return 0
  fi
  prs=$(gh pr list --repo "$repo" --state all --limit 200 \
    --json number,state,headRefName,title 2>/dev/null) || { log "    ⚠️  PR 一覧を取れないので自動選択しない"; return 0; }
  open_prs=$(printf '%s' "$prs" | jq '[.[] | select(.state == "OPEN")
    | select((.headRefName // "") | startswith("agent/issue-"))] | length')
  if [ "$open_prs" -ge "$AUTO_PICK_MAX_OPEN_PRS" ]; then
    log "    🤖 自動選択: 未マージのエージェント PR が ${open_prs} 件 (上限 ${AUTO_PICK_MAX_OPEN_PRS})。朝の判断を待つ"
    return 0
  fi
  [ $((AUTO_PICK_MAX_OPEN_PRS - open_prs)) -lt "$room" ] && room=$((AUTO_PICK_MAX_OPEN_PRS - open_prs))
  # PR を作ったもの・開いた PR が触れているもの・この起動で既に渡したものは選ばない
  attempted="$(printf '%s' "$prs" | nightly_attempted_issues) $(printf '%s\n' $HANDLED | sed -n "s|^$repo#||p" | tr '\n' ' ')"
  picks=$(gh issue list --repo "$repo" --state open --label idea --limit 200 \
      --json number,title,body,labels 2>/dev/null \
    | nightly_rank_ideas "$AUTO_PICK_EXCLUDE_LABELS" "$AUTO_PICK_MIN_BODY" "$attempted" "$AUTO_PICK_BOOST_WORDS" "$LABEL_FILTER" \
    | head -n "$room")
  for num in $picks; do
    if $DRY_RUN; then
      log "    [DRY_RUN] 🤖 自動選択: #$num に automation を付ける"
      continue
    fi
    if gh issue edit "$num" --repo "$repo" --add-label "$LABEL_FILTER" >/dev/null 2>&1; then
      gh issue comment "$num" --repo "$repo" --body "夜間ジョブが idea から自動で選び、実装に回しました。PR はマージせずに残します。流したくなければ \`$LABEL_FILTER\` を外し、\`hold\` を付けてください (Nightly Harness)" >/dev/null 2>&1 || true
      printf '%s\t%s\t%s\n' "$(date +%s)" "$repo" "$num" >> "$AUTO_PICK_LEDGER"
      log "    🤖 自動選択: #$num → $LABEL_FILTER"
    else
      log "    ⚠️  #$num にラベルを付けられなかった"
    fi
  done
}

# fetch_queue <repo> — automation の付いた Open Issue のうち、この起動でまだ渡していないものを
#   JSON で返す。渡したものは PR が立っても automation が付いたままなので、多めに取って
#   から外す (先頭 N 件だけ取ると、渡し済みで埋まる)。
#
#   エージェントの PR が開いている Issue には "waiting": true を付けて全部返す。これらは
#   spawn-agents が実装せずに PR の様子 (詰まっていないか) を見るだけなので安い。
#   MAX_ISSUES_PER_REPO はそれ以外 (これから実装するもの) にだけ掛ける。PR 待ちも
#   上限に数えると、確認待ちの PR が先頭を埋めて後ろの Issue が始まらない (stune 2026-12-30)
fetch_queue() {
  local repo="$1" handled waiting
  handled=$(printf '%s\n' $HANDLED | sed -n "s|^$repo#||p" | tr '\n' ' ')
  # 取れなければ空 (= 従来どおり、全部をこれから実装するものとして数える)
  waiting=$(gh pr list --repo "$repo" --state open --limit 100 --json headRefName 2>/dev/null \
    | jq -r '[.[] | (.headRefName // "") | capture("^agent/issue-(?<n>[0-9]+)-") | .n] | join(" ")' \
      2>/dev/null) || waiting=""
  gh issue list --repo "$repo" --state open --label "$LABEL_FILTER" --limit 100 \
      --json number,title 2>/dev/null \
    | jq -c --arg h "$handled" --arg w "$waiting" --argjson max "$MAX_ISSUES_PER_REPO" '
        ($h | split(" ") | map(select(length > 0) | tonumber)) as $hn
        | ($w | split(" ") | map(select(length > 0) | tonumber)) as $wn
        | [.[] | select(.number as $n | $hn | index($n) | not)
               | . + {waiting: (.number as $n | $wn | index($n) != null)}]
        | [.[] | select(.waiting)] + ([.[] | select(.waiting | not)] | .[:$max])' 2>/dev/null \
    || echo "[]"
}

# collect_round — 今回の周回で実装する Issue を TMP_PLAN に書き、件数を ROUND_TOTAL に入れる。
# ログを出すので $(...) で呼ばない
collect_round() {
  local repo issues merged merged_list count listed waiting nums total=0 num pr
  : > "$TMP_PLAN"
  for repo in $REPO_LIST; do
    merged_list="[]"
    log "  リポジトリ: $repo"
    issues=$(fetch_queue "$repo")

    merged=$(gh api graphql -F owner="${repo%%/*}" -F name="${repo#*/}" \
      -F label="$LABEL_FILTER" -F limit="$MAX_ISSUES_PER_REPO" \
      -f query="$MERGED_ISSUES_QUERY" 2>/dev/null | merged_issue_prs)
    while IFS=$'\t' read -r num pr; do
      [ -n "$num" ] || continue
      if $DRY_RUN; then
        log "    [DRY_RUN] #$num は PR #$pr でマージ済み。閉じて対象から外す"
      elif gh issue close "$num" --repo "$repo" --reason completed \
          --comment "PR #$pr でマージ済みのため閉じます (Nightly Harness)" >/dev/null 2>&1; then
        log "    ✅ #$num は PR #$pr でマージ済み。閉じて対象から外しました"
      else
        log "    ⚠️  #$num は PR #$pr でマージ済みだが閉じられなかった。対象からは外す"
      fi
      # 閉じられなくても、もう一度エージェントを起動する意味はない
      issues=$(printf '%s' "$issues" | jq -c --argjson n "$num" '[.[] | select(.number != $n)]')
      merged_list=$(printf '%s' "$merged_list" | jq -c --argjson n "$num" '. + [$n]')
    done <<EOF
$merged
EOF

    # count はこれから実装するものだけ (PR 待ちは上限にも自動選択の空きにも数えない)
    count=$(printf '%s' "$issues" | jq '[.[] | select(.waiting | not)] | length' 2>/dev/null || echo 0)
    if [ "$count" -lt "$MAX_ISSUES_PER_REPO" ]; then
      auto_pick "$repo" "$count"
      issues=$(fetch_queue "$repo" | jq -c --argjson m "$merged_list" '[.[] | select(.number as $n | $m | index($n) | not)]')
      count=$(printf '%s' "$issues" | jq '[.[] | select(.waiting | not)] | length' 2>/dev/null || echo 0)
    fi
    listed=$(printf '%s' "$issues" | jq 'length' 2>/dev/null || echo 0)
    waiting=$((listed - count))
    log "    Open Issue数 (label=$LABEL_FILTER, 未着手): $count  (PR 待ち: $waiting)"
    [ "$listed" -gt 0 ] || continue

    printf '%s' "$issues" | jq -r '.[] | "      #\(.number): \(.title)\(if .waiting then "  (PR 待ち)" else "" end)"'
    nums=$(printf '%s' "$issues" | jq -r '[.[].number] | join(" ")')
    printf '%s\t%s\n' "$repo" "$nums" >> "$TMP_PLAN"
    total=$((total + listed))
  done
  ROUND_TOTAL=$total
}

run_round() {
  local repo nums local_path db parallel=$MAX_PARALLEL num
  if is_night && [ -n "$NIGHT_MAX_PARALLEL" ]; then parallel=$NIGHT_MAX_PARALLEL; fi
  while IFS=$'\t' read -r repo nums; do
    [ -n "$repo" ] || continue
    log ""
    log "── $repo ──"

    local_path="$REPOS_DIR/$(basename "$repo")"
    if [ ! -d "$local_path/.git" ]; then
      log "  📥 clone: $repo → $local_path"
      mkdir -p "$REPOS_DIR"
      git clone "https://github.com/$repo.git" "$local_path" 2>&1 | tail -3
    else
      log "  🔄 最新化: $local_path"
      git -C "$local_path" fetch --all --prune 2>&1 | tail -3
      db=$(git -C "$local_path" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's|refs/remotes/origin/||')
      git -C "$local_path" checkout "${db:-main}" 2>&1 | tail -1
      git -C "$local_path" pull --ff-only 2>&1 | tail -1
    fi

    for num in $nums; do HANDLED="$HANDLED $repo#$num"; done
    log "  実行: spawn-agents --pr -j $parallel --model $MODEL $nums"
    if $DRY_RUN; then
      log "  [DRY_RUN] 実行スキップ"
      continue
    fi

    (
      cd "$local_path" || exit 1
      # shellcheck disable=SC2086
      spawn-agents --pr -j "$parallel" --model "$MODEL" $nums
    ) 2>&1 || log "  ⚠️  spawn-agents 終了コード非ゼロ"
  done < "$TMP_PLAN"
}

# ---- 周回 ----
# 1周 = 使用量を見る → 対象を集める (夜は idea から補充) → spawn-agents。
# 夜は枠が余っている限り次の Issue に進み、上限・時間帯の終わり・対象切れで止まる。
while :; do
  ROUND=$((ROUND + 1))
  if is_night; then max_rounds=$NIGHT_MAX_ROUNDS; mode="夜"; else max_rounds=$DAY_MAX_ROUNDS; mode="昼"; fi
  if [ "$ROUND" -gt "$max_rounds" ]; then
    [ "$ROUND" -gt 1 ] && STOP_REASON="${STOP_REASON:-周回上限 ${max_rounds} (${mode})}"
    break
  fi
  log ""
  log "🔁 周回 ${ROUND}/${max_rounds} (${mode})"

  check_usage
  urc=$?
  if [ "$urc" -eq 1 ]; then
    log "  ⏸️  使用量の上限に近いので、この周回は始めない (${STOP_REASON})"
    break
  fi
  if [ "$urc" -eq 2 ] && [ "$ROUND" -gt 1 ]; then
    log "  ⏸️  使用量が分からないので2周目以降は回さない"
    STOP_REASON="使用量不明"
    break
  fi

  log "📋 対象Issue収集..."
  ROUND_TOTAL=0
  collect_round
  round_total=$ROUND_TOTAL
  log "🎯 この周回の対象: ${round_total} 件"
  if [ "$round_total" -eq 0 ]; then
    [ "$ROUND" -gt 1 ] && STOP_REASON="${STOP_REASON:-対象切れ}"
    break
  fi
  TARGET_TOTAL=$((TARGET_TOTAL + round_total))

  log ""
  log "🚀 spawn-agents 実行..."
  run_round
  $DRY_RUN && { STOP_REASON="DRY_RUN"; break; }
done

if [ "$TARGET_TOTAL" -eq 0 ]; then
  if [ -n "$STOP_REASON" ]; then
    log "⏸️  使用量のため何も始めませんでした (${STOP_REASON})"
  else
    log "✨ 処理するIssueはありません。終了。"
  fi
  echo "FINAL_STATUS=no_work" >> "$RUN_LOG"
  exit 0
fi

# ---- サマリー ----
log ""
log "📊 サマリー作成..."

# tee で自分のログを読むため、grep -c の出力を整数に正規化する
count_event() {
  local n
  n=$(grep -c "^HARNESS_EVENT:$1 " "$RUN_LOG" 2>/dev/null | head -1 | tr -dc '0-9')
  echo "${n:-0}"
}

count_matching() {
  local n
  n=$(grep -c "$1" "$RUN_LOG" 2>/dev/null | head -1 | tr -dc '0-9')
  echo "${n:-0}"
}

done_count=$(count_event agent_done)
timeout_count=$(count_event agent_timeout)
pr_created=$(count_event pr_created)
merge_scheduled=$(count_event merge_scheduled)
merged=$(count_event merged)
failed=$(count_event failed)
# 自動レビューの指摘で止めた PR。人がラベルを外すまでマージされない。
held=$(count_event held)
# 実機での確認待ちとして Draft のまま残した PR。朝のまとめで知らせる
device=$(count_event device_check)
device_list=$(grep "^HARNESS_EVENT:device_check " "$RUN_LOG" 2>/dev/null \
  | sed -E 's/.*issue=([0-9]+) pr=([0-9?]+) url=([^ ]*).*/  #\1 → PR #\2 \3/' || true)
held_list=$(grep "^HARNESS_EVENT:held " "$RUN_LOG" 2>/dev/null \
  | sed -E 's/.*issue=([0-9]+) pr=([0-9]+) url=([^ ]*).*/  #\1 → PR #\2 \3/' || true)

# スキップは2種類ある。放っておけば進むもの (レビュー待ち・CI実行中) と、
# 人が見ないと永久に止まるもの (CI失敗・コンフリクト)。
# 同じ「スキップ」に丸めると、詰まっていることに誰も気づけない。
skipped_waiting=$(count_matching "^HARNESS_EVENT:skipped .*pr_state=waiting")
skipped_stuck=$(count_matching "^HARNESS_EVENT:skipped .*pr_state=stuck")
# 今回はじめて見つかった詰まり。既に印が付いているものは通知しない。
stuck_new=$(count_matching "^HARNESS_EVENT:skipped .*pr_state=stuck .*flagged=0")
stuck_list=$(grep "^HARNESS_EVENT:skipped .*pr_state=stuck" "$RUN_LOG" 2>/dev/null \
  | sed -E 's/.*issue=([0-9]+) pr=([0-9]+).*detail=([^ ]*).*/  #\1 → PR #\2 (\3)/' || true)
stuck_new_list=$(grep "^HARNESS_EVENT:skipped .*pr_state=stuck .*flagged=0" "$RUN_LOG" 2>/dev/null \
  | sed -E 's/.*issue=([0-9]+) pr=([0-9]+).*detail=([^ ]*).*/  #\1 → PR #\2 (\3)/' || true)

cat > "$SUMMARY_FILE" << EOF
🌙 Nightly Harness レポート ($(date '+%Y-%m-%d %H:%M'))

対象: ${REPO_COUNT} リポジトリ
処理: ${TARGET_TOTAL} Issue
  完了: ${done_count}
  タイムアウト: ${timeout_count}
  スキップ(レビュー待ち): ${skipped_waiting}
  詰まり(要対応): ${skipped_stuck}${stuck_new:+ (うち新規 ${stuck_new})}
  失敗: ${failed}
PR作成: ${pr_created}
レビューで停止: ${held}
実機確認待ち: ${device}
マージ予約: ${merge_scheduled}
マージ完了: ${merged}
${stuck_list:+
🛑 人手が要る PR:
${stuck_list}
}${held_list:+
🔍 レビューの指摘で止めた PR (読んで review-findings を外すとマージ):
${held_list}
}${device_list:+
📱 実機での確認待ち (確かめて needs-device-check を外し、Ready にしてからマージ):
${device_list}
}
周回: ${ROUND}${STOP_REASON:+ (止めた理由: ${STOP_REASON})}
使用量: ${USAGE_START:-不明}${USAGE_LAST:+ → ${USAGE_LAST}}
モデル: ${MODEL}
ログ: ${RUN_LOG}
EOF
cat "$SUMMARY_FILE"

# 通知は「人が動く必要があるとき」だけ鳴らす。
# 毎回鳴らすと見なくなり、肝心のときに気づけない。
notify_lines=""
[ "$stuck_new" -gt 0 ] && notify_lines="${notify_lines}🛑 詰まっている PR が ${stuck_new} 件
${stuck_new_list}
"
[ "$held" -gt 0 ] && notify_lines="${notify_lines}🔍 レビューの指摘で止めた PR が ${held} 件
${held_list}
"
[ "$timeout_count" -gt 0 ] && notify_lines="${notify_lines}⏱️ タイムアウトしたエージェント ${timeout_count} 件
"
[ "$failed" -gt 0 ] && notify_lines="${notify_lines}❌ 失敗 ${failed} 件
"
# 仕事を始める前に落ちた失敗は、直し方が決まっているので理由ごと知らせる
failed_auth=$(count_matching "^HARNESS_EVENT:failed .*reason=auth")
failed_limit=$(count_matching "^HARNESS_EVENT:failed .*reason=limit")
[ "$failed_auth" -gt 0 ] && notify_lines="${notify_lines}🔐 うち ${failed_auth} 件は claude のログイン切れ。Mac mini の画面のターミナルで claude → /login
"
[ "$failed_limit" -gt 0 ] && notify_lines="${notify_lines}⏸️ うち ${failed_limit} 件は claude の使用量の上限
"

if [ -n "$notify_lines" ]; then
  log ""
  log "📨 通知送信 (要対応あり)"
  prio="default"
  [ "$stuck_new" -gt 0 ] && prio="high"
  [ "$failed_auth" -gt 0 ] && prio="high"
  notify "$notify_lines
ログ: $RUN_LOG" "$prio"
else
  if [ "$skipped_stuck" -gt 0 ]; then
    log "📭 詰まりは ${skipped_stuck} 件あるが、いずれも通知済み。鳴らしません"
  else
    log "📭 要対応なし。通知はしません"
  fi
fi

# 1件も進まず失敗だけがある場合を failed とする。
# 既存PRによるスキップは失敗ではない。
if [ "$failed" -gt 0 ] && [ "$done_count" -eq 0 ] \
  && [ "$skipped_waiting" -eq 0 ] && [ "$skipped_stuck" -eq 0 ]; then
  echo "FINAL_STATUS=failed" >> "$RUN_LOG"
  log "❌ Nightly Harness 完了 (失敗のみ)"
  exit 1
fi
echo "FINAL_STATUS=success" >> "$RUN_LOG"
log "✅ Nightly Harness 完了"
exit 0
