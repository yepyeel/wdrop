#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/wdrop-reference-tests.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT

# 内存数据库、临时文件和独立通知中心；不卸载真实磁盘。
source "$repo_root/Scripts/wdropkit-products.sh"

xcrun swiftc -swift-version 6 -default-isolation MainActor -parse-as-library \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -enable-upcoming-feature InferIsolatedConformances \
    -enable-upcoming-feature MemberImportVisibility \
    -module-cache-path "$test_dir/module-cache" -I "$products" -Xcc -fmodule-map-file="$sqlite_module" \
    -L "$products" -lwdropkit -lsqlite3 \
    "$repo_root/wdrop/Sheet/PreviewLoader.swift" \
    "$repo_root/wdrop/Sheet/CodeHighlighting.swift" \
    "$repo_root/wdrop/Sheet/RichTextDocument.swift" \
    "$repo_root/wdrop/Shared/Color+Appearance.swift" \
    "$repo_root/wdrop/Shared/ApplicationIcon.swift" \
    "$repo_root/wdrop/App/ReferenceHealthMonitor.swift" \
    "$repo_root/Scripts/RegressionTests/ReferenceHealthTests.swift" \
    -o "$test_dir/reference-tests"
"$test_dir/reference-tests"
