#!/bin/bash
# MC-30、MC-33：用已构建的 Debug helper 和临时 socket 测试完整链路。
set -euo pipefail
cd "$(dirname "$0")/.."

helper=${1:-.build/xcode/Build/Products/Debug/wdrop-dev.app/Contents/MacOS/wdrop-mcp}
if [[ ! -x "$helper" ]]; then
    echo "先构建 Debug wdrop，或传入 Debug wdrop-mcp 的路径。" >&2
    exit 1
fi

WDROP_MCP_EXECUTABLE="$(cd "$(dirname "$helper")" && pwd)/$(basename "$helper")" \
    swift test --package-path Packages/wdropkit --filter 'AgentBridgeTests|MCPSessionTests|AgentFrameTests'
