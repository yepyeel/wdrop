#!/bin/bash
# Issue #3：在目标系统（macOS 14、15、26）上运行 Scripts/build-compat-smoke.sh 的产物：
#   1. 运行时探针（数据库观察、图片文字识别）和界面回归测试（替代界面的拖动范围、文字卡片的按键）
#   2. 检查 wdrop-mcp 有执行权限、空输入时正常退出
#   3. 启动一份隔离的调试版 App（本次专用的 Bundle ID 和数据目录，见 compat-smoke-lib.sh），用调试命令打开
#      首次启动窗口、底部栏、确认卡片、文字卡片、查看窗口、管理窗口和设置、授权引导；每一步按窗口身份核对窗口
#      存在、可见、状态正确并截图，缺任何一个都算失败。最后确认 App 仍在运行、没有它的崩溃报告。
#
# 同一用户同时只运行一次，后来的一次等前一次结束（共享的系统偏好、剪贴板和焦点）。
# 打开系统设置、开关「减少透明度」只在 CI 上或带 --allow-system-changes 时运行，这时开启失败也算失败；
# 「减少透明度」的原值在结束、失败或中断时恢复。往真实剪贴板写测试文字只在 CI 的一次性机器上做：
# 剪贴板无法无损恢复（多种格式、图片、隐私标记，以及期间用户新复制的内容），本机不碰剪贴板；
# CI 上有其他 wdrop 在运行时也不写，免得它们记下测试文字。需要人在系统设置里授权、或在别的 App 里操作的条目不在这里。
# WDROP_SMOKE_STAGES 只给自测用，逗号分隔的 probes、session、transparency，默认全部。
# 用法：Scripts/run-compat-smoke.sh <构建输出目录> <结果目录> [--allow-system-changes]
set -uo pipefail

usage="用法：Scripts/run-compat-smoke.sh <构建输出目录> <结果目录> [--allow-system-changes]"
tools_arg="$(cd "${1:?$usage}" && pwd)"
results_arg="${2:?$usage}"
allow_system_changes=0
[[ ${CI:-} == true || ${3:-} == --allow-system-changes ]] && allow_system_changes=1
on_ci=0
[[ ${CI:-} == true ]] && on_ci=1
stages=",${WDROP_SMOKE_STAGES:-probes,session,transparency},"
has_stage() { [[ $stages == *",$1,"* ]]; }

source "$(dirname "$0")/compat-smoke-lib.sh"
smoke_tools="$tools_arg"

mkdir -p "$results_arg/screens"
smoke_results="$(cd "$results_arg" && pwd)"
smoke_summary="$smoke_results/summary.txt"
: > "$smoke_summary"
work="$(mktemp -d "${TMPDIR:-/tmp}/wdrop-compat-run.XXXXXX")"
started="$work/started"
touch "$started"
finish() {
    smoke_cleanup
    rm -rf "$work"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
# 探针和回归测试带代码覆盖插桩，覆盖数据写到临时目录
export LLVM_PROFILE_FILE="$work/%p.profraw"
acquire_smoke_lock || exit 1

{
    sw_vers
    echo "Architecture: $(uname -m)"
    echo "Model: $(sysctl -n hw.model)"
} | tee "$smoke_results/system.txt"
major=$(sw_vers -productVersion | cut -d. -f1)

# MARK: - 探针和回归测试

probe() {  # <名字> <命令…>
    local name=$1
    shift
    # 9>&-：探针不继承运行锁的描述符，脚本被强制结束时锁不会被还在跑的探针拖住
    if "$@" > "$smoke_results/$name.log" 2>&1 9>&-; then
        pass "$name: $(grep -E '^PASS' "$smoke_results/$name.log" | tail -1)"
    else
        failed "$name: $(grep -m1 -E '^FAIL|error' "$smoke_results/$name.log")"
    fi
}
if has_stage probes; then
    probe compat-runtime-probe "$smoke_tools/compat-runtime-probe"
    probe legacy-ui "$smoke_tools/legacy-ui-tests"
    if ((major >= 26)); then
        probe legacy-ui-forced "$smoke_tools/legacy-ui-tests" -debug.forcesLegacyUI YES
    fi
    probe text-entry "$smoke_tools/text-entry-tests"
fi

# MARK: - 隔离的 App

if ! prepare_app "$smoke_tools/wdrop-dev.zip" "$work/app"; then
    failed "没能准备隔离的 App 副本"
    exit 1
fi
note "隔离副本：$app_bundle_id"
check_helper "$app/Contents/MacOS/wdrop-mcp"

others=$(other_instances)
if [[ -n $others ]]; then
    note "本机有其他 wdrop 在运行，不写剪贴板："
    note "$others"
fi
seeded=0

session() {
    launch_app || return
    require_window onboarding 01-first-launch
    send closeWindows

    # T2：复制一段文字，几秒内应记进本次副本自己的数据库。只在 CI 的一次性机器上写真实剪贴板，不恢复
    if ((on_ci)) && [[ -z $others ]]; then
        marker="wdrop compat smoke $(date +%s)"
        printf '%s' "$marker" | pbcopy
        local recorded=0 _
        for _ in $(seq 1 25); do
            recorded=$(sqlite3 "file:$app_data/wdrop.sqlite?mode=ro" \
                "SELECT count(*) FROM item WHERE zone = 'clipboard' AND searchText = '$marker'" 2> /dev/null || echo 0)
            [[ $recorded == 1 ]] && break
            sleep 0.4
        done
        if [[ $recorded == 1 ]]; then
            pass "复制的文字记进了剪贴板历史"
        else
            failed "复制的文字没有记进剪贴板历史（${recorded}）"
        fi
    elif ((on_ci)); then
        note "SKIP 剪贴板记录：有其他 wdrop 在运行"
    else
        note "SKIP 剪贴板记录：本机不写真实剪贴板（无法无损恢复），只在 CI 上验证"
    fi

    send useLightAppearance
    send toggleSheet 1.5
    send seedClipboardCards 1
    seeded=1
    require_window sheet 02-sheet-light 'cards=([2-9]|[1-9][0-9])'
    send useDarkAppearance 1
    require_window sheet 03-sheet-dark 'cards=([2-9]|[1-9][0-9])'
    send useLightAppearance 1
    send askPasteConfirmation 1
    require_window confirmation 04-confirmation
    send pressEscape 1
    send newText 1.5
    require_window textEntry 05-text-entry
    send pressEscape 1
    # 卡片关闭后底部栏可能已经收起，这是允许的中间状态：收起时重新打开，再核对它确实打开了
    if ! window_visible sheet; then
        note "06：卡片关闭后底部栏已收起，重新打开"
        send toggleSheet 1.5
    fi
    require_window sheet 06-sheet-reopened 'cards=([2-9]|[1-9][0-9])'
    # 查看窗口显示选中的卡片：标题必须是本次副本数据库里的一个条目，不是空的「查看」窗口
    send pressSpace 2
    if require_window view 07-view-window; then
        local title escaped count
        title=$(window_field view title)
        escaped=${title//\'/\'\'}
        count=$(sqlite3 "file:$app_data/wdrop.sqlite?mode=ro" \
            "SELECT count(*) FROM item WHERE deletedAt IS NULL AND title = '$escaped'" 2> /dev/null || echo 0)
        if [[ -n $title && $count -ge 1 ]]; then
            pass "07：查看窗口显示的是库里的条目「${title}」"
        else
            failed "07：查看窗口的标题「${title}」不是本次副本里的条目"
        fi
    fi
    send closeWindows 1
    send manager.show 2
    require_window manager 08-manager
    send manager.library 1
    require_window manager 09-manager-library '^library$'
    send manager.settings.general 1.5
    require_window manager 10-settings-general 'general'
    send manager.settings.clipboard 1
    send manager.scrollDown 1.5
    require_window manager 11-settings-scrolled 'clipboard'
    send closeWindows 1
    if ((allow_system_changes)); then
        # 会打开系统设置
        send startAccessibilityGuide 2
        # 引导卡片要等系统设置的窗口出现后才显示，第一次打开系统设置可能比较慢
        window_timeout=20 require_window guide 12-accessibility-guide
    else
        note "SKIP 授权引导：会打开系统设置，需要 CI 或 --allow-system-changes"
    fi
    if app_alive; then
        pass "App 在全部操作之后仍在运行"
    else
        failed "App 在操作过程中退出"
    fi
    stop_app
}
has_stage session && session

# 减少透明度：改的是系统偏好，结束时恢复原值。要求了这项检查（CI 或 --allow-system-changes）时，
# 开不了就算失败，不能让缺少 T5 截图的运行通过。
transparency() {
    if ! ((allow_system_changes)); then
        note "SKIP 减少透明度：需要 CI 或 --allow-system-changes"
        return 0
    fi
    if ! set_reduce_transparency true 2> "$work/reduce-transparency.log"; then
        failed "无法开启减少透明度：$(head -1 "$work/reduce-transparency.log")"
        restore_reduce_transparency
        return 1
    fi
    note "已开启减少透明度（原值：${saved_transparency}）"
    if launch_app; then
        # 新副本第一次启动会打开首次启动窗口，先关掉，和会话那一段一致
        send closeWindows
        send toggleSheet 1.5
        if ! ((seeded)); then
            send seedClipboardCards 1
        fi
        require_window sheet 13-sheet-reduce-transparency 'cards=([2-9]|[1-9][0-9])'
        send askPasteConfirmation 1
        require_window confirmation 14-confirmation-reduce-transparency
        send pressEscape 1
        stop_app
    fi
    restore_reduce_transparency
}
has_stage transparency && transparency

/usr/bin/log show --style compact --last 15m --predicate "subsystem == \"$app_bundle_id\"" \
    > "$smoke_results/app.log" 2>&1 || true
crashes=$(find ~/Library/Logs/DiagnosticReports -name 'wdrop*' -newer "$started" -print0 2> /dev/null |
    xargs -0 grep -l -- "$app_bundle_id" 2> /dev/null)
if [[ -n $crashes ]]; then
    mkdir -p "$smoke_results/crashes"
    while IFS= read -r crash; do cp "$crash" "$smoke_results/crashes/"; done <<< "$crashes"
    failed "有崩溃报告：$(echo "$crashes" | xargs -n1 basename | tr '\n' ' ')"
else
    pass "没有这次 App 的崩溃报告"
fi

note "失败 ${smoke_failures} 项"
exit $((smoke_failures > 0))
