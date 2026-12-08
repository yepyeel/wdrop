#!/bin/zsh
# 检查 App 包的最低系统版本：Info.plist 的 LSMinimumSystemVersion，以及 App 和 wdrop-mcp 每种架构的 minos
# 都是 $expected；包里其他可执行文件和动态库（Sparkle 等）的 minos 不能高于它。
# 传了架构时，App、wdrop-mcp 和包里其他可执行文件、动态库都必须包含这些架构。
# 读不出架构（文件缺失、不是 Mach-O）一律算失败。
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
if [[ ! -f $plist ]]; then
    print -u2 "✗ 找不到 $plist"
    exit 1
fi
minimum=$(/usr/libexec/PlistBuddy -c "Print :LSMinimumSystemVersion" "$plist" 2>/dev/null || true)
if [[ $minimum == $expected ]]; then
    print "✓ LSMinimumSystemVersion $minimum"
else
    fail "LSMinimumSystemVersion 是 ${minimum:-（未设置）}，应为 $expected"
fi

executable=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$plist" 2>/dev/null || true)
if [[ -z $executable ]]; then
    print -u2 "✗ Info.plist 没有 CFBundleExecutable"
    exit 1
fi
typeset -a own_binaries=("$app/Contents/MacOS/$executable" "$app/Contents/MacOS/wdrop-mcp")

# 某个文件的架构列表；不是 Mach-O 或读取失败时为空
archs_of() {
    lipo -archs "$1" 2>/dev/null || true
}

# 某个文件某种架构的 minos；读不到时为空
minos() {
    vtool -arch "$2" -show-build "$1" 2>/dev/null | awk '$1 == "minos" { print $2; exit }'
}

# 传了架构时，检查文件包含全部必需的架构
check_required_archs() {
    local name=$1
    shift
    local -a archs=("$@")
    local arch
    for arch in "${required_archs[@]}"; do
        (( ${archs[(Ie)$arch]} )) || fail "$name 缺少 ${arch}（只有 ${archs[*]}）"
    done
}

for binary in "${own_binaries[@]}"; do
    name=${binary:t}
    if [[ ! -f $binary ]]; then
        fail "找不到 $name"
        continue
    fi
    typeset -a archs=(${=$(archs_of "$binary")})
    if (( ${#archs} == 0 )); then
        fail "$name 不是可读取的 Mach-O 文件"
        continue
    fi
    check_required_archs "$name" "${archs[@]}"
    for arch in "${archs[@]}"; do
        version=$(minos "$binary" "$arch")
        if [[ $version == $expected ]]; then
            print "✓ $name $arch minos $version"
        else
            fail "$name $arch 的 minos 是 ${version:-（读不到）}，应为 $expected"
        fi
    done
done

# 包里其他的 Mach-O（框架、XPC、辅助程序）：不高于最低系统；传了架构时也要包含这些架构
others=0
while IFS= read -r -d '' file; do
    (( ${own_binaries[(Ie)$file]} )) && continue
    typeset -a archs=(${=$(archs_of "$file")})
    (( ${#archs} == 0 )) && continue  # 脚本、资源等不是 Mach-O 的可执行文件
    others=$((others + 1))
    check_required_archs "${file#$app/}" "${archs[@]}"
    for arch in "${archs[@]}"; do
        version=$(minos "$file" "$arch")
        [[ -z $version ]] && continue
        is-at-least "$version" "$expected" || fail "${file#$app/} $arch 的 minos 是 ${version}，高于 $expected"
    done
done < <(find "$app/Contents" -type f \( -perm -u+x -o -name '*.dylib' \) -print0)
print "✓ 检查了包里其他 $others 个 Mach-O 文件"

if (( failed )); then
    exit 1
fi
print "最低系统版本检查通过：$expected${required_archs:+（架构：${required_archs[*]}）}"
