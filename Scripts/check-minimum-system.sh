#!/bin/zsh
# 检查 App 包的最低系统版本：Info.plist 的 LSMinimumSystemVersion，以及 App 和 wdrop-mcp 每种架构的 minos
# 都是 $expected；包里其他可执行文件和动态库（Sparkle 等）的 minos 不能高于它。
# 用法：Scripts/check-minimum-system.sh <App 路径> [必须包含的架构…]
# 例如：Scripts/check-minimum-system.sh .build/release/1.4.0/export/wdrop.app arm64 x86_64

set -euo pipefail
autoload -Uz is-at-least

expected=14.0
app=${1:?用法：Scripts/check-minimum-system.sh <App 路径> [必须包含的架构…]}
shift
typeset -a required_archs=("$@")
failed=0

fail() {
    print -u2 "✗ $1"
    failed=1
}

plist=$app/Contents/Info.plist
minimum=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$plist" 2>/dev/null || true)
if [[ $minimum == $expected ]]; then
    print "✓ LSMinimumSystemVersion $minimum"
else
    fail "LSMinimumSystemVersion 是 ${minimum:-（未设置）}，应为 $expected"
fi

executable=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$plist")
typeset -a own_binaries=("$app/Contents/MacOS/$executable" "$app/Contents/MacOS/wdrop-mcp")

# 返回某个文件某种架构的 minos；不是 Mach-O 时为空
minos() {
    vtool -arch "$2" -show-build "$1" 2>/dev/null | awk '$1 == "minos" { print $2; exit }'
}

for binary in "${own_binaries[@]}"; do
    name=${binary:t}
    if [[ ! -f $binary ]]; then
        fail "找不到 $name"
        continue
    fi
    typeset -a archs=($(lipo -archs "$binary"))
    for arch in "${required_archs[@]}"; do
        (( ${archs[(Ie)$arch]} )) || fail "$name 缺少 $arch"
    done
    for arch in "${archs[@]}"; do
        version=$(minos "$binary" "$arch")
        if [[ $version == $expected ]]; then
            print "✓ $name $arch minos $version"
        else
            fail "$name $arch 的 minos 是 ${version:-（读不到）}，应为 $expected"
        fi
    done
done

# 包里其他的 Mach-O（框架、XPC、辅助程序）只要求不高于最低系统
while IFS= read -r -d '' file; do
    (( ${own_binaries[(Ie)$file]} )) && continue
    archs_line=$(lipo -archs "$file" 2>/dev/null) || continue
    for arch in ${=archs_line}; do
        version=$(minos "$file" "$arch")
        [[ -z $version ]] && continue
        is-at-least "$version" "$expected" || fail "${file#$app/} $arch 的 minos 是 $version，高于 $expected"
    done
done < <(find "$app/Contents" -type f \( -perm -u+x -o -name '*.dylib' \) -print0)

if (( failed )); then
    exit 1
fi
print "最低系统版本检查通过：$expected"
