#!/bin/bash
# Scripts/compat-smoke-lib.sh 和 Scripts/run-compat-smoke.sh 的反例测试，用 Scripts/build-compat-smoke.sh 的产物：
#   1. wdrop-mcp 没有执行权限、文件缺失时判定失败，正常的副本通过
#   2. 已有另一个 wdrop 实例时，open 失败不能当成启动成功；结束和调试命令只作用于本次副本，另一个实例不受影响
#   3. 要求的窗口没有打开时判定失败，打开后通过
#   4. 「减少透明度」原来是开、关或未设置时，正常结束和中断后都恢复原状（用临时偏好域代替系统偏好）
#   5. 有另一个实例在运行、偏好原来是开时，完整运行一次冒烟：另一个实例仍在，偏好仍是开
# 会启动 App 副本；第 5 项还会打开系统设置，只在 CI 上或带 --allow-system-changes 时运行。
# 用法：Scripts/test-compat-smoke.sh <构建输出目录> [--allow-system-changes]
set -uo pipefail

usage="用法：Scripts/test-compat-smoke.sh <构建输出目录> [--allow-system-changes]"
tools="$(cd "${1:?$usage}" && pwd)"
allow_system_changes=0
[[ ${CI:-} == true || ${2:-} == --allow-system-changes ]] && allow_system_changes=1
repo="$(cd "$(dirname "$0")/.." && pwd)"
test_domain="com.yepyeel.wdrop.compat-smoke-test.$$"
export WDROP_SMOKE_PREFERENCE_DOMAIN="$test_domain"
source "$repo/Scripts/compat-smoke-lib.sh"
smoke_tools="$tools"
work="$(mktemp -d "${TMPDIR:-/tmp}/wdrop-compat-test.XXXXXX")"
smoke_results="$work/results"
mkdir -p "$smoke_results/screens"
checks=0
errors=0

# 另一个实例：一份身份不同的副本，代替日常运行的开发版
other_app=""
other_bundle_id=""
other_data=""
other_pids() { [[ -n $other_app ]] && pgrep -f -- "$other_app/Contents/MacOS/wdrop-dev" || true; }

cleanup() {
    smoke_cleanup
    local pid
    for pid in $(other_pids); do kill "$pid" 2> /dev/null; done
    if [[ -n $other_bundle_id ]]; then
        defaults delete "$other_bundle_id" > /dev/null 2>&1 || true
        rm -f "$HOME/Library/Preferences/$other_bundle_id.plist"
    fi
    case $other_data in
        "$HOME/Library/Application Support/wdrop-compat-smoke-"?*) rm -rf "$other_data" ;;
    esac
    [[ -n $other_app && -d $other_app ]] && "$lsregister" -u "$other_app" > /dev/null 2>&1
    defaults delete "$test_domain" > /dev/null 2>&1 || true
    rm -f "$HOME/Library/Preferences/$test_domain.plist"
    rm -rf "$work"
}
trap cleanup EXIT

expect() {  # <条件成立时的退出码 0> <说明>
    checks=$((checks + 1))
    if [[ $1 == 0 ]]; then
        echo "✓ $2"
    else
        echo "✗ $2"
        errors=$((errors + 1))
    fi
}

# 运行一个检查函数，返回它是否通过（0）。失败计数不影响本测试
quietly() {
    local before=$smoke_failures
    "$@" > /dev/null 2>&1
    local code=$?
    smoke_failures=$before
    return $code
}

# MARK: - 1. wdrop-mcp

prepare_app "$tools/wdrop-dev.zip" "$work/ours" || { echo "✗ 没能准备副本"; exit 1; }
helper="$app/Contents/MacOS/wdrop-mcp"
quietly check_helper "$helper"
expect $? "正常的 wdrop-mcp 通过"
cp "$helper" "$work/helper-no-exec"
chmod 0644 "$work/helper-no-exec"
quietly check_helper "$work/helper-no-exec"
expect $((! $?)) "没有执行权限（0644）的 wdrop-mcp 判定失败"
"$work/helper-no-exec" < /dev/null > /dev/null 2>&1
expect $(($? == 126 ? 0 : 1)) "反例确实无法执行（退出码 126）"
quietly check_helper "$work/missing/wdrop-mcp"
expect $((! $?)) "缺失的 wdrop-mcp 判定失败"

# MARK: - 2. 另一个实例

ours_app=$app ours_bundle_id=$app_bundle_id ours_data=$app_data
prepare_app "$tools/wdrop-dev.zip" "$work/other" || { echo "✗ 没能准备另一个副本"; exit 1; }
other_app=$app other_bundle_id=$app_bundle_id other_data=$app_data
open -n "$other_app"
for _ in $(seq 1 50); do
    [[ -n $(other_pids) ]] && break
    sleep 0.2
done
other_pid=$(other_pids | head -1)
expect $([[ -n $other_pid ]] && echo 0 || echo 1) "另一个实例已启动（进程 ${other_pid:-无}）"
sleep 3

# 回到本次副本；open 失败时，即使有同名进程在运行也不能算启动成功
app="$work/missing/wdrop-dev.app" app_bundle_id=$ours_bundle_id app_data=$ours_data
quietly launch_app
expect $((! $?)) "open 失败时判定没有启动（另一个同名进程在运行）"
app=$ours_app
others=$(other_instances)
expect $([[ $others == *"$other_app"* && $others != *"$ours_app/"* ]] && echo 0 || echo 1) \
    "能发现另一个实例，不把本次副本算进去"

quietly launch_app
expect $? "本次副本启动"
ours_pid=$app_pid
expect $([[ -n $ours_pid && $ours_pid != "$other_pid" ]] && echo 0 || echo 1) "本次副本的进程不是另一个实例"

# MARK: - 3. 窗口没有打开时失败

quietly require_window manager missing-manager
expect $((! $?)) "管理窗口没有打开时 require_window 判定失败"
quietly require_window view missing-view
expect $((! $?)) "查看窗口没有打开时 require_window 判定失败"
send manager.show 2
quietly require_window manager opened-manager
expect $? "打开管理窗口后 require_window 通过"
quietly require_window manager opened-manager-settings 'general'
expect $((! $?)) "管理窗口的位置不对时 require_window 判定失败"

# 调试命令只发给本次副本：另一个实例的管理窗口没有打开
app_bundle_id=$other_bundle_id
quietly require_window manager other-manager
expect $((! $?)) "另一个实例没有收到打开管理窗口的命令"
app_bundle_id=$ours_bundle_id

stop_app
expect $([[ -z $(app_pids) ]] && echo 0 || echo 1) "本次副本已结束"
expect $(kill -0 "$other_pid" 2> /dev/null && echo 0 || echo 1) "结束本次副本不影响另一个实例"

# MARK: - 4. 偏好恢复

pref() { defaults read "$test_domain" reduceTransparency 2> /dev/null || echo unset; }
for original in 1 0 unset; do
    defaults delete "$test_domain" > /dev/null 2>&1
    [[ $original != unset ]] && defaults write "$test_domain" reduceTransparency -bool "$([[ $original == 1 ]] && echo true || echo false)"
    (
        saved_transparency=""
        set_reduce_transparency true
        restore_reduce_transparency
    )
    expect $([[ $(pref) == "$original" ]] && echo 0 || echo 1) "原值 ${original}：正常结束后恢复（实际 $(pref)）"
    # 中断：改完偏好后收到 TERM，退出时的清理恢复原值
    (
        saved_transparency=""
        trap restore_reduce_transparency EXIT
        trap 'exit 143' TERM
        set_reduce_transparency "$([[ $original == 1 ]] && echo false || echo true)"
        pref > "$work/during"
        # bash 3.2 没有 BASHPID：sh 的父进程就是这个子 shell
        kill -TERM "$(sh -c 'echo $PPID')"
        sleep 5
    )
    status=$?
    during=$(cat "$work/during")
    expect $([[ $status == 143 && $during != "$original" ]] && echo 0 || echo 1) \
        "原值 ${original}：运行中改成了 ${during}，随后被 TERM 中断（退出码 ${status}）"
    expect $([[ $(pref) == "$original" ]] && echo 0 || echo 1) "原值 ${original}：中断后恢复（实际 $(pref)）"
done

# MARK: - 5. 完整运行

if ((allow_system_changes)); then
    defaults write "$test_domain" reduceTransparency -bool true
    bash "$repo/Scripts/run-compat-smoke.sh" "$tools" "$work/full" --allow-system-changes > "$work/full.log" 2>&1
    code=$?
    expect $code "有另一个实例在运行时完整冒烟通过（退出码 ${code}）"
    expect $(grep -q "不写剪贴板" "$work/full/summary.txt" && echo 0 || echo 1) "有另一个实例时跳过写剪贴板"
    expect $(kill -0 "$other_pid" 2> /dev/null && echo 0 || echo 1) "完整冒烟之后另一个实例仍在运行"
    expect $([[ $(pref) == 1 ]] && echo 0 || echo 1) "偏好原来是开，完整冒烟之后仍是开（实际 $(pref)）"
    if ((code != 0)); then sed 's/^/    /' "$work/full/summary.txt"; fi
else
    echo "- 跳过完整运行：需要 CI 或 --allow-system-changes"
fi

if ((errors)); then
    echo "FAIL: ${errors}/${checks} 项"
    exit 1
fi
echo "PASS: ${checks} compat smoke checks"
