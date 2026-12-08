#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
claude="${WDROP_TEST_CLAUDE_BIN:-$(command -v claude || true)}"
codex="${WDROP_TEST_CODEX_BIN:-$(command -v codex || true)}"
if [[ "$claude" != /* || "$codex" != /* || ! -x "$claude" || ! -x "$codex" ]]; then
    echo "Provide executable paths with WDROP_TEST_CLAUDE_BIN and WDROP_TEST_CODEX_BIN." >&2
    exit 1
fi
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/wdrop-agent-setup.XXXXXX")"
trap 'rm -rf "$test_dir"' EXIT

xcrun swiftc -swift-version 6 -default-isolation MainActor -parse-as-library \
    -module-cache-path "$test_dir/module-cache" "$repo_root/wdrop/Settings/AgentCLIConfiguration.swift" \
    "$repo_root/Scripts/RegressionTests/AgentCLIConfigurationTests.swift" -o "$test_dir/agent-setup-tests"
"$test_dir/agent-setup-tests" "$test_dir" "$claude" "$codex"
