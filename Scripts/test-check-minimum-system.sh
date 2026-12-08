#!/bin/zsh
# Scripts/check-minimum-system.sh 的回归测试：用 clang 编出最小的通用二进制，拼成假的 App 包，
# 正常的包要通过，各种损坏或不合格的包都要返回非零。
set -euo pipefail

repo_root=${0:A:h:h}
check=$repo_root/Scripts/check-minimum-system.sh
work=$(mktemp -d "${TMPDIR:-/tmp}/wdrop-check-minimum.XXXXXX")
trap 'rm -rf "$work"' EXIT
failures=0

print 'int main(void) { return 0; }' > "$work/main.c"
print 'int sparkle(void) { return 0; }' > "$work/lib.c"
build() {  # <输出> <最低系统> [clang 额外参数…]
    local output=$1 version=$2
    shift 2
    xcrun clang -arch arm64 -arch x86_64 -mmacosx-version-min="$version" "$@" -o "$output"
}
build "$work/main-14" 14.0 "$work/main.c"
build "$work/main-15" 15.0 "$work/main.c"
build "$work/lib-11" 11.0 -dynamiclib "$work/lib.c"
build "$work/lib-15" 15.0 -dynamiclib "$work/lib.c"

# make_app <名字>：和发布包结构相同的最小 App
make_app() {
    local app=$work/$1.app
    mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks/Sparkle.framework/Versions/B"
    cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>wdrop</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
</dict>
</plist>
PLIST
    cp "$work/main-14" "$app/Contents/MacOS/wdrop"
    cp "$work/main-14" "$app/Contents/MacOS/wdrop-mcp"
    cp "$work/lib-11" "$app/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
    print -r -- "$app"
}

# expect <pass|fail> <说明> <App> [架构…]
expect() {
    local wanted=$1 label=$2 app=$3
    shift 3
    local result=pass
    zsh "$check" "$app" "$@" > "$work/out.log" 2>&1 || result=fail
    if [[ $result == $wanted ]]; then
        local reason=""
        [[ $result == fail ]] && reason="（$(grep -m1 '^✗' "$work/out.log")）"
        print "✓ ${label}：${result}${reason}"
    else
        print "✗ ${label}：期望 ${wanted}，实际 $result"
        sed 's/^/    /' "$work/out.log"
        failures=$((failures + 1))
    fi
}

good=$(make_app good)
expect pass "正常的通用包" "$good"
expect pass "正常的通用包，要求两种架构" "$good" arm64 x86_64

text_helper=$(make_app text-helper)
print "not a binary" > "$text_helper/Contents/MacOS/wdrop-mcp"
chmod +x "$text_helper/Contents/MacOS/wdrop-mcp"
expect fail "wdrop-mcp 是文本文件（CI 的调用方式）" "$text_helper"
expect fail "wdrop-mcp 是文本文件，要求两种架构" "$text_helper" arm64 x86_64

missing_helper=$(make_app missing-helper)
rm "$missing_helper/Contents/MacOS/wdrop-mcp"
expect fail "缺少 wdrop-mcp" "$missing_helper"

thin_main=$(make_app thin-main)
lipo -thin arm64 "$work/main-14" -output "$thin_main/Contents/MacOS/wdrop"
expect pass "主程序只有 arm64，不要求架构" "$thin_main"
expect fail "主程序只有 arm64，要求两种架构" "$thin_main" arm64 x86_64

thin_framework=$(make_app thin-framework)
lipo -thin arm64 "$work/lib-11" -output "$thin_framework/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
expect pass "Sparkle 只有 arm64，不要求架构" "$thin_framework"
expect fail "Sparkle 只有 arm64，要求两种架构" "$thin_framework" arm64 x86_64

new_main=$(make_app new-main)
cp "$work/main-15" "$new_main/Contents/MacOS/wdrop"
expect fail "主程序最低系统是 15.0" "$new_main"

new_framework=$(make_app new-framework)
cp "$work/lib-15" "$new_framework/Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle"
expect fail "Sparkle 最低系统是 15.0" "$new_framework"

wrong_plist=$(make_app wrong-plist)
/usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion 26.0" "$wrong_plist/Contents/Info.plist"
expect fail "LSMinimumSystemVersion 是 26.0" "$wrong_plist"

if (( failures )); then
    print "FAIL: $failures 项"
    exit 1
fi
print "PASS: check-minimum-system.sh 的全部用例"
