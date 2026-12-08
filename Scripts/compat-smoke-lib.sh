# shellcheck shell=bash
# Issue #3 兼容性冒烟的公共函数，由 Scripts/run-compat-smoke.sh 和 Scripts/test-compat-smoke.sh 引用。
#
# 隔离：每次运行把调试版 App 复制一份，改成本次专用的 Bundle ID 和数据目录（D-69），去掉 Finder 服务后重新临时签名。
# 偏好设置、数据库和调试命令的通知名都随之独立，不会发给日常的开发版、测试版或正式版；进程只按本次副本的路径判断和结束。
# 同一用户同时只运行一次（acquire_smoke_lock）。改动的系统偏好（减少透明度）在正常结束、失败或中断时恢复原值。
# 真实剪贴板无法无损恢复（多种格式、图片、隐私标记，以及期间用户新复制的内容），只在 CI 的一次性机器上写。

smoke_failures=0
smoke_summary=/dev/null
smoke_results=""
smoke_tools=""
smoke_temp="$(getconf DARWIN_USER_TEMP_DIR)"
# 只给自测替换：用一个临时偏好域代替系统的辅助功能偏好
smoke_preference_domain="${WDROP_SMOKE_PREFERENCE_DOMAIN:-com.apple.universalaccess}"
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

app=""
app_pid=""
app_bundle_id=""
app_data=""

note() { echo "$*" | tee -a "$smoke_summary"; }
pass() { note "PASS $*"; }
failed() {
    note "FAIL $*"
    smoke_failures=$((smoke_failures + 1))
}

# MARK: - 隔离的 App 副本

# prepare_app <wdrop-dev.zip> <目录>：解压并改成本次专用的身份。设置 app、app_bundle_id、app_data。
prepare_app() {
    local zip=$1 dir=$2 run_id
    run_id="r$(date +%s)$$${RANDOM}"
    mkdir -p "$dir"
    # 用物理路径：系统启动进程时用的是解析后的真实路径（/private/var/…），按路径找进程时要一致
    dir="$(cd "$dir" && pwd -P)"
    ditto -x -k "$zip" "$dir" || return 1
    app="$dir/wdrop-dev.app"
    app_bundle_id="com.yepyeel.wdrop.compat-smoke.$run_id"
    app_data="$HOME/Library/Application Support/wdrop-compat-smoke-$run_id"
    local plist="$app/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $app_bundle_id" \
        -c "Set :WdropDataDirectory wdrop-compat-smoke-$run_id" "$plist" || return 1
    # Finder 服务按产品名注册端口，副本不注册，免得和开发版的服务混在一起
    /usr/libexec/PlistBuddy -c "Delete :NSServices" "$plist" 2> /dev/null || true
    xattr -cr "$app"
    codesign --force --deep --sign - "$app" > /dev/null 2>&1 || return 1
}

# 本次副本的进程号（按完整路径匹配，不看进程名）
app_pids() {
    [[ -n $app ]] || return 0
    pgrep -f -- "$app/Contents/MacOS/wdrop-dev" || true
}

# 本机正在运行的其他 wdrop（正式版、测试版、开发版和别的副本），每行「进程号 命令」
other_instances() {
    ps -axo pid=,args= | awk -v ours="${app:-/nonexistent}/Contents/MacOS/" '
        index($0, ours) == 0 && $0 ~ /\/Contents\/MacOS\/wdrop(-dev|-beta)?( |$)/ { print }'
}

# launch_app [参数…]：用 LaunchServices 启动本次副本，确认是这个路径的进程起来并且活着。设置 app_pid。
launch_app() {
    app_pid=""
    # ${@+"$@"}：macOS 自带的 bash 3.2 在 set -u 下展开空的 "$@" 会报错
    if ! open -n "$app" --args ${@+"$@"} 2> "${smoke_results:-/tmp}/open.log"; then
        failed "open 没能启动 App：$(head -1 "${smoke_results:-/tmp}/open.log")"
        return 1
    fi
    local _
    for _ in $(seq 1 50); do
        app_pid=$(app_pids | head -1)
        [[ -n $app_pid ]] && break
        sleep 0.2
    done
    if [[ -z $app_pid ]]; then
        failed "App 没有启动（${app}）"
        return 1
    fi
    sleep 4
    if ! kill -0 "$app_pid" 2> /dev/null; then
        failed "App 启动后退出（进程 ${app_pid}）"
        return 1
    fi
    pass "App 启动（进程 ${app_pid}）"
}

# 只结束本次副本的进程
stop_app() {
    local pid _
    for pid in $(app_pids); do kill "$pid" 2> /dev/null; done
    for _ in $(seq 1 25); do
        [[ -z $(app_pids) ]] && break
        sleep 0.2
    done
    for pid in $(app_pids); do kill -9 "$pid" 2> /dev/null; done
    app_pid=""
}

app_alive() { [[ -n $app_pid ]] && kill -0 "$app_pid" 2> /dev/null; }

# send <调试命令> [等待秒数]：只发给本次副本（通知名带本次的 Bundle ID）
send() {
    "$smoke_tools/debug-command" --bundle-id "$app_bundle_id" "$1"
    sleep "${2:-0.8}"
}

# MARK: - 窗口

# 本次副本对某个身份的窗口回执（JSON 和 PNG 去掉扩展名的路径）。文件名带本次的 Bundle ID，
# 同一用户同时运行的副本互不读到对方的回执。
window_base() { echo "${smoke_temp}wdrop-window-${app_bundle_id}-$1"; }

# 让 App 写出这个身份的窗口信息。只接受本次副本写的、内容里 Bundle ID 也对得上的回执，成功时返回 0。
window_info() {
    local role=$1 base _
    base=$(window_base "$role")
    rm -f "$base.json" "$base.png"
    "$smoke_tools/debug-command" --bundle-id "$app_bundle_id" "window.$role"
    for _ in $(seq 1 25); do
        if [[ -s $base.json ]]; then
            [[ $(window_field "$role" bundleID) == "$app_bundle_id" ]] && return 0
            return 1
        fi
        sleep 0.2
    done
    return 1
}

window_field() { plutil -extract "$2" raw "$(window_base "$1").json" 2> /dev/null; }

window_visible() { window_info "$1" && [[ $(window_field "$1" visible) == true ]]; }

# require_window <身份> <截图名> [状态的正则] [标题的正则]
# 窗口必须找到、可见并截到图；给了正则时状态和标题也要匹配。不符合时计为失败，不会改截别的窗口。
# 窗口可能稍后才出现（如授权引导要等系统设置打开）：最多等 window_timeout 秒（默认 5）让它变为可见。
require_window() {
    local role=$1 name=$2 detail=${3:-} title=${4:-}
    local base deadline=$((SECONDS + ${window_timeout:-5}))
    base=$(window_base "$role")
    while :; do
        if ! window_info "$role"; then
            failed "${name}：App 没有回应 $role 窗口检查"
            return 1
        fi
        [[ $(window_field "$role" visible) == true || $SECONDS -ge $deadline ]] && break
        sleep 0.5
    done
    [[ -n $smoke_results ]] && cp "$base.json" "$smoke_results/screens/$name.json"
    [[ -n $smoke_results && -s $base.png ]] && cp "$base.png" "$smoke_results/screens/$name.png"
    local found visible captured actual_detail actual_title
    found=$(window_field "$role" found)
    visible=$(window_field "$role" visible)
    captured=$(window_field "$role" captured)
    actual_detail=$(window_field "$role" detail)
    actual_title=$(window_field "$role" title)
    if [[ $found != true ]]; then
        failed "${name}：没有 $role 窗口"
        return 1
    fi
    if [[ $visible != true || $captured != true || ! -s $base.png ]]; then
        failed "${name}：$role 窗口不可见或截不到（visible=$visible captured=${captured}）"
        return 1
    fi
    if [[ -n $detail && ! $actual_detail =~ $detail ]]; then
        failed "${name}：$role 窗口的状态是「${actual_detail}」，应匹配 $detail"
        return 1
    fi
    if [[ -n $title && ! $actual_title =~ $title ]]; then
        failed "${name}：$role 窗口的标题是「${actual_title}」，应匹配 $title"
        return 1
    fi
    pass "${name}：$role 窗口${actual_title:+「${actual_title}」}${actual_detail:+（${actual_detail}）}"
}

# MARK: - wdrop-mcp

# check_helper <路径>：要有执行权限，空输入时正常退出（退出码 0）
check_helper() {
    local helper=$1 log="${smoke_results:-/tmp}/wdrop-mcp.log" code
    if [[ ! -f $helper ]]; then
        failed "wdrop-mcp 不存在：$helper"
        return 1
    fi
    if [[ ! -x $helper ]]; then
        failed "wdrop-mcp 没有执行权限（$(stat -f %Lp "$helper")）"
        return 1
    fi
    "$helper" < /dev/null > "$log" 2>&1
    code=$?
    if ((code != 0)); then
        failed "wdrop-mcp 空输入时退出码是 ${code}，应为 0：$(head -1 "$log")"
        return 1
    fi
    pass "wdrop-mcp 可以执行，空输入时退出码 0"
}

# MARK: - 同一用户只运行一次

# 系统偏好、剪贴板和屏幕焦点是同一用户共享的：同一时间只允许一次冒烟运行，后来的一次等前一次结束。
# 用系统的文件锁（flock）：锁属于本次运行打开的文件描述符 9，进程退出时（包括被强制结束）由系统释放，
# 不会留下需要删除才能接管的遗留锁；释放时只关闭自己的描述符，碰不到别的运行持有的锁。
# 锁文件本身从不删除。持有者的进程号另写在 .owner 里，只用于提示。
smoke_lock="${smoke_temp}wdrop-compat-smoke.flock"
smoke_lock_owned=0

# 带小数的 Unix 时间，用来比较两次运行拿锁、放锁的先后（跨日也不会比错）
now_epoch() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }

# 对描述符 9 试一次排他锁，拿到返回 0。锁记在描述符 9 指向的打开文件上，perl 退出后仍由本 shell 持有
try_smoke_lock() {
    perl -e 'use Fcntl qw(:flock); open(my $fh, ">&=", 9) or exit 2; exit(flock($fh, LOCK_EX | LOCK_NB) ? 0 : 1)'
}

# acquire_smoke_lock [进程号]：拿到锁时返回 0；最多等 WDROP_SMOKE_LOCK_TIMEOUT 秒（默认 1200）
acquire_smoke_lock() {
    local owner=${1:-$$} deadline=$((SECONDS + ${WDROP_SMOKE_LOCK_TIMEOUT:-1200})) holder waited=0
    ((smoke_lock_owned)) && return 0
    if ! exec 9>> "$smoke_lock"; then
        failed "打不开运行锁文件：$smoke_lock"
        return 1
    fi
    while ! try_smoke_lock; do
        holder=$(cat "$smoke_lock.owner" 2> /dev/null)
        # 只给自测用：在等待中加随机延迟，放大并发时的先后差异，检查互斥不依赖时机
        [[ -n ${WDROP_SMOKE_LOCK_JITTER:-} ]] && sleep "0.$((RANDOM % 3))"
        if ((SECONDS >= deadline)); then
            exec 9>&-
            failed "等另一次冒烟运行（进程 ${holder:-?}）结束超时"
            return 1
        fi
        ((waited)) || note "另一次冒烟运行（进程 ${holder:-?}）还没结束，等它结束"
        waited=1
        sleep 0.5
    done
    echo "$owner" > "$smoke_lock.owner"
    smoke_lock_owned=1
    note "拿到运行锁（进程 ${owner}，$(date '+%F %T')，epoch $(now_epoch)）"
}

# 只关闭自己的描述符；没拿到锁时什么都不做
release_smoke_lock() {
    ((smoke_lock_owned)) || return 0
    note "释放运行锁（$(date '+%F %T')，epoch $(now_epoch)）"
    smoke_lock_owned=0
    exec 9>&-
}

# MARK: - 系统偏好

saved_transparency=""

# 记下「减少透明度」原来的值（unset 表示原来没有设置），只记第一次
save_reduce_transparency() {
    [[ -n $saved_transparency ]] && return 0
    saved_transparency=$(defaults read "$smoke_preference_domain" reduceTransparency 2> /dev/null) || saved_transparency=unset
}

set_reduce_transparency() {
    save_reduce_transparency
    defaults write "$smoke_preference_domain" reduceTransparency -bool "$1"
}

restore_reduce_transparency() {
    [[ -n $saved_transparency ]] || return 0
    if [[ $saved_transparency == unset ]]; then
        defaults delete "$smoke_preference_domain" reduceTransparency 2> /dev/null || true
    elif [[ $saved_transparency == 1 ]]; then
        defaults write "$smoke_preference_domain" reduceTransparency -bool true
    else
        defaults write "$smoke_preference_domain" reduceTransparency -bool false
    fi
    saved_transparency=""
}

# MARK: - 清理

# 结束本次副本，恢复偏好，删掉副本的偏好设置、数据目录和 LaunchServices 登记，最后释放运行锁。可以重复调用。
smoke_cleanup() {
    stop_app
    restore_reduce_transparency
    if [[ -n $app_bundle_id ]]; then
        defaults delete "$app_bundle_id" > /dev/null 2>&1 || true
        rm -f "$HOME/Library/Preferences/$app_bundle_id.plist"
    fi
    case $app_data in
        "$HOME/Library/Application Support/wdrop-compat-smoke-"?*) rm -rf "$app_data" ;;
    esac
    if [[ -n $app && -d $app ]]; then
        "$lsregister" -u "$app" > /dev/null 2>&1 || true
    fi
    release_smoke_lock
}
