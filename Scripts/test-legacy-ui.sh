#!/bin/bash
# D-107：macOS 14、15 的替代界面（拖动范围、命中测试）。在新系统上用 -debug.forcesLegacyUI 强制走替代实现，
# 再不带参数跑一次，确认 macOS 26 起的路径没有旧的拖动视图。参数不写入偏好设置。
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/wdrop-legacy-ui-tests.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT

source "$repo_root/Scripts/wdropkit-products.sh"

xcrun swiftc -swift-version 6 -default-isolation MainActor -parse-as-library -D DEBUG \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -enable-upcoming-feature InferIsolatedConformances \
    -enable-upcoming-feature MemberImportVisibility \
    ${WDROP_TEST_TARGET:+-target "$WDROP_TEST_TARGET"} \
    -module-cache-path "$test_dir/module-cache" -I "$products" -Xcc -fmodule-map-file="$sqlite_module" \
    -L "$products" -lwdropkit -lsqlite3 \
    "$repo_root"/wdrop/Sheet/*.swift \
    "$repo_root"/wdrop/Shared/*.swift \
    "$repo_root/wdrop/App/ClipboardPauseOption.swift" \
    "$repo_root/Scripts/RegressionTests/LegacyUITests.swift" \
    -o "$test_dir/legacy-ui-tests"
"$test_dir/legacy-ui-tests" -debug.forcesLegacyUI YES
"$test_dir/legacy-ui-tests"
