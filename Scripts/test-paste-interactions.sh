#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/wdrop-paste-tests.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT

# 界面和 wdropkit 都使用真实的生产代码。测试换掉 SheetController 的自动粘贴接口和剪贴板：
# 只记录调用，不写系统剪贴板、不发送按键；数据库在内存中。
swift build --package-path "$repo_root/Packages/wdropkit" --quiet
products="$repo_root/Packages/wdropkit/.build/out/Products/Debug"
# GRDB 把系统的 SQLite 包装成 C 模块 GRDBSQLite，编译时要告诉编译器它的位置
sqlite_module="$repo_root/Packages/wdropkit/.build/checkouts/GRDB.swift/Sources/GRDBSQLite/module.modulemap"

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
