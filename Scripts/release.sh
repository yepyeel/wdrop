#!/bin/zsh
# 构建一个发行版本：归档、Developer ID 签名、公证、制作 DMG。
# 用法：APPLE_TEAM_ID=<TeamID> Scripts/release.sh <版本号> <内部构建号> [同版本次数]
#
# 公证方式（三选一）：
#   1. App Store Connect API Key（推荐用于 CI）：设置 ASC_KEY_PATH、ASC_KEY_ID、ASC_ISSUER_ID
#   2. 本机钥匙串配置：设置 NOTARY_PROFILE（通过 xcrun notarytool store-credentials 创建）
#   3. Apple ID + 专用密码：设置 NOTARY_APPLE_ID、NOTARY_APP_PASSWORD
#   或设置 SKIP_NOTARIZATION=1 跳过公证，仅签名并打包 DMG。
#
# 可选 Sparkle 更新源（不设置则留空）：UPDATE_FEED_URL、UPDATE_PUBLIC_KEY
# 输出 DMG 留在 .build/release/<版本号>/。

set -euo pipefail

version=${1:?用法：APPLE_TEAM_ID=<TeamID> Scripts/release.sh <版本号> <内部构建号> [同版本次数]}
build=${2:?用法：APPLE_TEAM_ID=<TeamID> Scripts/release.sh <版本号> <内部构建号> [同版本次数]}
revision=${3:-0}
cd "${0:A:h:h}"

team=${APPLE_TEAM_ID:?请设置环境变量 APPLE_TEAM_ID（10 位 Apple Developer Team ID）}
notary_profile=${NOTARY_PROFILE:-}
notary_apple_id=${NOTARY_APPLE_ID:-}
notary_app_password=${NOTARY_APP_PASSWORD:-}
asc_key_path=${ASC_KEY_PATH:-}
asc_key_id=${ASC_KEY_ID:-}
asc_issuer_id=${ASC_ISSUER_ID:-}
skip_notarization=${SKIP_NOTARIZATION:-0}
update_feed_url=${UPDATE_FEED_URL:-}
update_public_key=${UPDATE_PUBLIC_KEY:-}
out=.build/release/$version
dmg=$out/wdrop-$version.dmg

identity=$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/{print $2; exit}')
if [[ -z $identity ]]; then
    print -u2 "找不到 Developer ID Application 证书，请先在钥匙串中安装对应证书"
    exit 1
fi
if [[ $skip_notarization != 1 ]]; then
    if [[ -z $asc_key_path && -z $notary_profile && -z $notary_apple_id ]]; then
        print -u2 "请提供公证凭据（ASC_KEY_PATH + ASC_KEY_ID + ASC_ISSUER_ID，或 NOTARY_PROFILE，或 NOTARY_APPLE_ID + NOTARY_APP_PASSWORD），或设置 SKIP_NOTARIZATION=1"
        exit 1
    fi
fi

rm -rf "$out"
mkdir -p "$out"

display_version=$version
if (( revision > 0 )); then
    display_version="$version ($revision)"
fi
print "归档 $display_version…"
typeset -a archive_settings=(
    DEVELOPMENT_TEAM="$team"
    CODE_SIGN_STYLE=Manual
    CODE_SIGN_IDENTITY="$identity"
    OTHER_CODE_SIGN_FLAGS="--timestamp"
    MARKETING_VERSION="$version"
    CURRENT_PROJECT_VERSION="$build"
    WDROP_BUILD_REVISION="$revision"
)
if [[ -n $update_feed_url ]]; then
    archive_settings+=(UPDATE_FEED_URL="$update_feed_url")
fi
if [[ -n $update_public_key ]]; then
    archive_settings+=(UPDATE_PUBLIC_KEY="$update_public_key")
fi

xcodebuild archive -quiet -project wdrop.xcodeproj -scheme wdrop -configuration Release \
    -destination 'generic/platform=macOS' ONLY_ACTIVE_ARCH=NO \
    -derivedDataPath .build/xcode -archivePath "$out/wdrop.xcarchive" \
    "${archive_settings[@]}"

print "导出 Developer ID 签名包…"
cat >"$out/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
    <key>signingStyle</key>
    <string>manual</string>
    <key>signingCertificate</key>
    <string>Developer ID Application</string>
    <key>teamID</key>
    <string>$team</string>
</dict>
</plist>
PLIST
xcodebuild -exportArchive -quiet -archivePath "$out/wdrop.xcarchive" -exportPath "$out/export" \
    -exportOptionsPlist "$out/ExportOptions.plist"

app=$out/export/wdrop.app
helper=$app/Contents/MacOS/wdrop-mcp
codesign --verify --deep --strict "$app"
codesign --verify --strict --test-requirement "=identifier \"wdrop-mcp\" and anchor apple generic and certificate leaf[subject.OU] = \"$team\"" "$helper"
helper_signature=$(codesign -d --verbose=2 "$helper" 2>&1)
if ! grep -q '^CodeDirectory .*flags=.*runtime' <<< "$helper_signature"; then
    print -u2 "wdrop-mcp 缺少 Hardened Runtime 签名"
    exit 1
fi
# 通用版：App 和 wdrop-mcp 都要含两种架构，最低系统都是 macOS 14
Scripts/check-minimum-system.sh "$app" arm64 x86_64

print "制作 DMG…"
Scripts/make-dmg.sh "$app" "$dmg"
codesign --sign "$identity" --timestamp "$dmg"

if [[ $skip_notarization != 1 ]]; then
    print "公证（通常要几分钟）…"
    if [[ -n $asc_key_path ]]; then
        xcrun notarytool submit "$dmg" --key "$asc_key_path" --key-id "$asc_key_id" --issuer "$asc_issuer_id" --wait
    elif [[ -n $notary_profile ]]; then
        xcrun notarytool submit "$dmg" --keychain-profile "$notary_profile" --wait
    else
        xcrun notarytool submit "$dmg" --apple-id "$notary_apple_id" --password "$notary_app_password" --team-id "$team" --wait
    fi
    xcrun stapler staple "$dmg"
fi

print "完成：$dmg"
