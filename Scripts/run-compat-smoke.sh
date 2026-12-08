#!/bin/bash
# Issue #3：在目标系统（macOS 14、15、26）上运行 Scripts/build-compat-smoke.sh 的产物：
#   1. 运行时探针（数据库观察、图片文字识别）和界面回归测试（替代界面的拖动范围、文字卡片的按键）
#   2. 检查 wdrop-mcp 能被系统加载
#   3. 启动调试版 App，用调试命令打开底部栏、确认卡片、文字卡片、查看窗口、管理窗口和设置、授权引导，
#      在浅色、深色和「减少透明度」下截图，最后检查 App 仍在运行、没有崩溃报告
# 只用调试版自己的数据目录（D-69），不碰正式版。需要人在系统设置里授权、或在别的 App 里操作的条目不在这里。
# 用法：Scripts/run-compat-smoke.sh <构建输出目录> <结果目录>
set -uo pipefail

bundle="$(cd "${1:?用法：Scripts/run-compat-smoke.sh <构建输出目录> <结果目录>}" && pwd)"
results="${2:?用法：Scripts/run-compat-smoke.sh <构建输出目录> <结果目录>}"
mkdir -p "$results/screens"
results="$(cd "$results" && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/wdrop-compat-run.XXXXXX")"
summary="$results/summary.txt"
: > "$summary"
started="$work/started"
touch "$started"
# 探针和回归测试带代码覆盖插桩，覆盖数据写到临时目录
export LLVM_PROFILE_FILE="$work/%p.profraw"
failures=0

note() { echo "$*" | tee -a "$summary"; }
pass() { note "PASS $*"; }
failed() { note "FAIL $*"; failures=$((failures + 1)); }

{
    sw_vers
    echo "Architecture: $(uname -m)"
    echo "Model: $(sysctl -n hw.model)"
} | tee "$results/system.txt"
major=$(sw_vers -productVersion | cut -d. -f1)

# MARK: - 探针和回归测试

probe() {  # <名字> <命令…>
    local name=$1
    shift
    if "$@" > "$results/$name.log" 2>&1; then
        pass "$name: $(grep -E '^PASS' "$results/$name.log" | tail -1)"
    else
        failed "$name: $(grep -m1 -E '^FAIL|error' "$results/$name.log")"
    fi
}
probe compat-runtime-probe "$bundle/compat-runtime-probe"
probe legacy-ui "$bundle/legacy-ui-tests"
if ((major >= 26)); then
    probe legacy-ui-forced "$bundle/legacy-ui-tests" -debug.forcesLegacyUI YES
fi
probe text-entry "$bundle/text-entry-tests"

# MARK: - App

ditto -x -k "$bundle/wdrop-dev.zip" "$work"
app="$work/wdrop-dev.app"
xattr -cr "$app"

# wdrop-mcp：没有 App 在监听时会报错退出，这里只看系统能不能加载它（缺库、缺符号会在 dyld 阶段失败）
"$app/Contents/MacOS/wdrop-mcp" < /dev/null > "$results/wdrop-mcp.log" 2>&1
code=$?
if ((code >= 128)) || grep -qE "dyld|Symbol not found|Library not loaded" "$results/wdrop-mcp.log"; then
    failed "wdrop-mcp 加载失败（退出码 ${code}）"
else
    pass "wdrop-mcp 可以加载（退出码 ${code}：$(head -1 "$results/wdrop-mcp.log")）"
fi

capture_file="$(getconf DARWIN_USER_TEMP_DIR)wdrop-capture.png"
send() {
    "$bundle/debug-command" "$1"
    sleep "${2:-0.8}"
}
# shot <文件名> <调试命令>：App 自己截取窗口（含材质），另外截一张全屏备查
shot() {
    local name=$1 command=$2
    rm -f "$capture_file"
    send "$command" 0.3
    for _ in $(seq 1 25); do
        [[ -s $capture_file ]] && break
        sleep 0.2
    done
    if [[ -s $capture_file ]]; then
        cp "$capture_file" "$results/screens/$name.png"
        note "screen $name.png"
    else
        note "screen $name.png：App 没有截到窗口"
    fi
    screencapture -x "$results/screens/$name-full.png" 2> /dev/null || true
}

launch() {
    open -n "$app"
    for _ in $(seq 1 50); do
        pgrep -x wdrop-dev > /dev/null && break
        sleep 0.2
    done
    if pgrep -x wdrop-dev > /dev/null; then
        sleep 4
        pass "App 启动（$1）"
        return 0
    fi
    failed "App 没有启动（$1）"
    return 1
}

if launch "首次启动"; then
    shot 01-first-launch captureFrontWindow
    send closeWindows
    # T2：复制一段文字，几秒内应记进调试版自己的数据库（D-69，不碰正式版）
    marker="wdrop compat smoke $(date +%s)"
    printf '%s' "$marker" | pbcopy
    database="$HOME/Library/Application Support/wdrop-dev/wdrop.sqlite"
    recorded=0
    for _ in $(seq 1 25); do
        recorded=$(sqlite3 "file:$database?mode=ro" \
            "SELECT count(*) FROM item WHERE zone = 'clipboard' AND searchText = '$marker'" 2> /dev/null || echo 0)
        [[ $recorded == 1 ]] && break
        sleep 0.4
    done
    if [[ $recorded == 1 ]]; then
        pass "复制的文字记进了剪贴板历史"
    else
        failed "复制的文字没有记进剪贴板历史（${recorded}）"
    fi
    send useLightAppearance
    send toggleSheet 1.5
    send seedClipboardCards 1
    shot 02-sheet-light captureFrontWindow
    send useDarkAppearance 1
    shot 03-sheet-dark captureFrontWindow
    send useLightAppearance 1
    send askPasteConfirmation 1
    shot 04-confirmation captureKeyWindow
    send pressEscape 1
    send newText 1.5
    shot 05-text-entry captureKeyWindow
    send pressEscape 1
    # 卡片关闭后底部栏可能已经收起：截不到时重新打开，再按空格打开查看窗口
    shot 06-sheet-after-cards captureFrontWindow
    if [[ ! -s "$results/screens/06-sheet-after-cards.png" ]]; then
        send toggleSheet 1.5
        shot 06-sheet-reopened captureFrontWindow
    fi
    send pressSpace 2
    shot 07-view-window captureFrontWindow
    send closeWindows 1
    send manager.show 2
    shot 08-manager-clipboard captureFrontWindow
    send manager.library 1
    shot 09-manager-library captureFrontWindow
    send manager.settings.general 1.5
    shot 10-settings-general captureFrontWindow
    send manager.settings.clipboard 1
    send manager.scrollDown 1.5
    shot 11-settings-scrolled captureFrontWindow
    send closeWindows 1
    send startAccessibilityGuide 4
    shot 12-accessibility-guide captureGuide
    send logGuide
    if pgrep -x wdrop-dev > /dev/null; then
        pass "App 在全部操作之后仍在运行"
    else
        failed "App 在操作过程中退出"
    fi
    pkill -x wdrop-dev
    sleep 1
fi

# 减少透明度：系统设置在 CI 上可能写不进去，写不进去时只记录
if defaults write com.apple.universalaccess reduceTransparency -bool true 2> "$results/reduce-transparency.log"; then
    note "已开启减少透明度"
    if launch "减少透明度"; then
        send toggleSheet 1.5
        shot 13-sheet-reduce-transparency captureFrontWindow
        send askPasteConfirmation 1
        shot 14-confirmation-reduce-transparency captureKeyWindow
        send pressEscape 1
        pkill -x wdrop-dev
        sleep 1
    fi
    defaults write com.apple.universalaccess reduceTransparency -bool false 2> /dev/null || true
else
    note "无法开启减少透明度：$(head -1 "$results/reduce-transparency.log")"
fi

/usr/bin/log show --style compact --last 15m --predicate 'subsystem == "com.yepyeel.wdrop.dev"' \
    > "$results/app.log" 2>&1 || true
crashes=$(find ~/Library/Logs/DiagnosticReports -name 'wdrop*' -newer "$started" 2> /dev/null)
if [[ -n $crashes ]]; then
    mkdir -p "$results/crashes"
    cp $crashes "$results/crashes/"
    failed "有崩溃报告：$(echo "$crashes" | xargs -n1 basename | tr '\n' ' ')"
else
    pass "没有崩溃报告"
fi

rm -rf "$work"
note "失败 $failures 项"
exit $((failures > 0))
