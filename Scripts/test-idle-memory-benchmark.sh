#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
probe_derived="$repo_root/.build/idle-memory-benchmark"
probe_output="$repo_root/.build/idle-memory-results/$(date +%Y%m%d-%H%M%S)"
build_only=false
skip_build=false
agent_benchmark=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --build-only) build_only=true; shift ;;
        --skip-build) skip_build=true; shift ;;
        --agent) agent_benchmark=true; shift ;;
        --output) probe_output="$2"; shift 2 ;;
        *) echo "Usage: $0 [--build-only | --skip-build] [--agent] [--output directory]" >&2; exit 2 ;;
    esac
done
mkdir -p "$probe_output"
probe_output="$(cd "$probe_output" && pwd)"
if [[ "$skip_build" != true ]]; then
    if ! xcodebuild -project "$repo_root/wdrop.xcodeproj" -scheme wdrop -configuration Debug \
        -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$probe_derived" \
        -clonedSourcePackagesDirPath "$repo_root/.build/xcode/SourcePackages" -disableAutomaticPackageResolution \
        PRODUCT_BUNDLE_IDENTIFIER=com.yepyeel.wdrop.memory-probe INFOPLIST_KEY_CFBundleDisplayName=wdrop-memory-probe \
        SWIFT_OPTIMIZATION_LEVEL=-O build > "$probe_output/build.log" 2>&1; then
        tail -80 "$probe_output/build.log"
        exit 1
    fi
fi
probe_app="$probe_derived/Build/Products/Debug/wdrop-dev.app"
if [[ ! -d "$probe_app" ]]; then echo "Missing probe app: $probe_app" >&2; exit 1; fi
probe_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$probe_app/Contents/Info.plist")
if [[ "$probe_id" != com.yepyeel.wdrop.memory-probe ]]; then
    echo "Refusing to launch a non-probe bundle: $probe_id" >&2
    exit 1
fi
if [[ "$build_only" == true ]]; then
    echo "Built: $probe_app"
    echo "Build log: $probe_output/build.log"
    exit 0
fi
# 不终止任何现有 App；检测只用自己的进程、Bundle ID 和临时磁盘库。
if pgrep -f "$probe_app/Contents/MacOS/wdrop-dev" > /dev/null; then
    echo "Another isolated benchmark is still running; finish it before starting a new run." >&2
    exit 1
fi
if [[ -e "$probe_output/results.json" ]]; then
    echo "Choose a new output directory; results.json already exists." >&2
    exit 1
fi
if [[ "$agent_benchmark" == true ]]; then
    echo "Launching the actual Sheet with concurrent Agent searches over 100,000 items."
else
    echo "Launching actual Sheet and management windows; six 30-second idle cycles."
fi
echo "Results: $probe_output"
if [[ "$agent_benchmark" == true ]]; then
    open -n "$probe_app" --args --idle-memory-benchmark "$probe_output" --agent-mcp-benchmark
else
    open -n "$probe_app" --args --idle-memory-benchmark "$probe_output"
fi
# 主调用可按工具会话轮询此进程；不要写入日常开发版或正式版的设置/数据。
python3 - "$probe_output/results.json" <<'PY'
import json, pathlib, sys, time
path = pathlib.Path(sys.argv[1])
deadline = time.monotonic() + 660
last = None
while time.monotonic() < deadline:
    try:
        result = json.loads(path.read_text())
    except (OSError, ValueError):
        time.sleep(1)
        continue
    status = result.get('status')
    progress = (len(result.get('samples', [])), len(result.get('timings', [])))
    if progress != last:
        print(f"Samples: {progress[0]}, timings: {progress[1]}, status: {status}", flush=True)
        last = progress
    if status in ('passed', 'failed'):
        print(json.dumps({'status': status, 'error': result.get('error'), 'results': str(path)}, ensure_ascii=False), flush=True)
        sys.exit(0 if status == 'passed' else 1)
    time.sleep(1)
raise SystemExit('Benchmark timed out; inspect progress.log and the isolated probe process.')
PY
