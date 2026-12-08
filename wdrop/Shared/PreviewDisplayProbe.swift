#if DEBUG
    import AppKit
    import Core

    /// SH-11：仅供隔离性能检测记录真实图片视图出现；正常开发运行不安装回调。
    enum PreviewDisplayProbe {
        static var didDisplay: ((Item.ID, NSImage) -> Void)?
        static var didHandleArrow: ((Int, Item.ID?) -> Void)?
    }
#endif
