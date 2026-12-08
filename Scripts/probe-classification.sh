#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
build_dir="$(mktemp -d "${TMPDIR:-/tmp}/wdrop-classification-probe.XXXXXX")"
trap 'rm -rf "$build_dir"' EXIT

# 会联网：用 wdrop 钥匙串中的 API Key 发送虚构样本，产生少量费用。
# 第一次读取钥匙串时系统会询问是否允许。
# 参数：[--provider typeSafe|openAI] [把逐条结果写成 JSON 的路径]，默认 TypeSafe Jev。
swift build --package-path "$repo_root/Packages/wdropkit" --quiet
products="$repo_root/Packages/wdropkit/.build/out/Products/Debug"
sqlite_module="$repo_root/Packages/wdropkit/.build/checkouts/GRDB.swift/Sources/GRDBSQLite/module.modulemap"

xcrun swiftc -swift-version 6 -default-isolation MainActor -parse-as-library \
    -enable-upcoming-feature NonisolatedNonsendingByDefault \
    -enable-upcoming-feature InferIsolatedConformances \
    -enable-upcoming-feature MemberImportVisibility \
    -module-cache-path "$build_dir/module-cache" -I "$products" -Xcc -fmodule-map-file="$sqlite_module" \
    -L "$products" -lwdropkit -lsqlite3 \
    "$repo_root/Scripts/Probes/ClassificationProbe.swift" \
    -o "$build_dir/classification-probe"
"$build_dir/classification-probe" "$@"
