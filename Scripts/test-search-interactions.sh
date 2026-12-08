#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/wdrop-search-tests.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT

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
    "$repo_root/Scripts/RegressionTests/SearchInteractionTests.swift" \
    -o "$test_dir/search-interaction-tests"
"$test_dir/search-interaction-tests"
