#!/bin/bash
# Issue #3：构建兼容性冒烟测试要用的东西，放进 <输出目录>，由 Scripts/run-compat-smoke.sh 在目标系统上运行。
# 构建需要 Xcode 26 及以上（Swift 6.2），产物以 macOS 14 为目标、包含 arm64 和 x86_64，
# 可以拷到 macOS 14、15、26 的 Apple 芯片或 Intel Mac 上运行：
#   - 调试版 App（临时签名，带调试命令），压缩为 wdrop-dev.zip
#   - 运行时探针和界面回归测试的可执行文件
#   - 发送调试命令和检查剪贴板的小工具
# 用法：Scripts/build-compat-smoke.sh <输出目录>
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:?用法：Scripts/build-compat-smoke.sh <输出目录>}"
archs=(arm64 x86_64)
minimum=14.0
mkdir -p "$out"
out="$(cd "$out" && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/wdrop-compat-build.XXXXXX")"
trap 'rm -rf "$work"' EXIT
cd "$repo_root"

echo "构建调试版 App…"
xcodebuild -quiet -project wdrop.xcodeproj -scheme wdrop -configuration Debug \
    -destination "generic/platform=macOS" ONLY_ACTIVE_ARCH=NO ARCHS="${archs[*]}" \
    -derivedDataPath .build/xcode-compat CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO build
ditto -c -k --keepParent .build/xcode-compat/Build/Products/Debug/wdrop-dev.app "$out/wdrop-dev.zip"

echo "构建探针和回归测试（最低系统 ${minimum}，${archs[*]}）…"
# 直接用上面 xcodebuild 构建出的各模块（以 macOS 14 为目标，可测试），不依赖 swift build 的产物目录：
# 不同版本的 SwiftPM 产物布局不同。Debug 构建带代码覆盖插桩，链接时要 -profile-generate。
products=".build/xcode-compat/Build/Products/Debug"
sqlite_module=".build/xcode-compat/SourcePackages/checkouts/GRDB.swift/Sources/GRDBSQLite/module.modulemap"
swiftc=(
    xcrun swiftc -swift-version 6 -default-isolation MainActor -parse-as-library -D DEBUG -profile-generate
    -enable-upcoming-feature NonisolatedNonsendingByDefault
    -enable-upcoming-feature InferIsolatedConformances
    -enable-upcoming-feature MemberImportVisibility
    -module-cache-path "$work/module-cache"
)
package=(
    -I "$products" -Xcc "-fmodule-map-file=$sqlite_module" -lsqlite3
    "$products/"{Agent,AgentProtocol,Capture,Classification,Core,Extraction,GRDB,Search,Storage}.o
)
app_ui=(wdrop/Sheet/*.swift wdrop/Shared/*.swift wdrop/App/ClipboardPauseOption.swift)

# 每种架构分别编译，再合成通用二进制
build() {  # <输出名> <源文件…>
    local name=$1
    shift
    local arch
    local -a slices=()
    for arch in "${archs[@]}"; do
        "${swiftc[@]}" -target "$arch-apple-macos$minimum" "$@" -o "$work/$name-$arch"
        slices+=("$work/$name-$arch")
    done
    lipo -create "${slices[@]}" -output "$out/$name"
}
build compat-runtime-probe "${package[@]}" Scripts/RegressionTests/CompatRuntimeProbe.swift
build legacy-ui-tests "${package[@]}" "${app_ui[@]}" Scripts/RegressionTests/LegacyUITests.swift
build text-entry-tests "${package[@]}" "${app_ui[@]}" Scripts/RegressionTests/TextEntryTests.swift
# 脚本式的顶层代码，不用上面的 -parse-as-library
for tool in debug-command:Scripts/debug-command.swift pasteboard-tool:Scripts/RegressionTests/PasteboardTool.swift; do
    name=${tool%%:*}
    for arch in "${archs[@]}"; do
        xcrun swiftc -target "$arch-apple-macos$minimum" -module-cache-path "$work/module-cache" \
            "${tool#*:}" -o "$work/$name-$arch"
    done
    lipo -create "$work/$name"-arm64 "$work/$name"-x86_64 -output "$out/$name"
done

zsh Scripts/check-minimum-system.sh .build/xcode-compat/Build/Products/Debug/wdrop-dev.app "${archs[@]}"
for binary in "$out"/compat-runtime-probe "$out"/legacy-ui-tests "$out"/text-entry-tests "$out"/debug-command \
    "$out"/pasteboard-tool; do
    for arch in "${archs[@]}"; do
        version=$(vtool -arch "$arch" -show-build "$binary" | awk '$1 == "minos" { print $2; exit }')
        [[ $version == "$minimum" ]] || { echo "${binary##*/} ${arch} 的最低系统是 ${version}，应为 ${minimum}" >&2; exit 1; }
    done
done
echo "完成：$out"
