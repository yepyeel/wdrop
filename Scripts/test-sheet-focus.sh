#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/wdrop-sheet-focus.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT

# 使用 AppKit 真正处理重放的按键；不启动 wdrop，也不访问系统剪贴板。
xcrun swiftc -swift-version 6 -default-isolation MainActor -parse-as-library \
    -module-cache-path "$test_dir/module-cache" \
    "$repo_root/wdrop/Sheet/SheetModel.swift" \
    "$repo_root/Scripts/RegressionTests/SheetFocusTests.swift" \
    -o "$test_dir/sheet-focus-tests"
"$test_dir/sheet-focus-tests"
