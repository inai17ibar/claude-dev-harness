# shellcheck shell=bash
# usage.sh — Claude のプラン使用量 (5時間枠・週の枠) を読み、夜間ジョブが
# 「もう1周回してよいか」を決めるための関数。/bin/bash 3.2 で動くこと。
#
# 値の出どころ (新しい順に使う):
#   1. claude -p --output-format stream-json --verbose の rate_limit_event。
#      ステータスラインは claude -p では呼ばれないが、この行は毎回出る。
#      usage_probe が短い問い合わせを1回投げて取る
#   2. ステータスラインが書き出したスナップショット (Stream Deck 用の
#      ~/.claude/stream-deck-usage.json)。新しければ問い合わせを省く
#
# 取った値は $HARNESS_DIR/usage/latest.json に、Stream Deck プラグインが読める
# 形 (rate_limits.five_hour / seven_day の used_percentage と resets_at) で残す。

USAGE_PARSER="${HARNESS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}/lib/usage_parse.py"

# usage_parse — 標準入力を読み "<5h%> <5hリセット> <週%> <週リセット>" を出す ("-" は不明)
usage_parse() {
  python3 -I "$USAGE_PARSER"
}

# usage_write_snapshot <出力ファイル> <5h%> <5hリセット> <週%> <週リセット> <出どころ>
usage_write_snapshot() {
  local out="$1" fp="$2" fr="$3" wp="$4" wr="$5" src="$6" tmp
  mkdir -p "$(dirname "$out")"
  tmp="$out.$$.tmp"
  python3 -I - "$fp" "$fr" "$wp" "$wr" "$src" > "$tmp" <<'PY' || { rm -f "$tmp"; return 1; }
import json, socket, sys, time
fp, fr, wp, wr, src = sys.argv[1:6]
rl = {}
if fp != "-" and fr != "-":
    rl["five_hour"] = {"used_percentage": int(fp), "resets_at": int(fr)}
if wp != "-" and wr != "-":
    rl["seven_day"] = {"used_percentage": int(wp), "resets_at": int(wr)}
print(json.dumps({"captured_at": int(time.time()), "source": src,
                  "host": socket.gethostname(), "rate_limits": rl}))
PY
  mv "$tmp" "$out"
}

# usage_snapshot_age <ファイル> — スナップショットの経過秒数。読めなければ失敗
usage_snapshot_age() {
  local f="$1" cap now
  [ -f "$f" ] || return 1
  cap=$(python3 -I -c 'import json,sys; print(int(json.load(open(sys.argv[1])).get("captured_at", 0)))' "$f" 2>/dev/null) || return 1
  [ -n "$cap" ] && [ "$cap" -gt 0 ] || return 1
  now=$(date +%s)
  echo $((now - cap))
}

# usage_probe <モデル> <生ログの保存先>
#   短い問い合わせを1回投げ、rate_limit_event を読んで1行で返す。
#   API キーで動いている (プラン枠が無い) ときや、行が出なかったときは失敗する。
usage_probe() {
  local model="${1:-haiku}" raw="$2" dir rc
  dir=$(mktemp -d)
  mkdir -p "$(dirname "$raw")"
  # 空のフォルダで、ツールもスラッシュコマンドも使わせずに1往復だけさせる。
  # ANTHROPIC_API_KEY があると API 課金側で動いてしまい、プラン枠が出ないので外す
  (
    cd "$dir" || exit 1
    env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN \
      claude -p --output-format stream-json --verbose --model "$model" \
        --disable-slash-commands --no-session-persistence \
        "Reply with just OK" < /dev/null
  ) > "$raw" 2>&1 &
  local pid=$!
  # 応答しない claude で夜間ジョブ全体が止まらないよう上限を置く
  local waited=0
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge 120 ]; then
      harness_kill_tree "$pid" 2>/dev/null || kill "$pid" 2>/dev/null
      break
    fi
    sleep 2
    waited=$((waited + 2))
  done
  wait "$pid" 2>/dev/null
  rmdir "$dir" 2>/dev/null || rm -rf "$dir"
  usage_parse < "$raw"
  rc=$?
  return "$rc"
}

# usage_read <スナップショット> <最大経過秒> <モデル> <生ログ> <保存先>
#   新しいスナップショットがあればそれを、無ければ問い合わせた値を返し、保存先に残す。
#   1行目に値、終了コード 0。どちらも取れなければ何も出さず 1。
usage_read() {
  local snap="$1" max_age="$2" model="$3" raw="$4" out="$5" age line src
  if age=$(usage_snapshot_age "$snap") && [ "$age" -le "$max_age" ] \
     && line=$(usage_parse < "$snap") && [ -n "$line" ]; then
    src="statusline"
  elif line=$(usage_probe "$model" "$raw") && [ -n "$line" ]; then
    src="harness-probe"
  else
    return 1
  fi
  # shellcheck disable=SC2086
  usage_write_snapshot "$out" $line "$src" 2>/dev/null || true
  printf '%s\n' "$line"
}

# usage_decide <今のepoch> <5h%> <週%> <週リセットepoch> <5h上限%> <週上限%> <ペース余裕%>
#   go なら "go" を出して 0。止めるなら "stop <理由>" を出して 1。
#   使用率が分からなければ "unknown" を出して 2 (呼び出し側が従来どおり1周だけにする)。
#
#   ペース: 週の枠がリセットまでの残り時間に対して使いすぎていないか。
#   経過した割合 (%) + 余裕 を超えていたら、このまま回すと週の途中で枠が尽きて
#   昼の手作業に残らないので止める。余裕に負の値を渡すとこの判定をしない。
usage_decide() {
  local now="$1" five="$2" week="$3" wreset="$4" five_cap="$5" week_cap="$6" margin="$7"
  local remain elapsed limit
  if { [ -z "$five" ] || [ "$five" = "-" ]; } && { [ -z "$week" ] || [ "$week" = "-" ]; }; then
    echo "unknown"
    return 2
  fi
  if [ "$five" != "-" ] && [ -n "$five" ] && [ "$five" -ge "$five_cap" ]; then
    echo "stop five_hour=${five}%>=${five_cap}%"
    return 1
  fi
  if [ "$week" != "-" ] && [ -n "$week" ]; then
    if [ "$week" -ge "$week_cap" ]; then
      echo "stop seven_day=${week}%>=${week_cap}%"
      return 1
    fi
    if [ "$margin" -ge 0 ] 2>/dev/null && [ -n "$wreset" ] && [ "$wreset" != "-" ]; then
      remain=$((wreset - now))
      [ "$remain" -lt 0 ] && remain=0
      [ "$remain" -gt 604800 ] && remain=604800
      elapsed=$((100 - remain * 100 / 604800))
      limit=$((elapsed + margin))
      if [ "$week" -gt "$limit" ]; then
        echo "stop seven_day_pace=${week}%>${limit}%(経過${elapsed}%+${margin})"
        return 1
      fi
    fi
  fi
  echo "go"
  return 0
}

# usage_hour_in <時> <開始> <終了>
#   時 (0-23) が [開始, 終了) に入るか。23→7 のように日をまたぐ指定も受ける。
usage_hour_in() {
  local h=$((10#$1)) s=$((10#$2)) e=$((10#$3))
  if [ "$s" -le "$e" ]; then
    [ "$h" -ge "$s" ] && [ "$h" -lt "$e" ]
  else
    [ "$h" -ge "$s" ] || [ "$h" -lt "$e" ]
  fi
}
