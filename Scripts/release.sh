#!/bin/zsh
# 构建一个发行版本：归档、Developer ID 签名、公证、制作 DMG。
# 用法：APPLE_TEAM_ID=<TeamID> [NOTARY_PROFILE=<Profile>] Scripts/release.sh <版本号> <内部构建号> [同版本次数]
# 例如：APPLE_TEAM_ID=XXXXXXXXXX NOTARY_PROFILE=wdrop-notary Scripts/release.sh 1.3.11 24
# 设置 SKIP_NOTARIZATION=1 可跳过公证，仅完成签名与 DMG 打包。
# 输出 DMG 留在 .build/release/<版本号>/。

set -euo pipefail

version=${1:?用法：APPLE_TEAM_ID=<TeamID> Scripts/release.sh <版本号> <内部构建号> [同版本次数]}
build=${2:?用法：APPLE_TEAM_ID=<TeamID> Scripts/release.sh <版本号> <内部构建号> [同版本次数]}
revision=${3:-0}
cd "${0:A:h:h}"

team=${APPLE_TEAM_ID:?请设置环境变量 APPLE_TEAM_ID（10 位 Apple Developer Team ID）}
notary_profile=${NOTARY_PROFILE:-}
skip_notarization=${SKIP_NOTARIZATION:-0}
out=.build/release/$version
dmg=$out/wdrop-$version.dmg

identity=$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/{print $2; exit}')
if [[ -z $identity ]]; then
    print -u2 "找不到 Developer ID Application 证书，请先在钥匙串中安装对应证书"
    exit 1
fi
if [[ $skip_notarization != 1 && -z $notary_profile ]]; then
    print -u2 "请设置 NOTARY_PROFILE（通过 xcrun notarytool store-credentials 创建），或设置 SKIP_NOTARIZATION=1 跳过公证"
    exit 1
fi

rm -rf "$out"
mkdir -p "$out"

display_version=$version
if (( revision > 0 )); then
    display_version="$version ($revision)"
fi
print "归档 $display_version…"
xcodebuild archive -quiet -project wdrop.xcodeproj -scheme wdrop -configuration Release \
    -destination 'generic/platform=macOS' ONLY_ACTIVE_ARCH=NO \
    -derivedDataPath .build/xcode -archivePath "$out/wdrop.xcarchive" \
    DEVELOPMENT_TEAM="$team" CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" \
    MARKETING_VERSION="$version" CURRENT_PROJECT_VERSION="$build" WDROP_BUILD_REVISION="$revision"

print "用 Developer ID 签名…"
cat >"$out/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key>
    <string>developer-id</string>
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

print "制作 DMG…"
Scripts/make-dmg.sh "$app" "$dmg"
codesign --sign "$identity" --timestamp "$dmg"

if [[ $skip_notarization != 1 ]]; then
    print "公证（通常要几分钟）…"
    xcrun notarytool submit "$dmg" --keychain-profile "$notary_profile" --wait
    xcrun stapler staple "$dmg"
fi

print "完成：$dmg"
