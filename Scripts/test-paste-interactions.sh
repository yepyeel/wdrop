#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/wdrop-paste-tests.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT

# 界面和 wdropkit 都使用真实的生产代码。测试换掉 SheetController 的自动粘贴接口和剪贴板：
# 只记录调用，不写系统剪贴板、不发送按键；数据库在内存中。
source "$repo_root/Scripts/wdropkit-products.sh"

xcrun swiftc -swift-version 6 -default-isolation MainActor -parse-as-library -D DEBUG \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -enable-upcoming-feature InferIsolatedConformances \
    -enable-upcoming-feature MemberImportVisibility \
    -module-cache-path "$test_dir/module-cache" -I "$products" -Xcc -fmodule-map-file="$sqlite_module" \
    -L "$products" -lwdropkit -lsqlite3 \
    "$repo_root"/wdrop/Sheet/*.swift \
    "$repo_root"/wdrop/Shared/*.swift \
    "$repo_root/wdrop/App/ClipboardPauseOption.swift" \
    "$repo_root/Scripts/RegressionTests/PasteInteractionTests.swift" \
    -o "$test_dir/paste-interaction-tests"
"$test_dir/paste-interaction-tests"
