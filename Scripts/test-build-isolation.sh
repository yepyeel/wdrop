#!/bin/bash
# D-69：开发版、测试版和正式版的身份互不相同，正式版的身份不变。只读工程设置，不构建、不运行 App。
set -euo pipefail
cd "$(dirname "$0")/.."

failures=0

expect() { # 配置 设置名 期望值 实际值
    if [[ "$4" == "$3" ]]; then
        echo "  ✓ $1 $2 = $4"
    else
        echo "  ✗ $1 $2 应该是 $3，实际是 $4"
        failures=$((failures + 1))
    fi
}

check() { # 配置 Bundle ID 产品名
    local settings
    settings=$(xcodebuild -project wdrop.xcodeproj -target wdrop -configuration "$1" -showBuildSettings 2>/dev/null)
    value() { awk -v key="$1" '$1 == key && $2 == "=" { print $3; exit }' <<<"$settings"; }
    expect "$1" PRODUCT_BUNDLE_IDENTIFIER "$2" "$(value PRODUCT_BUNDLE_IDENTIFIER)"
    expect "$1" PRODUCT_NAME "$3" "$(value PRODUCT_NAME)"
    expect "$1" INFOPLIST_KEY_CFBundleDisplayName "$3" "$(value INFOPLIST_KEY_CFBundleDisplayName)"
    expect "$1" PRODUCT_MODULE_NAME wdrop "$(value PRODUCT_MODULE_NAME)"
}

check Debug com.yepyeel.wdrop.dev wdrop-dev
check Beta com.yepyeel.wdrop.beta wdrop-beta
check Release com.yepyeel.wdrop wdrop

# 数据目录、Finder 服务的端口和菜单名都跟着产品名走，写死后不同构建会用同一份
plist=wdrop/Info.plist
expect Info.plist WdropDataDirectory '$(PRODUCT_NAME)' "$(/usr/libexec/PlistBuddy -c 'Print :WdropDataDirectory' "$plist")"
for index in 0 1; do
    expect Info.plist "NSServices[$index].NSPortName" '$(PRODUCT_NAME)' \
        "$(/usr/libexec/PlistBuddy -c "Print :NSServices:$index:NSPortName" "$plist")"
    title=$(/usr/libexec/PlistBuddy -c "Print :NSServices:$index:NSMenuItem:default" "$plist")
    expect Info.plist "NSServices[$index] 的菜单名含产品名" yes "$([[ "$title" == *'$(PRODUCT_NAME)'* ]] && echo yes || echo no)"
done

if ((failures > 0)); then
    echo "$failures 项不符合"
    exit 1
fi
echo "全部通过"
