#!/bin/bash
# Scripts/compat-smoke-lib.sh 和 Scripts/run-compat-smoke.sh 的反例测试，用 Scripts/build-compat-smoke.sh 的产物：
#   1. wdrop-mcp 没有执行权限、文件缺失时判定失败，正常的副本通过
#   2. （只在 CI 上）本机模式的冒烟不碰剪贴板：原来含图片和多种格式的内容不变，运行期间另一次复制的内容保留
#   3. 已有另一个 wdrop 实例时，open 失败不能当成启动成功；结束和调试命令只作用于本次副本，另一个实例不受影响
#   4. 要求的窗口没有打开时判定失败，打开后通过；并行检查时没有回应的副本拿不到另一份回执
#   5. 「减少透明度」原来是开、关或未设置时，正常结束和中断后都恢复原状；两次运行同时开始时依次进行，
#      结束后仍是原值；有遗留锁（已退出的进程号，或持有者被 kill -9）时同时启动两份也依次进行；
#      不持有锁的运行释放不掉别人的锁；要求这项检查时开不了算失败（都用临时偏好域代替系统偏好）
#   6. 有另一个实例在运行、偏好原来是开时，完整运行一次冒烟：另一个实例仍在，偏好仍是开
# 会启动 App 副本。第 2 项会改动剪贴板，只在 CI 上运行；第 6 项会打开系统设置，只在 CI 上或带
# --allow-system-changes 时运行。
# 用法：Scripts/test-compat-smoke.sh <构建输出目录> [--allow-system-changes]
set -uo pipefail

usage="用法：Scripts/test-compat-smoke.sh <构建输出目录> [--allow-system-changes]"
tools="$(cd "${1:?$usage}" && pwd)"
allow_system_changes=0
[[ ${CI:-} == true || ${2:-} == --allow-system-changes ]] && allow_system_changes=1
on_ci=0
[[ ${CI:-} == true ]] && on_ci=1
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

# MARK: - 2. 本机模式不碰剪贴板

# 在后台运行一次本机模式（去掉 CI 环境变量）的冒烟，只跑 App 会话
run_local_session() {  # <结果目录>
    env -u CI WDROP_SMOKE_STAGES=session bash "$repo/Scripts/run-compat-smoke.sh" "$tools" "$1" \
        --allow-system-changes > "$1.log" 2>&1
}

if ((on_ci)); then
    pb="$tools/pasteboard-tool"
    original=$("$pb" write-sample A)
    expect $([[ $original == *public.png* && $original == *com.yepyeel.wdrop.compat-test* ]] && echo 0 || echo 1) \
        "剪贴板放好了含图片和多种格式的内容（${original}）"
    run_local_session "$work/clipboard" &
    session_pid=$!
    for _ in $(seq 1 120); do
        grep -q "02-sheet-light" "$work/clipboard/summary.txt" 2> /dev/null && break
        sleep 0.5
    done
    during=$("$pb" fingerprint)
    expect $([[ $during == "$original" ]] && echo 0 || echo 1) \
        "冒烟运行中剪贴板没有被改动（changeCount、格式和数据都相同）"
    copied=$("$pb" write-sample B)
    wait "$session_pid"
    code=$?
    final=$("$pb" fingerprint)
    expect $code "本机模式的冒烟通过（退出码 ${code}）"
    expect $([[ $final == "$copied" ]] && echo 0 || echo 1) "运行期间另一次复制的内容在结束后保留（${final}）"
    expect $(grep -q "本机不写真实剪贴板" "$work/clipboard/summary.txt" && echo 0 || echo 1) \
        "本机模式跳过写剪贴板"
    if ((code != 0)); then sed 's/^/    /' "$work/clipboard/summary.txt"; fi
else
    echo "- 跳过剪贴板检查：会改动剪贴板，只在 CI 上运行"
fi

# MARK: - 3. 另一个实例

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

# MARK: - 4. 窗口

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

# 并行检查（各自一个进程）：本次副本的管理窗口开着；另一个实例开着但管理窗口没开；第三个 ID 没有 App 回应。
# 每个只能读到自己的回执：本次副本通过，另两个失败，没有回应的拿不到截图。
parallel_check() {  # <Bundle ID> <结果目录>
    WDROP_SMOKE_PREFERENCE_DOMAIN="$test_domain" bash -c '
        source "$1/Scripts/compat-smoke-lib.sh"
        smoke_tools=$2 app_bundle_id=$3 smoke_results=$4
        mkdir -p "$smoke_results/screens"
        window_timeout=3 require_window manager parallel-manager > "$smoke_results/out.log" 2>&1
    ' _ "$repo" "$tools" "$1" "$2"
}
silent_id="com.yepyeel.wdrop.compat-smoke.no-such-app.$$"
parallel_check "$ours_bundle_id" "$work/parallel-ours" &
ours_job=$!
parallel_check "$other_bundle_id" "$work/parallel-other" &
other_job=$!
parallel_check "$silent_id" "$work/parallel-silent" &
silent_job=$!
wait "$ours_job"
ours_code=$?
wait "$other_job"
other_code=$?
wait "$silent_job"
silent_code=$?
expect $ours_code "并行检查：本次副本读到自己的管理窗口回执并通过"
expect $([[ $other_code != 0 ]] && grep -q "没有 manager 窗口" "$work/parallel-other/out.log" && echo 0 || echo 1) \
    "并行检查：另一个实例读到的是自己的回执（没有管理窗口），不是本次副本的"
expect $([[ $silent_code != 0 && ! -e $work/parallel-silent/screens/parallel-manager.png ]] && echo 0 || echo 1) \
    "并行检查：没有回应的 ID 判定失败，也拿不到别人的截图"

stop_app
expect $([[ -z $(app_pids) ]] && echo 0 || echo 1) "本次副本已结束"
expect $(kill -0 "$other_pid" 2> /dev/null && echo 0 || echo 1) "结束本次副本不影响另一个实例"

# MARK: - 5. 偏好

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

# 运行锁：（可选）等到同一个起跑时间，拿到锁后记下开始时间，把偏好改成开，过一会儿恢复，记下结束时间（epoch）
lock_worker() {  # <记录文件> [持有秒数] [起跑的 epoch]
    WDROP_SMOKE_PREFERENCE_DOMAIN="$test_domain" bash -c '
        source "$1/Scripts/compat-smoke-lib.sh"
        trap smoke_cleanup EXIT
        [[ -n $4 ]] && perl -MTime::HiRes=time,sleep -e "sleep(\$ARGV[0] - time) if \$ARGV[0] > time" "$4"
        acquire_smoke_lock || exit 1
        echo "start $(now_epoch)" >> "$2"
        set_reduce_transparency true
        sleep "$3"
        restore_reduce_transparency
        echo "end $(now_epoch)" >> "$2"
    ' _ "$repo" "$1" "${2:-2}" "${3:-}"
}
# 两份记录的时间段不重叠时返回 0
non_overlapping() {
    python3 - "$1" "$2" <<'PY'
import sys
spans = []
for path in sys.argv[1:]:
    marks = dict(line.split() for line in open(path))
    spans.append((float(marks["start"]), float(marks["end"])))
(a, b), (c, d) = sorted(spans)
sys.exit(0 if b <= c else 1)
PY
}

# 两次运行同时开始：用运行锁依次进行，各自恢复，结束后仍是原值（并行不加锁时会交错成开）
defaults write "$test_domain" reduceTransparency -bool false
lock_worker "$work/serial-1" &
first_job=$!
lock_worker "$work/serial-2" &
second_job=$!
wait "$first_job"
first_code=$?
wait "$second_job"
second_code=$?
expect $([[ $first_code == 0 && $second_code == 0 ]] && echo 0 || echo 1) "两次运行都拿到了运行锁"
expect $([[ $(pref) == 0 ]] && echo 0 || echo 1) "两次运行同时开始，结束后偏好仍是原来的关（实际 $(pref)）"
non_overlapping "$work/serial-1" "$work/serial-2"
expect $? "两次运行没有同时改偏好（时间段不重叠）"

# 遗留锁：上一次运行被强制结束后，两份新运行同时启动。只能有一份进入改偏好的区域，两份都正常退出后偏好仍是原值。
# 单数组用记着已退出进程号的锁文件，双数组让一个真的拿着锁的进程被 kill -9。两份对齐到同一个起跑时间，
# 并在等待中加随机延迟（WDROP_SMOKE_LOCK_JITTER），不依赖机器快慢：「先看持有者是否已退出、再删锁」那种实现
# 在这里大约一半的组会同时进入。
dead_pid() {
    sleep 60 &
    local pid=$!
    kill -9 "$pid"
    wait "$pid" 2> /dev/null
    echo "$pid"
}
stale_serial=0
stale_pref=0
stale_rounds=10
for round in $(seq 1 "$stale_rounds"); do
    defaults write "$test_domain" reduceTransparency -bool false
    rm -f "$work/stale-a" "$work/stale-b"
    if ((round % 2)); then
        : >> "$smoke_lock"
        dead_pid > "$smoke_lock.owner"
    else
        WDROP_SMOKE_PREFERENCE_DOMAIN="$test_domain" bash -c '
            source "$1/Scripts/compat-smoke-lib.sh"
            acquire_smoke_lock || exit 1
            # 持有锁的是这个 bash；等待用的 sleep 不继承锁，进程号记下来，持有者被结束后由测试收掉
            sleep 60 9>&- &
            echo $! > "$2"
            wait
        ' _ "$repo" "$work/holder-sleep.pid" > /dev/null 2>&1 &
        holder_job=$!
        for _ in $(seq 1 40); do
            [[ $(cat "$smoke_lock.owner" 2> /dev/null) == "$holder_job" ]] && break
            sleep 0.1
        done
        kill -9 "$holder_job"
        wait "$holder_job" 2> /dev/null
        kill "$(cat "$work/holder-sleep.pid" 2> /dev/null)" 2> /dev/null
    fi
    go=$(perl -MTime::HiRes=time -e 'printf "%.3f", time + 0.4')
    WDROP_SMOKE_LOCK_JITTER=1 lock_worker "$work/stale-a" 0.5 "$go" &
    job_a=$!
    WDROP_SMOKE_LOCK_JITTER=1 lock_worker "$work/stale-b" 0.5 "$go" &
    job_b=$!
    wait "$job_a"
    code_a=$?
    wait "$job_b"
    code_b=$?
    if [[ $code_a == 0 && $code_b == 0 ]] && non_overlapping "$work/stale-a" "$work/stale-b"; then
        stale_serial=$((stale_serial + 1))
    fi
    [[ $(pref) == 0 ]] && stale_pref=$((stale_pref + 1))
done
expect $((stale_serial == stale_rounds ? 0 : 1)) \
    "遗留锁（已退出的进程号或被 kill -9 的持有者）时同时启动两份：每组都依次进行（${stale_serial}/${stale_rounds}）"
expect $((stale_pref == stale_rounds ? 0 : 1)) \
    "遗留锁时两份都正常退出后偏好仍是原来的关（${stale_pref}/${stale_rounds}）"

# 不持有锁的运行调用释放，碰不到别人持有的锁：持有者还在时，第三份在 2 秒内拿不到锁
lock_worker "$work/holder" 4 &
holder_job=$!
for _ in $(seq 1 40); do
    grep -q start "$work/holder" 2> /dev/null && break
    sleep 0.1
done
WDROP_SMOKE_PREFERENCE_DOMAIN="$test_domain" bash -c '
    source "$1/Scripts/compat-smoke-lib.sh"
    release_smoke_lock
' _ "$repo"
WDROP_SMOKE_LOCK_TIMEOUT=2 WDROP_SMOKE_PREFERENCE_DOMAIN="$test_domain" bash -c '
    source "$1/Scripts/compat-smoke-lib.sh"
    acquire_smoke_lock
' _ "$repo" > /dev/null 2>&1
third_code=$?
wait "$holder_job"
expect $((third_code != 0 ? 0 : 1)) "非持有者调用释放后，持有者的锁仍在（第三份拿不到锁）"
expect $([[ $(pref) == 0 ]] && echo 0 || echo 1) "持有者结束后偏好仍是原来的关（实际 $(pref)）"

# 两次冒烟重叠运行（只跑「减少透明度」这一段）：第一次拿到运行锁之后再启动第二次，第二次必须等第一次结束；
# 两次都通过，偏好仍是原值
both_runs() {  # <结果目录>
    env -u CI WDROP_SMOKE_STAGES=transparency WDROP_SMOKE_PREFERENCE_DOMAIN="$test_domain" \
        bash "$repo/Scripts/run-compat-smoke.sh" "$tools" "$1" --allow-system-changes > "$1.log" 2>&1
}
both_runs "$work/both-1" &
run_one=$!
for _ in $(seq 1 120); do
    grep -q "拿到运行锁" "$work/both-1/summary.txt" 2> /dev/null && break
    sleep 0.5
done
expect $(grep -q "拿到运行锁" "$work/both-1/summary.txt" 2> /dev/null && echo 0 || echo 1) "第一次冒烟拿到了运行锁"
both_runs "$work/both-2" &
run_two=$!
wait "$run_one"
code_one=$?
wait "$run_two"
code_two=$?
expect $([[ $code_one == 0 && $code_two == 0 ]] && echo 0 || echo 1) "同时启动的两次冒烟都通过（${code_one}、${code_two}）"
expect $(grep -q "等它结束" "$work/both-2/summary.txt" && echo 0 || echo 1) "后启动的一次等前一次结束"
python3 - "$work/both-1/summary.txt" "$work/both-2/summary.txt" <<'PY'
import re, sys
# 第二次拿到锁的时间不早于第一次释放锁的时间（比较 epoch，跨日也不会比错）
first, second = (open(path).read() for path in sys.argv[1:])
released = re.search(r"释放运行锁（[^）]*epoch ([0-9.]+)）", first)
acquired = re.search(r"拿到运行锁（[^）]*epoch ([0-9.]+)）", second)
sys.exit(0 if released and acquired and float(acquired.group(1)) >= float(released.group(1)) else 1)
PY
expect $? "第一次结束后第二次才拿到运行锁"
if [[ $code_one != 0 || $code_two != 0 ]] || ! grep -q "等它结束" "$work/both-2/summary.txt"; then
    sed 's/^/    1: /' "$work/both-1/summary.txt"
    sed 's/^/    2: /' "$work/both-2/summary.txt"
fi
expect $([[ $(pref) == 0 ]] && echo 0 || echo 1) "两次冒烟结束后偏好仍是原来的关（实际 $(pref)）"

# 要求这项检查时（CI 或 --allow-system-changes），「减少透明度」开不了就算失败
failing_run() {  # <结果目录> [参数…]
    local dir=$1
    shift
    WDROP_SMOKE_STAGES=transparency WDROP_SMOKE_PREFERENCE_DOMAIN=/nonexistent-wdrop-compat/pref \
        bash "$repo/Scripts/run-compat-smoke.sh" "$tools" "$dir" ${@+"$@"} > "$dir.log" 2>&1
}
env -u CI bash -c "$(declare -f failing_run); repo='$repo' tools='$tools'; failing_run '$work/fail-flag' --allow-system-changes"
code=$?
expect $([[ $code != 0 ]] && grep -q "FAIL 无法开启减少透明度" "$work/fail-flag/summary.txt" && echo 0 || echo 1) \
    "带 --allow-system-changes 时开不了「减少透明度」判定失败（退出码 ${code}）"
CI=true bash -c "$(declare -f failing_run); repo='$repo' tools='$tools'; failing_run '$work/fail-ci'"
code=$?
expect $([[ $code != 0 ]] && grep -q "FAIL 无法开启减少透明度" "$work/fail-ci/summary.txt" && echo 0 || echo 1) \
    "CI 上开不了「减少透明度」判定失败（退出码 ${code}）"
env -u CI bash -c "$(declare -f failing_run); repo='$repo' tools='$tools'; failing_run '$work/fail-local'"
code=$?
expect $([[ $code == 0 ]] && grep -q "SKIP 减少透明度" "$work/fail-local/summary.txt" && echo 0 || echo 1) \
    "默认的本机模式跳过「减少透明度」（退出码 ${code}）"

# MARK: - 6. 完整运行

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
