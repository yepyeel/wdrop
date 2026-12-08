#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/wdrop-storage-idle-tests.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT

# SH-11：真实 StorageView / ItemIcon，合成图片和内存数据库；不运行正式版。
swift build --package-path "$repo_root/Packages/wdropkit" --quiet
products="$repo_root/Packages/wdropkit/.build/out/Products/Debug"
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
    "$repo_root/wdrop/Management/ManagementModel.swift" \
    "$repo_root/wdrop/Management/ItemBrowser.swift" \
    "$repo_root/wdrop/Management/DiskUsageModel.swift" \
    "$repo_root/wdrop/Management/StorageView.swift" \
    "$repo_root/wdrop/Settings/SettingsPage.swift" \
    "$repo_root/wdrop/Settings/SettingsForm.swift" \
    "$repo_root/Scripts/RegressionTests/StorageIdleMemoryTests.swift" \
    -o "$test_dir/storage-idle-tests"
"$test_dir/storage-idle-tests"
