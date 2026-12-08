#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/wdrop-hidden-view-tests.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT

# 直接编译实际控制器，通过真实窗口、按键和弱引用验证释放，不需要业务数据库。
xcrun swiftc -swift-version 6 -default-isolation MainActor -parse-as-library \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -enable-upcoming-feature InferIsolatedConformances \
    -enable-upcoming-feature MemberImportVisibility \
    -module-cache-path "$test_dir/module-cache" \
    "$repo_root/wdrop/Shared/TextEntryController.swift" \
    "$repo_root/wdrop/Shared/ToastController.swift" \
    "$repo_root/wdrop/Shared/ToastView.swift" \
    "$repo_root/wdrop/Shared/FloatingPanel.swift" \
    "$repo_root/wdrop/Shared/FloatingCard.swift" \
    "$repo_root/wdrop/Shared/LegacyUI.swift" \
    "$repo_root/wdrop/Shared/Color+Appearance.swift" \
    "$repo_root/wdrop/Shared/NSScreen+Mouse.swift" \
    "$repo_root/Scripts/RegressionTests/HiddenViewLifetimeTests.swift" \
    -o "$test_dir/hidden-view-tests"
"$test_dir/hidden-view-tests"
