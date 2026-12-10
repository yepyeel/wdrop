# 由 Scripts 里直接用 swiftc 编译测试的脚本 source，不单独运行。调用前要设好 repo_root。
# 构建 wdropkit（Debug），并设置：
#   products       同时放着各模块 .swiftmodule 和 libwdropkit.a 的目录，用于 -I 和 -L
#   sqlite_module  GRDB 的 SQLite module map
#
# 不同版本的 SwiftPM 产物布局不同，所以不能写死目录：
#   Swift 6.4 起默认用 swiftbuild，模块和 libwdropkit.a 都在 .build/out/Products/Debug。
#   更早的版本（CI 的 Xcode 26.6 是 Swift 6.3）默认用 native，模块在 <产物目录>/Modules，
#   也不生成 libwdropkit.a，这里用各模块的目标文件合成一份。
# 要在新版本上检查旧布局，设置 WDROPKIT_BUILD_SYSTEM=native。
wdropkit_build=(swift build --package-path "$repo_root/Packages/wdropkit")
if [[ -n "${WDROPKIT_BUILD_SYSTEM:-}" ]]; then
    wdropkit_build+=(--build-system "$WDROPKIT_BUILD_SYSTEM")
fi
"${wdropkit_build[@]}" --quiet
products="$("${wdropkit_build[@]}" --show-bin-path)"
sqlite_module="$repo_root/Packages/wdropkit/.build/checkouts/GRDB.swift/Sources/GRDBSQLite/module.modulemap"

if [[ ! -f "$products/libwdropkit.a" ]]; then
    wdropkit_objects=()
    for module in Agent AgentProtocol Capture Classification Core Extraction GRDB Search Storage; do
        while IFS= read -r object; do
            wdropkit_objects+=("$object")
        done < <(find "$products/$module.build" -name '*.o')
    done
    products="$products/Modules"
    xcrun libtool -static -no_warning_for_no_symbols -o "$products/libwdropkit.a" "${wdropkit_objects[@]}"
fi
