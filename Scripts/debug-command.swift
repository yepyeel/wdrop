// 向正在运行的调试版 wdrop 发送调试命令（见 wdrop/App/DebugCommands.swift）。
// 用法：swift Scripts/debug-command.swift toggleSheet

import Foundation

let arguments = Array(CommandLine.arguments.dropFirst())
let prefix: String
let command: String
switch arguments.count {
case 1:
    prefix = "com.yepyeel.wdrop.debug."
    command = arguments[0]
case 3 where arguments[0] == "--bundle-id":
    prefix =
        arguments[1] == "com.yepyeel.wdrop.dev" ? "com.yepyeel.wdrop.debug." : arguments[1] + ".debug."
    command = arguments[2]
default:
    print("用法：swift Scripts/debug-command.swift [--bundle-id <测试 App ID>] <命令>，例如 toggleSheet")
    exit(1)
}

DistributedNotificationCenter.default().postNotificationName(
    Notification.Name(prefix + command),
    object: nil,
    userInfo: nil,
    deliverImmediately: true
)
