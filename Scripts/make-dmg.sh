#!/bin/zsh
# 把 App 做成带安装背景的 DMG，布局见 Design/DMG/README.md（D-64）。
# 用法：Scripts/make-dmg.sh <wdrop.app> <输出.dmg>
# 直接写入 Finder 布局，不需要控制 Finder 或等待窗口设置异步保存。

set -euo pipefail

app=${1:?用法：Scripts/make-dmg.sh <wdrop.app> <输出.dmg>}
output=${2:?用法：Scripts/make-dmg.sh <wdrop.app> <输出.dmg>}
app=${app:A}
output=${output:A}
volume=wdrop
root=${0:A:h:h}

[[ -f "$app/Contents/Info.plist" ]] || { print -u2 "App 不完整：$app"; exit 1; }
mkdir -p "${output:h}"

work=$(mktemp -d)
mount_point=""
cleanup() {
    [[ -n $mount_point ]] && hdiutil detach "$mount_point" -quiet -force 2>/dev/null
    rm -rf "$work"
}
trap cleanup EXIT

mkdir -p "$work/staging/.background"
ditto "$app" "$work/staging/wdrop.app"
ln -s /Applications "$work/staging/Applications"
cp "$root/Design/DMG/background.tiff" "$work/staging/.background/background.tiff"

# 先做可写的映像，留出 .DS_Store 的空间
size_mb=$(( $(du -sm "$work/staging" | cut -f1) + 20 ))
hdiutil create -quiet -srcfolder "$work/staging" -volname "$volume" -fs HFS+ -format UDRW -size "${size_mb}m" \
    "$work/rw.dmg"
# D-64：独立挂载且不让 Finder 浏览，避免同名映像和 Finder 缓存覆盖安装配置。
mount_point="$work/mount"
mkdir -p "$mount_point"
hdiutil attach -quiet -readwrite -noverify -noautoopen -nobrowse -mountpoint "$mount_point" "$work/rw.dmg"
python3 "$root/Scripts/dmg-layout.py" write "$mount_point"
cp "$mount_point/.DS_Store" "$work/expected.DS_Store"
sync
hdiutil detach "$mount_point" -quiet
mount_point=""
hdiutil convert -quiet "$work/rw.dmg" -format UDZO -o "$work/final.dmg"

# 再检查压缩后的只读成品，避免把缺背景的映像当成打包成功。
mount_point="$work/verify"
mkdir -p "$mount_point"
hdiutil attach -quiet -readonly -noverify -noautoopen -nobrowse -mountpoint "$mount_point" "$work/final.dmg"
python3 "$root/Scripts/dmg-layout.py" check "$mount_point"
cmp "$work/expected.DS_Store" "$mount_point/.DS_Store"
cmp "$root/Design/DMG/background.tiff" "$mount_point/.background/background.tiff"
hdiutil detach "$mount_point" -quiet
mount_point=""
mv -f "$work/final.dmg" "$output"
print "DMG 已生成并通过布局检查：$output"
