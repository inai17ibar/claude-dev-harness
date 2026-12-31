# Claude Dev Harness

GitHub Issue を Claude Code のエージェントに並行で解かせるための、macOS 向けシェルハーネス。

Issue 番号を渡すと、リポジトリごとに独立した git worktree を切り、そこでエージェントを走らせ、
コミットから PR 作成・自動マージまで通します。同じタスクを N 回試して一番良い結果を選ぶ
`ccx-run`、実行状況を見るダッシュボード、Claude Code の hooks によるライフサイクル制御が付属します。

```bash
spawn-agents --pr 42 51 67     # 3つの Issue を並行で実装して PR を作る
ccx-run -n 3 "認証フローを設計して"  # 3案作らせて比較・採用
worktree-clean                 # マージ済みの worktree を片付ける
harness-dashboard              # http://localhost:8765 で状況を見る
```

## 動作要件

| | |
|---|---|
| OS | macOS (Linux でも CLI は動くが、通知まわりは macOS 前提) |
| シェル | **bash 3.2 で動きます**。macOS 標準の `/bin/bash` のままで構いません |
| 必須 | `git` `gh` `jq` `node` `python3` |
| 任意 | `tmux` (`-m tmux`)、`shellcheck` (開発時) |
| その他 | `claude` CLI が認証済みであること (`gh auth login` も) |

> bash 4+ 専用の機能 (`wait -n`, 連想配列, `mapfile`) は使っていません。
> Homebrew の bash を入れる必要はありません。むしろ `/usr/local/bin` に x86_64 版が
> 残っている環境では [トラブルシュート](#トラブルシュート) の問題を踏みます。

## インストール

```bash
git clone https://github.com/inai17ibar/claude-dev-harness.git ~/src/claude-dev-harness
cd ~/src/claude-dev-harness
./setup.sh
source ~/.zshrc
```

`setup.sh` は冪等です。更新したいときは `git pull && ./setup.sh` で構いません。

やること:

1. `~/.claude-harness/` にログ・状態のディレクトリを作る
2. `bin/*.sh` を `/usr/local/bin`（無ければ `~/.local/bin`）にシンボリックリンク
3. `~/.claude/settings.json` に hooks を**マージ**する（既存の設定は残す）
4. `skills/` を `~/.claude/skills/` に配置
5. `~/.zshrc` の環境変数ブロックを更新する

```bash
./setup.sh --dry-run     # 何をするか見るだけ
./setup.sh --skip-zshrc  # ~/.zshrc を触らない
./setup.sh --uninstall   # リンク・hooks 設定・zshrc ブロックを外す（ログは残す）
```

hooks と CLI は**このリポジトリを直接指します**。コピーではないので、`git pull` すれば
そのまま反映されます。

## コマンド

### spawn-agents — 複数 Issue を並行で解く

```bash
spawn-agents 42 51 67                          # 並行で実装（PR は作らない）
spawn-agents --pr 42 51 67                     # PR 作成まで
spawn-agents --merge 42 51 67                  # PR + 自動マージ（CI 通過後）
spawn-agents --model claude-sonnet-5 -j 5 --pr 1 2 3 4 5
spawn-agents -m tmux 42 51                     # tmux で各エージェントのログを見ながら
spawn-agents --dry-run 42 51                   # 実行計画だけ
```

| オプション | 説明 |
|---|---|
| `-m, --mode` | `parallel`(既定) / `tmux` / `sequential` |
| `-j, --jobs N` | 並行数の上限（既定 3）。Issue が多くてもこの数ずつバッチ実行 |
| `-p, --pr` | 完了後に PR を作る |
| `--merge` | `--pr` + 自動マージ。`--auto` が使えなければ即マージにフォールバック |
| `--admin` | ブランチ保護を bypass して強制マージ |
| `--model` | モデル（既定 `claude-opus-5`） |
| `-b, --base` | ベースブランチ（既定はリポジトリの既定ブランチ） |
| `-t, --timeout` | 1エージェントの上限秒数（既定 3600、`0` で無制限） |
| `--no-review` | PR 作成後の自動レビューを行わない |
| `--review-model M` | レビューに使うモデル（既定: 実装と同じ） |
| `-f, --force` | 未マージ PR がある Issue も再実装する |
| `-d, --dry-run` | 実行計画だけ表示 |

**worktree の置き場所**は `$WORKTREES_BASE/<リポジトリ名>-issue-<番号>/` です。
リポジトリ名を含めるのは、別リポジトリの同じ番号の Issue と衝突させないため。
ブランチは `agent/issue-<番号>-<timestamp>`。

**既に未マージの PR がある Issue はスキップ**します（`--force` で上書き）。
launchd などで定期的に回したときに、同じ Issue を何度も実装し直さないためです。

スキップは2種類に分けて記録します。この区別が無いと、**CI が落ちた PR が
レビュー待ちの PR と同じ「スキップ」に見え、Issue が永久に塞がれたまま
誰も気づけません**。

| 区分 | 中身 | 放置すると |
|---|---|---|
| `waiting` | CI 実行中 / レビュー待ち | いずれ進む |
| `stuck` | CI 失敗 / コンフリクト | 人が見るまで永久に止まる |

`stuck` のときはログに `🛑` を出し、nightly のサマリーと Slack 通知でも
別枠にして PR 番号と落ちたチェック名を並べます。

**タイムアウト**した場合もそこまでのコミットがあれば PR を作ります。ログ末尾には
`AGENT_DONE:<番号>` または `AGENT_TIMEOUT:<番号>` が入ります（ダッシュボードの成功判定に使用）。

### PR の自動レビュー

PR を作ったあと、その差分を自動でレビューして PR にコメントします。CI とは別物です。
**CI は「動くか」を見ますが、レビューは「この直し方でよいか」を見ます** —
テストが通っていても仕様とズレていたり、境界条件を落としていたりするものを拾います。

**レビューが終わるまでは自動マージしません。** レビューする PR は Draft として作成します。
ラベルだけでは PR 作成後の別 API との競合を防げないため、Draft をマージ禁止の境界にします。
レビュー完了とラベルの引き継ぎを API で確認した後だけ Ready にします。
作成・ラベル設定・状態取得・Ready への変更に失敗した場合は、自動マージへ進みません。
Draft が残った場合は、ログと PR の差分・レビュー結果を確認してから手動で対応してください。
既存の通常 PR に後からラベルを付ける方式より、作成直後の無防備な時間をなくせます。
停止通知には `gh pr view --json url` で取得した実際の PR URL を使用します。

 PR は `review-pending` ラベルを付けた状態で
作られ、レビューが終わると harness が外します。CI が十数秒で通るリポジトリでも、
レビューより先にマージされることはありません。

**指摘があった PR は自動マージを止めます。** `review-findings` ラベルを付けてから
`review-pending` を外します。人が読んで納得したら**ラベルを外すと自動マージが再開**します
（＝ラベルを外すことが承認の操作になります）。指摘が無ければ `review-pending` が外れて
そのまま自動で流れます。レビューが時間切れや空の結果に終わった場合も、指摘ありと同じく止めます。
`--no-review` でレビュー自体を止められます（`review-pending` も付けません）。

これを効かせるには、リポジトリ側の auto-merge ワークフローがラベルを見る必要があります。
`templates/auto-merge.yml` をそのまま置いてください。

指摘が無ければ `REVIEW: 指摘なし` とだけ返します。水増しした指摘は本物の指摘を
見えなくするので、無理に絞り出させない指示にしてあります。

実例（テストは通るが問題のある実装に対して）:

```
REVIEW: 要確認 3件

- src/percentile.js: numbers.sort(...) で入力配列を破壊的に並び替えている。
  既存の src/median.js は [...numbers].sort(...) としており、規約から外れている。
- src/percentile.js: p = 100 のとき idx = numbers.length となり範囲外アクセス。
- src/percentile.js: 空配列で undefined を返す。median は NaN で揃っていない。
```

レビュアーは worktree の中で動かします。差分だけ渡すより周辺のコードを読めたほうが
精度が上がるためです。読むだけのはずなので、**終わったあとに worktree が変わっていないか
必ず確認し、変わっていれば元に戻します**。

### harness-repo — リポジトリを登録する

新しいプロジェクトやリポジトリを harness に任せるときは、常時稼働マシンで1行です。
ダッシュボードの進捗画面（`/progress`）の「＋ リポジトリを追加」からも同じことができます
（iPhone からも可）。

```bash
harness-repo add inai17ibar/new-app            # 既にある GitHub リポジトリを登録
harness-repo add inai17ibar/new-app --create   # GitHub に private で作ってから登録
harness-repo list                              # 登録済み (config.sh の分には印が付く)
harness-repo remove inai17ibar/new-app         # 登録を外す (GitHub と clone はそのまま)
```

登録すると次のことをします。

1. GitHub にあるか、あなたが push できるかを確かめます（エージェントがブランチを作れないものは登録しません）
2. harness が使うラベル（`automation` `idea` `review-pending` `review-findings` `needs-attention` `needs-device-check`）を作ります。既にあるものは変えません
3. 登録簿 `~/.claude-harness/repos.txt` に足します
4. nightly と同じ場所（`config.sh` の `REPOS_DIR`）に clone します。チャット欄がすぐにコードを読めるようにするためです

次の nightly から `automation` の Issue を実装し、朝のまとめ・進捗・レビュー・相談の各画面にも出ます。
ダッシュボードの再起動は要りません。続けて `/chat` で相談すれば、最初の Issue まで画面だけで作れます。

nightly・朝のまとめ・ダッシュボードは、`config.sh` の `REPOS` と `repos.txt` を合わせたものを対象にします。
`config.sh` は人が書くファイルなので、`harness-repo` は書き換えません。
自動マージさせたいリポジトリには、`templates/auto-merge.yml` を `.github/workflows/` に置いてください（これは手で行います）。

### ccx-run — N 回実行してベストを選ぶ

```bash
ccx-run -n 3 "UserService をリファクタして"
ccx-run -t exact --test "npm test" "Issue #42 を修正して"
ccx-run -n 5 --test "npm test" --auto-pick "フレーキーなテストを直して"
```

`explore`（既定, 3回）と `exact`（1回）の2種類。`--test` を渡すと各試行でテストを走らせて
結果を並べます。`--pick N` / `--auto-pick` で対話なしに採用でき、採用した試行は
現在のブランチに cherry-pick されます。

### worktree-clean — 後片付け

```bash
worktree-clean --dry-run    # 削除対象を見るだけ
worktree-clean              # マージ済みブランチと worktree を削除
worktree-clean --all-repos  # 他リポジトリの残骸も対象にする
```

`$WORKTREES_BASE` は全リポジトリで共有されるため、**既定では自分のリポジトリ名で始まる
ディレクトリしか触りません**。`--all-repos` を付けても、他のリポジトリに現役登録されている
worktree はスキップします。

### nightly / weekly-audit — 常時稼働マシンでの自律運用

常時起動しているマシン (Mac mini など) に launchd で登録すると、`automation` ラベルの付いた
Issue を自動で実装し PR を作ります。ノート PC には入れないでください
(蓋を閉じている間は走らず、起きた瞬間にまとめて走ります)。

```bash
cp nightly/config.example.sh ~/.claude-harness/nightly/config.sh
vi ~/.claude-harness/nightly/config.sh   # REPOS を書く (あとから増やすときは harness-repo add)
./launchd/install.sh --dry-run           # 生成される plist を確認
./launchd/install.sh
```

| ジョブ | スケジュール | 動作 |
|---|---|---|
| `com.harness.nightly` | 0〜22時の偶数時 | `automation` ラベルの Issue を `spawn-agents --pr` で実装。夜は使用量を見ながら周回する (下記) |
| `com.harness.weekly-audit` | 水・土 7:00 | コードベースを監査して `idea` ラベルの Issue を起票するだけ (実装はしない) |
| `com.harness.morning-digest` | 7:30 | 夜のうちに立った PR を状態ごとに1通にまとめて通知する (読むだけ) |

#### 夜に枠を使い切る

サブスクの枠は使わなければ5時間ごと・週ごとに消えます。寝ている間に使い切り、
朝はマージを判断するだけ、という回し方を `config.sh` で有効にできます (既定はすべて無効で、従来どおり1周だけ)。

| 設定 | 既定 | 中身 |
|---|---|---|
| `NIGHT_START` / `NIGHT_END` | `0` / `8` | 夜の時間帯 `[開始, 終了)` |
| `NIGHT_MAX_ROUNDS` | `1` | 1回の起動で回す周回数。周回ごとに使用量を見て、余っていれば次の Issue に進む |
| `NIGHT_MAX_PARALLEL` | (`MAX_PARALLEL`) | 夜の並行数 |
| `USAGE_AWARE` | `false` | 周回の前に5時間枠・週の枠を読む。読めなければ1周で止まる |
| `NIGHT_FIVE_HOUR_CAP` / `DAY_FIVE_HOUR_CAP` | `90` / `50` | 5時間枠がこの % 以上なら次の周回を始めない。昼は手作業に残す |
| `WEEK_CAP` / `WEEK_PACE_MARGIN` | `95` / `15` | 週の枠の上限と、「経過割合 + 余裕」より先に使っていたら止める余裕 (`-1` で無効) |
| `AUTO_PICK_MAX_PER_DAY` | `0` | `>0` で、夜だけ `automation` の列が空いた分を `idea` から優先度順に選ぶ (24時間あたりの上限) |
| `AUTO_PICK_MAX_OPEN_PRS` | `5` | エージェントの未マージ PR がこれ以上なら選ばない (朝に見られる量に抑える) |

使用量は `claude -p --output-format stream-json --verbose` が毎回出す `rate_limit_event` から読みます
(ステータスラインは `claude -p` では呼ばれません)。周回の前に短い問い合わせを1往復投げ、
結果を `~/.claude-harness/usage/latest.json` に Stream Deck プラグインと同じ形で残します。
ステータスラインが書いた `~/.claude/stream-deck-usage.json` が10分以内なら問い合わせは省きます。
`rate_limit_event` の中身の形は公開されていないので、読めないときは
`~/.claude-harness/usage/last-probe.jsonl` に生の出力が残ります。

自動選択の優先度は「深刻度 (high/mid/なし/low) + 再現済み + タイトルにデータ消失系の語」で、同点なら古い順。
`hold` `wontfix` `needs-human` が付いたもの、本文が薄いもの、エージェントが一度でも PR を作ったもの
(人が閉じたものを毎晩作り直さないため)、開いている PR がタイトルで触れているものは選びません。
選んだ Issue には `automation` を付けてコメントを残すので、止めたければ `automation` を外して `hold` を付けます。
**`auto-merge.yml` を置いたリポジトリでは既定で自動選択しません** (選んだものが人を通らずマージされるため)。

#### 実機での確認が要る変更は PR で止める

テストでは確かめきれず、アプリを実際に起動したりデバイスをつないだりして確かめる必要がある変更は、
`needs-device-check` ラベル付きの **Draft PR のまま止めます**。自動レビューが終わっても Ready にせず、
`--merge` でも自動マージを予約せず、`auto-merge.yml` もこのラベルがあればマージしません。

どれが該当するかは2通りで決まります。

- Issue に `needs-device-check` が付いている (人が付けるか、監査が「実機でしか確かめられない」と判断して付ける)
- 実装したエージェントが `NEEDS_DEVICE_CHECK: <手順>` を出力した。手順は PR 本文の「📱 実機での確認」に載る

実機で確かめたら、ラベルを外して Ready にしてからマージしてください。朝のまとめでは「📱 実機確認待ち」として並びます。

#### weekly-audit の観点と再現テスト

監査は1回ごとに観点を1つに絞って深く見ます (週2回なので、6観点を3週で1周します)。同じ問いで毎週見ると、同じ種類の Issue
ばかりが出て、見ていない観点は永久に見ないままになるためです (sTune では34件中
セキュリティが0件でした)。

| 観点 | 探すもの |
|---|---|
| `data-integrity` | データが消える・壊れる・食い違う経路、途中失敗の後始末 |
| `error-surfacing` | 失敗が成功に見える、エラーが画面に出ない |
| `security` | 信頼できない入力が権限のある処理に届く経路 |
| `scale` | データが100倍になったときに破綻する処理 |
| `promises` | README・UI・API が約束しているのに未実装・未配線の機能 |
| `tests` | 壊れても気づけない場所 |

監査は nightly が使う `~/repos` の clone には触れず、GitHub から取り直した使い捨ての clone
(サンドボックス) で走らせます。push 先は無効化し、npm のライフサイクルスクリプトも止めます。
`node_modules` は `~/repos` 側にあれば APFS の複製 (`cp -c`) で借りるので、監査で書き換えても元には
影響しません。終了時 (シグナルや打ち切りを含む) にサンドボックスは消え、次回の起動時にも残骸を掃除します。

起票前に失敗するテストを書いて問題が実在するかを確かめ、再現できたものには `repro` を付けて
テストのコードを本文に載せます。サンドボックスは捨てるので、テストは本文にだけ残ります
(実装するエージェントが本文から書き起こし、完了判定に使います)。テストが通ってしまったものは
起票しません。ほかに深刻度 (`sev:high` / `sev:mid` / `sev:low`) と観点 (`audit:<観点>`) の
ラベルが付きます。重複チェックは Open な Issue に加えて、直近90日に閉じた Issue と Open な PR も
見ます (タイトルは制御文字を落とし、データとして渡します)。

設定は `~/.claude-harness/audit/config.sh` で上書きします。

```bash
AUDIT_REPOS=("inai17ibar/stune")
AUDIT_LENSES="security data-integrity error-surfacing"  # 回す観点と順番
AUDIT_REPRO=true          # false で再現テストを書かず、再現手順だけを書く
AUDIT_TIMEOUT=2700        # 1リポジトリあたりの上限秒数 (0 で無制限)。長引くと 8:00 の nightly と重なる
AUDIT_AUTO_PROMOTE=0      # >0 で repro かつ sev:high のものをこの件数まで automation に昇格
```

**監査エージェントには `automation` を付けさせません。** プロンプトで禁じたうえで、今回起票した
Issue に付いていたら実行後に外し、通知に出します。昇格は `AUDIT_AUTO_PROMOTE` の規則によるものだけです。
ただし gh の権限では「Issue を作れるがラベルは触れない」に分けられないので、技術的に不可能には
なっていません。監査の実行中 (7:00〜) に付いたものを、8:00 の nightly が後始末より先に拾う余地は残ります。
`AUDIT_AUTO_PROMOTE` は既定で 0 (人が選ぶ) です。上げると、昇格した Issue はその日の nightly が
実装し、**自動レビューで指摘が無ければ自動マージまで進みます。** 人の判断を挟みたいなら 0 のままにしてください。
二重起動はロック (`~/.claude-harness/audit/.lock`) で防ぎます。

```bash
AUDIT_LENS=security nightly/weekly-audit.sh   # 観点を指定して手動で1回走らせる
```

想定している回し方は「`idea` で溜める → 人間が選んで `automation` を付ける → 夜間に実装されて
PR が立つ → 朝レビューしてマージ」です。

集計は `spawn-agents` が出す `HARNESS_EVENT:` マーカーを数えます。ログの日本語文言を
grep する作りだと、文言を1文字直した瞬間に黙って 0 件と報告されるためです。

```
HARNESS_EVENT:agent_done issue=42
HARNESS_EVENT:skipped issue=35 pr=42 reason=open_pr
HARNESS_EVENT:pr_created issue=42 url=https://github.com/...
HARNESS_EVENT:merge_scheduled issue=42 pr=48
```

`SLACK_WEBHOOK_URL` などの秘密は plist に焼かず、`~/.claude-harness/env.sh` か
nightly の `config.sh` に置きます (plist に埋めると生成時のシェルの値が固定化します)。

```bash
launchctl kickstart -p gui/$(id -u)/com.harness.nightly   # 手動で1回走らせる
tail -f ~/.claude-harness/nightly/launchd-stdout.log
./launchd/install.sh --uninstall                          # 解除
```

### harness-dashboard — 観測とレビュー

```bash
harness-dashboard              # http://localhost:8765
harness-collect-metrics | jq .summary   # 引数なし (git の外) なら登録済みの全リポジトリ
```

| URL | 中身 |
|---|---|
| `/` | 実行数・成功率・最近の実行ログ。登録済みの全リポジトリをまとめて数え、リポジトリ別の内訳も出す（上の選択欄で 1 つに絞れる）。ログイン切れ・使用量の上限で始められなかった実行は成功率に入れない |
| `/review` | **レビュー画面。** 要対応の PR / レビュー待ち / idea バックログを一覧し、画面から操作できる |
| `/progress` | **リポジトリ別の進捗。** automation の Issue が今どこにいるか（実行中・詰まり・確認待ち・自動で進行中・順番待ち）と、直近7日のマージ、idea の数、nightly の状態（実行中 / ログイン切れ / 3回連続失敗で停止） |
| `/summary` | **日報。** 今日・昨日（← → で過去 90 日まで）に起きたことを 1 画面に。nightly のエージェントが各 Issue で何をしたか（PR 作成・指摘で停止・実機確認待ち・失敗）と、マージ・開いた PR・作った / 閉じた Issue・既定ブランチへのコミット。「AI でまとめる」で Claude が文章の日報にする |
| `/chat` | **相談。** リポジトリを選んで話しかけると、Claude がコードを読みながら夜間ジョブに渡す Issue の下書きを作る。直してから `idea` か `automation` を選んで作成する |

チャット欄の Claude に渡すのは、ファイルを読む道具（Read / Grep / Glob）だけです。
コードを変えたりコマンドを実行したりはせず、変更はここで作った Issue を夜間ジョブが拾って
行います。作業ディレクトリは nightly と同じ clone（`config.sh` の `REPOS_DIR`、既定
`~/repos/<名前>`）で、まだ clone が無いリポジトリでは、コードを読まずに答えます。
会話はブラウザ（localStorage）にだけ残り、サーバーは覚えません。Issue を作るのは
「Issue を作成」を押したときだけで、`automation` を選ぶと確認を挟みます。
モデルは `env.sh` の `HARNESS_CHAT_MODEL`（既定 `sonnet`）で変えられます。
1 往復は数セント・10〜30 秒ほどです。

日報の「AI でまとめる」は、その日の記録（JSON）だけを Claude に渡して文章にさせます。
道具は何も渡しません（`--tools ""`）。まとめは `~/.claude-harness/summaries/<日付>.json` に
保存し、次に開いたときはそれを出すので、押したときだけ費用がかかります（1 回数セント）。
今日の分は押した時点までの内容なので、夜にもう一度「まとめ直す」と 1 日分になります。
日付の区切りは Mac mini のタイムゾーンです。

進捗画面は GitHub の状態と nightly のログ（`~/.claude-harness/nightly/logs/run-*.log`）を
突き合わせます。GitHub だけでは「エージェントが今書いている最中」と「失敗して止まった」が
区別できないためです。失敗した Issue には、直近の nightly で何が原因だったか
（ログイン切れ・使用量上限・時間切れ・どの段階か）を添えます。読むだけの画面で、操作はしません。

レビュー画面からできる操作は4つだけです。

| ボタン | 中身 |
|---|---|
| 承認（指摘を了承） | `review-findings` を外す。自動マージが設定されていれば再開する |
| マージ | `gh pr merge --merge --delete-branch` |
| 流す | idea に `automation` を付ける。本文が薄いものは確認を挟む |
| 取り消す | `automation` を外す |

対象リポジトリは `$CLAUDE_HARNESS_DIR/repos.txt`（1行1つ）→ nightly の `config.sh` の
`REPOS` → カレントリポジトリ、の順に決まります。

#### MacBook や iPhone から開く（Tailscale）

常時稼働マシンで常駐させ、`tailscale serve` で tailnet の中にだけ HTTPS で出します。

```bash
echo 'export HARNESS_DASHBOARD_PORT=8766' >> ~/.claude-harness/env.sh   # 8765 が空いていれば不要
launchd/install.sh                                                     # com.harness.dashboard も登録される
tailscale serve --bg --https=443 http://127.0.0.1:8766
```

`https://<マシン名>.<tailnet>.ts.net/` と `/review`・`/progress`・`/summary`・`/chat` を、MacBook のブラウザや iPhone の
Safari（Tailscale アプリを入れた状態）で開けます。iPhone では共有メニューから
「ホーム画面に追加」しておくとアプリのように開けます。

**開けるのは、そのマシンの持ち主の Tailscale アカウントの端末だけです。**
サーバーは 127.0.0.1 にしか bind せず、外から届くのは `tailscale serve` が中継したものだけです。
中継には端末の持ち主（`Tailscale-User-Login`）が付くので、それが持ち主と一致しないもの
（tailnet を共有している他人、タグ付きの端末）は 403 にします。知らないホスト名で
届いたもの（DNS リバインディング）も弾きます。名前と持ち主は起動時に `tailscale status` から
取るので設定は要りません。変えたいときは `env.sh` に `HARNESS_DASHBOARD_HOSTS` /
`HARNESS_DASHBOARD_LOGINS`（空白区切り）を書きます。

**画面から GitHub を書き換えられるので、守りを2枚かけています。**
サーバーは `127.0.0.1` にしか bind せず、書き込み API は起動ごとに生成する
トークンを要求します（同じ localhost で開いている別のページから勝手に叩かれないため）。
実行できるのは上の4操作と、チャット欄からの Issue 作成だけで、`gh` に渡す引数はサーバー側の表から組み立てます。
リクエストの文字列をコマンド行に流さないので、番号やリポジトリ名に何を入れても
別のコマンドにはなりません。

### harness-preview — PR を Mac mini でビルドして URL で見る

エージェントの PR（または既定ブランチ）を Mac mini でビルドし、
`https://<マシン名>.<tailnet>.ts.net:9001/` のような URL で、MacBook や iPhone から開けるようにします。
ダッシュボードの進捗画面（`/progress`）で、PR の行の「▶ プレビュー」か、リポジトリ名の横の
「▶ 既定ブランチをプレビュー」を押すと始まります。ビルドの様子とログ、URL、「停止」は画面上部に出ます。

```bash
harness-preview start owner/repo --pr 12   # PR をビルドして公開 (--ref BRANCH、省略で既定ブランチ)
harness-preview start owner/repo --pr 12 --comment   # 用意できたら (失敗したら) PR にコメント
harness-preview list                       # 枠ごとの状態と URL (JSON)
harness-preview stop 9001                  # 止めて片付ける
```

ビルドと起動の手順は、リポジトリに置く **レシピ** `.harness/preview.json` に書きます。
レシピのあるリポジトリにだけボタンが出ます（リポジトリに置きたくなければ
`~/.claude-harness/previews/recipes/<名前>.json` に置くと、そちらが優先されます）。

```jsonc
// アプリを起動して見せる。start は 127.0.0.1:$PORT で待ち受けること
{"kind": "web",
 "setup": ["npm ci"], "build": ["npm run build"],
 "start": "npx next start -H 127.0.0.1 -p $PORT",
 "ready_path": "/",                 // 起動を待つときに叩くパス (既定 /)
 "env_files": [".env.local"]}       // clone にある秘密のファイルを写す (git には入れない)

// ビルドしたファイルを配る (Android の APK など)。URL を開くとダウンロードの一覧が出る
{"kind": "file",
 "build": ["./gradlew --no-daemon assembleDebug"],
 "files": ["app/build/outputs/apk/debug/*.apk"]}
```

- **nightly の PR は自動で:** レシピのあるリポジトリでは、spawn-agents が PR を作った直後にプレビューを始め、用意できたら URL を PR にコメントします（`--comment`）。
  - 止めたいときは `HARNESS_AUTO_PREVIEW=false`（`env.sh`）。
  - 公開リポジトリの PR には URL を書かず、「ダッシュボードの進捗画面から開けます」とだけ書きます。Tailscale のマシン名を出さないためです。
  - 失敗したときもコメントします。ログは PR に貼らず、進捗画面で見ます（秘密が混じることがあるため）。
- **ビルドは 1 つずつ:** 同時にビルドするのは 1 つだけで、残りは前のビルドが終わるのを待ちます。Mac mini では nightly のエージェントも動いているためです。
- **枠:** 同時に開けるのは 3 つまでです（`HARNESS_PREVIEW_PORTS`、既定 `9001 9002 9003`）。
  - 埋まっているときに新しく始めると、いちばん古いものを止めます。
  - 同じ PR をもう一度押すと、作り直します。
- **期限:** 12 時間たつと自動で止めます（`HARNESS_PREVIEW_TTL_HOURS`）。
- **ビルドの上限:** 20 分です（`HARNESS_PREVIEW_BUILD_TIMEOUT` 秒）。
- **開ける人:** ダッシュボードと同じく、このマシンの持ち主の Tailscale ログインだけです。
  - `tailscale serve` とアプリの間に、ログインを確かめる中継を挟んでいます。
  - tailnet を共有している他人や、タグ付きの端末からは開けません。
- **片付け:** 止めると `tailscale serve` の枠、アプリ、作業用の worktree を片付けます。
  ログは `~/.claude-harness/previews/<枠>/build.log` に残ります。
- **ビルドの中身:** ビルドするのは PR のコードそのものです。
  - nightly のエージェントと同じく、自分のリポジトリだけを前提にしています。
  - フォークからの PR は扱いません。
  - ビルドの環境は nightly と同じ `env.sh`（`JAVA_HOME` など）です。
- **アプリから見たリクエスト:** アプリには `127.0.0.1:$PORT` で開かれたように見せます。
  - `Host` は `127.0.0.1:$PORT` に書き換えます。
  - プレビュー自身の URL から来た `Origin` も `http://127.0.0.1:$PORT` に書き換えます。Origin を確かめるアプリが、プレビューからの POST を弾かないようにするためです。
  - よそのサイトから来た `Origin` は書き換えず、そのまま渡します。
- **使えない機能:** WebSocket（開発サーバーのホットリロードなど）は中継できません。
  `next dev` ではなく、ビルドしてから `next start` する形で書いてください。

#### iOS のプレビュー（iPhone に直接インストール）

`file` のレシピで `.ipa` を配ると、一覧のページに「iPhone にインストール」のボタンが出ます。iPhone の Safari で URL を開いて押すと、そのままホーム画面にアプリが入ります（`itms-services` の manifest を、プレビューの URL から配ります）。

```jsonc
{"kind": "file",
 "setup": ["xcodegen generate"],
 "build": ["harness-ios-build --project App.xcodeproj --scheme App --out build/harness"],
 "files": ["build/harness/export/*.ipa"]}
```

- **署名:** `harness-ios-build` が開発用の署名（`--method debugging`）でビルドします。入るのは、Apple Developer に登録済みの端末だけです。
- **証明書とプロファイル:** App Store Connect の API キーで、Xcode の自動署名が取ってきます（`-allowProvisioningUpdates`）。Mac mini で Xcode にログインする必要はありません。
- **一度だけの準備:** `~/.claude-harness/env.sh` に次を書きます。
  - `HARNESS_APPLE_TEAM_ID`: Team ID。
  - `HARNESS_ASC_KEY_PATH`: API キー（`.p8`）のパス。`chmod 600` で置きます。
  - `HARNESS_ASC_KEY_ID`: キー ID。
  - `HARNESS_ASC_ISSUER_ID`: Issuer ID。
  - `HARNESS_KEYCHAIN` と `HARNESS_KEYCHAIN_PASSWORD`: 署名用の専用キーチェーン。SSH や launchd から動かすときは、ログインキーチェーンが開いていないので必須です。
- **専用キーチェーンの作り方:** パスワードは画面に出さず、env.sh にだけ書きます。
  ```bash
  kc="$HOME/Library/Keychains/harness.keychain-db"; pw=$(openssl rand -hex 24)
  security create-keychain -p "$pw" "$kc"
  printf 'export HARNESS_KEYCHAIN="%s"\nexport HARNESS_KEYCHAIN_PASSWORD=%s\n' "$kc" "$pw" >> ~/.claude-harness/env.sh
  unset pw
  ```
  - 開発用の証明書がまだ無いときは、`harness-ios-build` が archive の間だけ既定のキーチェーンをこれに切り替えます。Xcode が新しい証明書の秘密鍵を既定のキーチェーンに保存するためです。
- **「Revoke certificate … private key is not installed」と出たら:** 前に鍵を保存できずに失敗して、鍵の無い証明書が Apple 側に残っています。developer.apple.com の Certificates で、その Mac 用の Apple Development 証明書を取り消してから、もう一度ビルドしてください。
- **「PLA Update available」と出たら:** Apple Developer の規約が更新されています。Account Holder が developer.apple.com/account で同意してください。

## idea → automation の受け渡し

夜間ジョブは `automation` ラベルの付いた Issue しか触りません。**ラベルが付くまで
何も起きない**のがこの設計の要で、逆に言うと選別が滞るとジョブは毎晩空振りします
（実際に8日間そうなっていました）。

| 段階 | 手段 |
|---|---|
| 思いつきを記録する | `idea` スキル。1行言うだけで `idea` ラベルの Issue になる |
| 機械が探す | `weekly-audit`。水・土 7:00 に回ごとに観点を替えて監査し、再現テストつきで `idea` を起票する |
| **選ぶ** | **`idea-triage` スキル。「選別して」で一覧を出し、番号で選ぶ** |
| 実装する | nightly / `spawn-agents` |

選別で見るのは3点です。`skills/idea-triage/scripts/backlog.sh` が一覧に出します。

- **本文の薄さ** — エージェントは Issue 本文だけを仕様として読みます。`idea` スキルは
  思考を止めないため本文を空で登録するので、薄いものは流す前に本文を書く必要があります
- **未マージ PR の有無** — あるとラベルを付けても nightly はスキップします
- **古さ** — 大きな移行を挟んでいると前提が変わっています

## Hooks

`setup.sh` が `~/.claude/settings.json` に登録します。

| hook | タイミング | 動作 |
|---|---|---|
| `post-write.sh` | Write/Edit の後 | Prettier / ESLint / ruff / gofmt / rustfmt / shfmt。**プロジェクトに入っているものだけ**使う（`npx --no-install`） |
| `safety-guard.sh` | Bash 実行前 | 破壊的コマンドをブロック（終了コード 2） |
| `on-stop.sh` | セッション終了時 | 自動コミット → ログ → Slack / macOS 通知 |
| `auto-commit.sh` | 同上（on-stop から） | `agent/issue-*` `ccx/trial-*` ブランチの未コミット変更を拾う |
| `session-start.sh` | セッション開始時 | ブランチ・担当 Issue 本文をコンテキストに注入 |

フック入力は **標準入力の JSON** から読みます（`.tool_input.command` など）。
`CLAUDE_TOOL_INPUT_*` のような環境変数は渡ってこないので、そこを読んでいる実装は
黙って何もしません。

### safety-guard のカスタマイズ

`rm -rf /tmp/build` や `rm -rf node_modules` のような正当なコマンドを止めないよう、
パターンは削除対象を最後まで見て判定します。`tests/run-tests.sh` に
「止めるべき」「通すべき」の両方のケースを置いてあります。

追加・除外はファイルで足せます（1行1正規表現、`#` でコメント）。

```bash
~/.claude-harness/safety-allow.txt   # 合致したら常に許可（最優先）
~/.claude-harness/safety-block.txt   # 追加でブロック
```

## 環境変数

`setup.sh` が `~/.zshrc` に `# >>> claude-dev-harness >>>` で囲んだブロックとして書きます。
手で足さないでください（同じ export が何度も積まれる事故が起きます）。

| 変数 | 既定 | 説明 |
|---|---|---|
| `CLAUDE_MODEL` | `claude-opus-5` | `spawn-agents` / `ccx-run` の既定モデル |
| `MAX_PARALLEL` | `3` | 並行数の上限 |
| `AGENT_TIMEOUT` | `3600` | 1エージェントの上限秒数。`0` で無制限 |
| `WORKTREES_BASE` | `~/worktrees` | worktree の置き場 |
| `CLAUDE_HARNESS_DIR` | `~/.claude-harness` | ログ・状態の置き場 |
| `NTFY_TOPIC` | （未設定） | 設定したときだけ [ntfy](https://ntfy.sh) に通知する |
| `NTFY_SERVER` | `https://ntfy.sh` | セルフホストするとき |
| `SLACK_WEBHOOK_URL` | （未設定） | 設定したときだけ Slack に通知する |
| `HARNESS_NOTIFY_ON_STOP` | `0` | `1` にするとセッション終了ごとにも通知する |
| `HARNESS_REVIEW_MODEL` | （実装と同じ） | 自動レビューに使うモデル |

## 通知

### 何を鳴らすか

**人が動く必要があるときだけ**鳴らします。以前はセッションが終わるたびに投げていて、
累計900件を超えたあたりで誰も見なくなりました。量が多い通知は無いのと同じです。

| 鳴らす | 鳴らさない |
|---|---|
| 詰まっている PR がある（CI失敗・コンフリクト） | 通常のセッション終了 |
| 自動レビューの指摘で PR を止めた（止めた回に1度だけ。PR の URL つき） | |
| エージェントがタイムアウトした | 成功した実行 |
| 3回連続失敗でジョブが停止した | レビュー待ちのスキップ |
| バッテリー・ネット・gh認証で中断した | |

セッション終了ごとの通知が欲しければ `HARNESS_NOTIFY_ON_STOP=1`。

### GitHub に印を残す

`review-pending` はレビューが終わるまでの一時的な印です。残りの2つはどちらも「人が要る」印ですが、誰が外すかが違います。

| ラベル | 意味 | 外すのは |
|---|---|---|
| `review-pending` | 自動レビュー中 | harness（レビューが終われば自動で外れる） |
| `needs-attention` | 機械が進めない（CI失敗・コンフリクト） | harness（直れば自動で外れる） |
| `review-findings` | 自動レビューが指摘を出した | **人間**（読んで納得したら） |
| `needs-device-check` | 実機での動作確認待ち (Draft のまま) | **人間**（実機で確かめたら） |

`needs-attention` が付くと理由（落ちたチェック名やコンフリクト）が PR にコメントされます。
ラベルは通知であると同時に「もう知らせた」という記録でもあります。nightly は1日9回走るので、
これが無いと同じ PR にコメントが積み上がります。

閉じた PR に残った `needs-attention` は実行時に掃除します。詰まりが直ると auto-merge が
そのままマージしてしまい、open PR を見て回る解除処理が走らないためです。
`is:open label:needs-attention` が信用できる状態を保ちます。

### ntfy を使う

アカウント不要です。推測されにくいトピック名を決めて、両方のマシンに置きます。

```bash
# 推測されにくい名前を作る
echo "harness-$(openssl rand -hex 6)"

# ~/.claude-harness/env.sh に書く (launchd はログインシェルの環境を継承しない)
cat >> ~/.claude-harness/env.sh << 'EOF'
export NTFY_TOPIC="harness-xxxxxxxxxxxx"
EOF
```

iOS / Android アプリか [ntfy.sh/&lt;topic&gt;](https://ntfy.sh) でそのトピックを購読します。
iOS アプリを入れておけば Apple Watch にも届きます。

> 無料版はトピック名を知っている人なら誰でも投稿できます。名前は推測されにくいものにし、
> 秘密は本文に載せないでください。

手で試すとき:

```bash
NTFY_TOPIC=... lib/notify.sh -t "テスト" -p high "本文"
```

## ディレクトリ構成

```
claude-dev-harness/          # このリポジトリ = 唯一の正
  bin/                       # CLI 本体（/usr/local/bin から symlink）
  lib/common.sh              # 共通ユーティリティ（bash 3.2 互換）
  lib/hook-input.sh          # フックの stdin JSON を読む
  hooks/                     # Claude Code の hooks
  skills/                    # ~/.claude/skills へ配置されるスキル
  nightly/                   # 常時稼働マシン用のオーケストレーター
  templates/auto-merge.yml   # 対象リポジトリに置く auto-merge ワークフロー
  launchd/                   # plist テンプレートと登録スクリプト
  web/index.html             # ダッシュボード
  tests/run-tests.sh         # 依存なしの自己テスト
  setup.sh

~/.claude-harness/           # 実行時の状態（git 管理外）
  logs/                      # issue-*.log, ccx/, sessions.log, auto-commit.log
  dashboard/                 # web/ から配られる静的ファイル
  nightly/config.sh          # nightly の設定 (マシンごとに違うので git 管理外)
  env.sh                     # NTFY_TOPIC や Slack Webhook (任意)
  safety-allow.txt           # 任意
  safety-block.txt           # 任意

~/worktrees/                 # $WORKTREES_BASE
  <repo>-issue-<N>/
  <repo>-ccx-<N>-<timestamp>/
```

## 開発

```bash
tests/run-tests.sh                    # 全部
tests/run-tests.sh safety-guard       # 名前で絞る
shellcheck -x -S warning setup.sh lib/*.sh hooks/*.sh bin/*.sh tests/*.sh
```

CI は ubuntu（shellcheck + テスト + `setup.sh --dry-run`）と
macOS（`/bin/bash` = 3.2 でテスト）の2本です。

## トラブルシュート

| 症状 | 原因 | 対処 |
|---|---|---|
| `model not found` / 404 | `CLAUDE_MODEL` が古い | `~/.zshrc` のブロックを `setup.sh` で更新。現行は `claude-opus-5` |
| `claude native binary not installed` | Rosetta 下の x64 Node | arm64 のシェルから入り直す。`/usr/local/bin/zsh` が x64 だと踏む |
| 1件処理したら残りが打ち切られる | bash 3.2 + `set -u` の空配列展開 | 本ハーネスは配列を避けているので発生しません。旧版から移行してください |
| `-j` を付けると CPU を焼く | bash 3.2 に `wait -n` が無く、`\|\| true` で握り潰すとビジーループになる | 同上。`harness_throttle` はポーリング + `sleep` |
| 自動マージが効かない | `gh pr merge --auto` は保護ブランチ設定が要る | `--merge` は失敗時に即マージへフォールバックします。それも不可なら `--admin` |
| 全 Issue がスキップされる | `gh pr list --search "linked:issue-N"` は番号を付けると全文検索に落ち、無関係な PR まで拾う | 判定はブランチ名 `agent/issue-N-` の前方一致で行う。`tests/run-tests.sh open-pr` |
| nightly の集計が常に 0 | ログの日本語文言を grep していた | `HARNESS_EVENT:` マーカーを数える |
| Issue がいつまでも着手されない | CI が落ちた PR が open のまま残り、スキップ判定に引っかかっている | サマリーの「詰まり(要対応)」を見る。PR を直すか閉じる |
| safety-guard が何も止めない | 環境変数からコマンドを読もうとしている旧版 | `setup.sh` で hooks を入れ直す。`tests/run-tests.sh safety-guard` で確認 |
| Slack 通知が来ない | `SLACK_WEBHOOK_URL` がプレースホルダのまま | 未設定なら送信自体をスキップします。実 URL を入れてください |

## ライセンス

MIT


### このレビューゲート修正の反映範囲

リポジトリの PR をマージしただけでは、Mac mini の既存チェックアウトや、
各利用先にコピー済みの `.github/workflows/auto-merge.yml` は更新されません。
Mac mini の harness を更新し、利用先のワークフローに `templates/auto-merge.yml` の変更を反映してください。
新しい harness の Draft 作成は古いワークフローでも GitHub 自体がマージを拒否しますが、
ワークフローも更新すると Draft の状態では予約操作自体をスキップします。
