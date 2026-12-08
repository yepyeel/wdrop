#if DEBUG
    import AppKit
    import Capture
    import OSLog
    import UniformTypeIdentifiers

    /// 仅调试版，技术验证 V-3 用：监听剪贴板，变化时分步读取，记录每一步的耗时和系统的访问设置，
    /// 用来确认哪一步会触发系统的剪贴板访问提示（CB-14）。只记录类型和长度，不记录剪贴板内容。
    final class ClipboardProbe {
        private let monitor = PasteboardMonitor()
        private let logger = Logger(subsystem: AppInfo.bundleIdentifier, category: "ClipboardProbe")

        init() {
            monitor.onChange = { [weak self] changeCount in
                Task {
                    await self?.inspect(changeCount: changeCount)
                }
            }
        }

        func start() {
            let pasteboard = NSPasteboard.general
            logger.notice(
                """
                probe start: accessBehavior=\(Self.describe(pasteboard.accessBehavior), privacy: .public) \
                changeCount=\(pasteboard.changeCount)
                """
            )
            monitor.start()
        }

        func stop() {
            monitor.stop()
            logger.notice("probe stop")
        }

        private func inspect(changeCount: Int) async {
            let pasteboard = NSPasteboard.general
            let source = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "-"
            logger.notice(
                """
                change \(changeCount): source=\(source, privacy: .public) \
                accessBehavior=\(Self.describe(pasteboard.accessBehavior), privacy: .public)
                """
            )

            var start = ContinuousClock.now
            let contentType = await Self.result {
                try await PasteboardDetection.contentType(of: pasteboard)?.identifier ?? "nil"
            }
            logger.notice(
                """
                  1 detectMetadata: contentType=\(contentType, privacy: .public) \
                elapsed=\(Self.elapsed(since: start), privacy: .public)
                """
            )

            start = .now
            let isURL = await Self.result { String(try await PasteboardDetection.isProbableWebURL(pasteboard)) }
            logger.notice(
                """
                  2 detectPatterns: probableWebURL=\(isURL, privacy: .public) \
                elapsed=\(Self.elapsed(since: start), privacy: .public)
                """
            )

            start = .now
            let types = pasteboard.types?.map(\.rawValue) ?? []
            logger.notice(
                """
                  3 types: \(types.joined(separator: ", "), privacy: .public) \
                elapsed=\(Self.elapsed(since: start), privacy: .public)
                """
            )

            start = .now
            let string = pasteboard.string(forType: .string)
            logger.notice(
                """
                  4 readString: length=\(string.map { String($0.count) } ?? "nil", privacy: .public) \
                elapsed=\(Self.elapsed(since: start), privacy: .public) \
                accessBehaviorAfter=\(Self.describe(pasteboard.accessBehavior), privacy: .public)
                """
            )
        }

        /// 出错时返回错误信息，方便写进日志。
        private static func result(_ body: () async throws -> String) async -> String {
            do {
                return try await body()
            } catch {
                return "error: \(error.localizedDescription)"
            }
        }

        private static func elapsed(since start: ContinuousClock.Instant) -> String {
            (ContinuousClock.now - start).formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1)))
        }

        private static func describe(_ behavior: NSPasteboard.AccessBehavior) -> String {
            switch behavior {
            case .default: "default"
            case .ask: "ask"
            case .alwaysAllow: "alwaysAllow"
            case .alwaysDeny: "alwaysDeny"
            @unknown default: "unknown(\(behavior.rawValue))"
            }
        }
    }
#endif
