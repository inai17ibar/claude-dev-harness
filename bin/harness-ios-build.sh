#!/bin/bash
# harness-ios-build.sh — iOS アプリを署名付きでビルドし、iPhone に入れられる .ipa を作る。
# プレビューのレシピ (.harness/preview.json の build) から呼ぶ。
#
# 使い方:
#   harness-ios-build (--project X.xcodeproj | --workspace X.xcworkspace) --scheme S
#                     [--configuration Debug] [--method debugging] [--out build/harness]
#
# 署名は Xcode の自動署名に任せ、App Store Connect の API キーで証明書と
# プロビジョニングプロファイルを取ってくる (-allowProvisioningUpdates)。
# Mac mini で Xcode にログインしていなくても、SSH や launchd から動く。
# 必要なもの (~/.claude-harness/env.sh に書く):
#   HARNESS_APPLE_TEAM_ID      Team ID (10 文字)
#   HARNESS_ASC_KEY_PATH       API キー (.p8) のパス。chmod 600 で置く
#   HARNESS_ASC_KEY_ID         キー ID
#   HARNESS_ASC_ISSUER_ID      Issuer ID
#   HARNESS_KEYCHAIN           (任意) 署名に使うキーチェーン。ログインしていないときに
#   HARNESS_KEYCHAIN_PASSWORD  (任意) 開けるよう、専用のものを作って置く
#
# --method は exportArchive の method。debugging (開発用。登録済みの端末に入る) が既定。
# release-testing (Ad Hoc) にすると、配布用の証明書とプロファイルを使う。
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
if [ -f "$HARNESS_DIR/env.sh" ]; then
  # shellcheck source=/dev/null
  . "$HARNESS_DIR/env.sh"
fi

usage() { sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

container="" scheme="" configuration="Debug" method="debugging" out="build/harness"
while [ $# -gt 0 ]; do
  case "$1" in
    --project) container="-project"; path="${2:-}"; shift ;;
    --workspace) container="-workspace"; path="${2:-}"; shift ;;
    --scheme) scheme="${2:-}"; shift ;;
    --configuration) configuration="${2:-}"; shift ;;
    --method) method="${2:-}"; shift ;;
    --out) out="${2:-}"; shift ;;
    -h|--help) usage ;;
    *) harness_die "知らない引数: $1" ;;
  esac
  shift
done
[ -n "$container" ] && [ -n "${path:-}" ] && [ -n "$scheme" ] || usage
case "$method" in
  debugging|release-testing|development|ad-hoc) ;;
  *) harness_die "--method は debugging か release-testing です" ;;
esac

harness_require xcodebuild
missing=""
for v in HARNESS_APPLE_TEAM_ID HARNESS_ASC_KEY_PATH HARNESS_ASC_KEY_ID HARNESS_ASC_ISSUER_ID; do
  [ -n "${!v:-}" ] || missing="$missing $v"
done
[ -z "$missing" ] || harness_die "署名の設定がありません:$missing (~/.claude-harness/env.sh に書く。README の「iOS のプレビュー」)"
[ -f "$HARNESS_ASC_KEY_PATH" ] || harness_die "API キーがありません: $HARNESS_ASC_KEY_PATH"

# ログインしていなくても署名できるよう、専用のキーチェーンを開いて検索対象に入れる
keychain_in_search_list() {
  local current
  current=$(security list-keychains -d user | tr -d '"' | xargs)
  case " $current " in
    *" $HARNESS_KEYCHAIN "*) ;;
    *)
      # shellcheck disable=SC2086  # キーチェーンのパスは空白を含まない前提で並べ直す
      security list-keychains -d user -s "$HARNESS_KEYCHAIN" $current ;;
  esac
}

orig_default=""
restore_default_keychain() {
  [ -n "$orig_default" ] || return 0
  security default-keychain -d user -s "$orig_default"
  orig_default=""
  # 既定を戻すと検索対象から外れることがあるので、入れ直す
  keychain_in_search_list
}

if [ -n "${HARNESS_KEYCHAIN:-}" ]; then
  [ -f "$HARNESS_KEYCHAIN" ] || harness_die "キーチェーンがありません: $HARNESS_KEYCHAIN"
  security unlock-keychain -p "${HARNESS_KEYCHAIN_PASSWORD:-}" "$HARNESS_KEYCHAIN" \
    || harness_die "キーチェーンを開けません: $HARNESS_KEYCHAIN"
  security set-keychain-settings -lut 7200 "$HARNESS_KEYCHAIN"
  keychain_in_search_list
  # 開発用の証明書がまだ無いと、Xcode が新しく作って秘密鍵を「既定の」キーチェーンに
  # 保存しようとする。SSH からはログインキーチェーンが開いていないので失敗し、
  # 鍵の無い証明書だけが Apple 側に残ってしまう。初回だけ既定をこちらに切り替える
  if ! security find-identity -v -p codesigning "$HARNESS_KEYCHAIN" | grep -q 'Apple Development'; then
    orig_default=$(security default-keychain -d user | tr -d ' "')
    harness_log "🔑 開発用の証明書を $HARNESS_KEYCHAIN に作ります (既定のキーチェーンを一時的に切り替え)"
    security default-keychain -d user -s "$HARNESS_KEYCHAIN"
    trap restore_default_keychain EXIT
  fi
fi

auth=(-allowProvisioningUpdates
      -authenticationKeyPath "$HARNESS_ASC_KEY_PATH"
      -authenticationKeyID "$HARNESS_ASC_KEY_ID"
      -authenticationKeyIssuerID "$HARNESS_ASC_ISSUER_ID")

mkdir -p "$out"
archive="$out/$scheme.xcarchive"
rm -rf "${archive:?}" "${out:?}/export"

harness_log "📦 $scheme を archive します ($configuration)"
xcodebuild "$container" "$path" -scheme "$scheme" -configuration "$configuration" \
  -destination "generic/platform=iOS" -archivePath "$archive" \
  DEVELOPMENT_TEAM="$HARNESS_APPLE_TEAM_ID" CODE_SIGN_STYLE=Automatic \
  "${auth[@]}" archive || harness_die "archive に失敗しました"
# 証明書は archive の時点でできているので、既定のキーチェーンはすぐ戻す
restore_default_keychain

cat > "$out/ExportOptions.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>$method</string>
  <key>teamID</key><string>$HARNESS_APPLE_TEAM_ID</string>
  <key>signingStyle</key><string>automatic</string>
  <key>thinning</key><string>&lt;none&gt;</string>
</dict>
</plist>
EOF

harness_log "📤 .ipa に書き出します ($method)"
xcodebuild -exportArchive -archivePath "$archive" -exportPath "$out/export" \
  -exportOptionsPlist "$out/ExportOptions.plist" "${auth[@]}" || harness_die "書き出しに失敗しました"

ipa=$(find "$out/export" -maxdepth 1 -name '*.ipa' | head -1)
[ -n "$ipa" ] || harness_die ".ipa ができませんでした"
harness_log "✅ $ipa"
printf '%s\n' "$ipa"
