# shellcheck shell=bash
# shellcheck disable=SC2034  # nightly-run.sh に source されて使われる
# Nightly Harness 設定のサンプル。
#   cp nightly/config.example.sh ~/.claude-harness/nightly/config.sh
# して編集する。実際の設定はマシンごとに違うのでリポジトリには入れない。

# 対象リポジトリ (owner/repo)。配列でも空白区切り文字列でもよい。
REPOS=(
  # "inai17ibar/vlog-cockpit"
  # "inai17ibar/stune"
)

# このラベルが付いた Open Issue だけを対象にする
LABEL_FILTER="automation"

# 1リポジトリあたりの最大 Issue 数
MAX_ISSUES_PER_REPO=3

# 並行数。同時起動でエージェントが落ちるようなら 1 に下げる
MAX_PARALLEL=1

# モデル。省略すると $CLAUDE_MODEL (既定 claude-opus-5)
MODEL="claude-opus-5"

# ノート PC で電源未接続のときの最低バッテリー残量 (%)。Mac mini では実質無視される
MIN_BATTERY=30

# リポジトリを clone/更新する場所
REPOS_DIR="$HOME/repos"

# true なら spawn-agents を実際には呼ばない
DRY_RUN=false

# Slack 通知。plist には書かない。ここか $CLAUDE_HARNESS_DIR/env.sh に置く
# SLACK_WEBHOOK_URL="https://hooks.slack.com/services/..."

# ---- 夜に枠を使い切る (既定は無効。下は sTune を毎晩回す例) ----------------
# 夜の時間帯 [開始時, 終了時)。この間は使用量が許す限り周回して次の Issue に進む
# NIGHT_START=0
# NIGHT_END=8
# NIGHT_MAX_ROUNDS=4
# NIGHT_MAX_PARALLEL=2
#
# 使用量を見る。claude -p の rate_limit_event (5時間枠・週の枠) を周回ごとに読む。
# 読めないとき (API キー運用など) は従来どおり1周だけで止まる
# USAGE_AWARE=true
# NIGHT_FIVE_HOUR_CAP=90   # 夜は 5時間枠の 90% まで使う
# DAY_FIVE_HOUR_CAP=50     # 昼は自分の手作業に半分残す
# WEEK_CAP=95
# WEEK_PACE_MARGIN=15      # 週の枠を「経過割合+15%」より先に使っていたら止める。-1 で無効
#
# idea から自動で選ぶ。夜の時間帯だけ、automation の列が空いた分を優先度順に補充する。
# PR は作るがマージはしない (sTune には auto-merge.yml を置いていない)。朝に人が決める
# AUTO_PICK_MAX_PER_DAY=4
# AUTO_PICK_MAX_OPEN_PRS=5      # 未マージのエージェント PR がこれ以上なら選ばない
# AUTO_PICK_EXCLUDE_LABELS="hold wontfix needs-human"
# auto-merge.yml があるリポジトリは既定で自動選択しない (人を通らずマージされるため)
# AUTO_PICK_ALLOW_AUTOMERGE=false
