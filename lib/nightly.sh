# shellcheck shell=bash
# nightly.sh — nightly-run.sh が使う、副作用のない関数 (テストから直接呼ぶ)。
# /bin/bash 3.2 で動くこと。

# nightly_rank_ideas <除外ラベル(空白区切り)> <本文の最低字数> <除外Issue番号(空白区切り)> <優先語(空白区切り)> [キューのラベル(既定 automation)]
#   標準入力: gh issue list --json number,title,body,labels の配列
#   標準出力: 夜間に自動で選んでよい Issue 番号を、優先度の高い順に1行ずつ
#
#   選ばないもの:
#     - 既にキューのラベル (LABEL_FILTER、既定 automation) が付いている (もう列に並んでいる)
#     - 除外ラベル (hold など、人が「流さない」と決めたもの) が付いている
#     - 本文が薄い (エージェントは本文だけを仕様として読む)
#     - 除外番号 (エージェントの PR を一度でも作ったもの、開いた PR が触れているもの)
#   優先度: 深刻度 (high 30 / mid 20 / なし 15 / low 10) + 再現済み 10 + タイトルに優先語 5。
#   同点なら古い Issue (番号が小さい) から。
nightly_rank_ideas() {
  local exclude_labels="$1" min_body="$2" exclude_nums="$3" words="$4" queue="${5:-automation}"
  jq -r \
    --arg ex "$exclude_labels" --argjson min "${min_body:-0}" \
    --arg skip "$exclude_nums" --arg words "$words" --arg queue "$queue" '
    ($ex | split(" ") | map(select(length > 0))) as $exl
    | ($skip | split(" ") | map(select(length > 0) | tonumber)) as $skipn
    | ($words | split(" ") | map(select(length > 0))) as $wl
    | [ .[]
        | . as $i
        | ([.labels[]?.name]) as $ls
        | select(($ls | index($queue)) | not)
        | select([$exl[] as $e | $ls | index($e)] | all(. == null))
        | select((.body // "" | length) >= $min)
        | select(($skipn | index($i.number)) | not)
        | {
            n: .number,
            s: ((if ($ls | index("sev:high")) then 30
                 elif ($ls | index("sev:mid")) then 20
                 elif ($ls | index("sev:low")) then 10
                 else 15 end)
               + (if ($ls | index("repro")) then 10 else 0 end)
               + (if ([$wl[] as $w | ($i.title // "") | contains($w)] | any) then 5 else 0 end))
          }
      ]
    | sort_by(-.s, .n)
    | .[].n'
}

# nightly_attempted_issues — 標準入力: gh pr list --state all --json number,state,headRefName,title
#   標準出力: エージェントが既に PR を作った Issue と、開いている PR がタイトルで触れている
#   Issue の番号 (空白区切り)。閉じた PR も数えるのは、人が却下した Issue を毎晩
#   作り直さないため。
nightly_attempted_issues() {
  jq -r '[ .[]
      | ( (.headRefName // "") | capture("^agent/issue-(?<n>[0-9]+)-") | .n ),
        ( select(.state == "OPEN") | (.title // "") | scan("#([0-9]+)") | .[0] )
    ] | unique_by(tonumber) | join(" ")'
}

# nightly_ledger_count <台帳ファイル> <repo> <秒>
#   台帳 ("epoch<TAB>repo<TAB>番号") のうち、直近 <秒> に <repo> で選んだ件数
nightly_ledger_count() {
  local file="$1" repo="$2" window="$3" now
  [ -f "$file" ] || { echo 0; return 0; }
  now=$(date +%s)
  awk -F '\t' -v r="$repo" -v since=$((now - window)) \
    '$2 == r && $1 >= since { c++ } END { print c + 0 }' "$file"
}

# digest_classify — 標準入力: gh pr list --json number,title,url,isDraft,labels,createdAt,headRefName,statusCheckRollup
#   標準出力: "<区分>\t#番号 タイトル\tURL" を、人が先に見るべき順に
digest_classify() {
  jq -r '
    def lbl: [.labels[]?.name];
    def ci: [.statusCheckRollup[]? | (.conclusion // .state // "")] as $s
      | if ($s | length) == 0 then "none"
        elif ($s | any(. == "FAILURE" or . == "ERROR" or . == "TIMED_OUT" or . == "CANCELLED")) then "fail"
        elif ($s | all(. == "SUCCESS" or . == "NEUTRAL" or . == "SKIPPED")) then "ok"
        else "pending" end;
    [ .[] | select((.headRefName // "") | startswith("agent/issue-"))
      | (lbl) as $l | (ci) as $c
      | { k: (if ($l | index("needs-attention")) or $c == "fail" then "1 🛑 詰まり"
              elif ($l | index("review-findings")) then "2 🔍 指摘あり"
              elif ($l | index("review-pending")) then "5 ⏳ レビュー中"
              elif ($l | index("needs-device-check")) then "3 📱 実機確認待ち"
              elif .isDraft then "5 ⏳ レビュー中"
              elif $c == "pending" then "5 ⏳ CI中"
              else "4 ✅ マージ判断待ち" end),
          t: "#\(.number) \(.title)", u: .url, c: .createdAt } ]
    | sort_by(.k, .c) | .[] | "\(.k)\t\(.t)\t\(.u)"'
}

# digest_since — 直近24時間に作られたエージェント PR の件数
digest_since() {
  local since
  since=$(date -u -v-24H '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -d '24 hours ago' '+%Y-%m-%dT%H:%M:%SZ')
  jq --arg s "$since" '[.[] | select((.headRefName // "") | startswith("agent/issue-")) | select(.createdAt >= $s)] | length'
}
