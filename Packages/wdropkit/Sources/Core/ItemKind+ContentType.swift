import UniformTypeIdentifiers

extension ItemKind {
    /// 文件按系统文件类型判定类型（PRD-00 §8.3）。不属于其他类型的文件为 `file`。
    public init(fileType: UTType) {
        // 文件夹之前先判断应用：应用包也是文件夹
        let rules: [(UTType, ItemKind)] = [
            (.applicationBundle, .app),
            (.folder, .folder),
            (.pdf, .pdf),
            (.image, .image),
            (.movie, .video),
            (.audio, .audio),
            (.spreadsheet, .spreadsheet),
            (.commaSeparatedText, .spreadsheet),
            (.presentation, .presentation),
            (.sourceCode, .code),
            (.script, .code),
            (.json, .code),
            (.xml, .code),
            (.yaml, .code),
            (.diskImage, .installer),
            (.installerPackage, .installer),
            (.archive, .archive),
            (.rtf, .document),
            (.rtfd, .document),
            (.flatRTFD, .document),
            (.html, .document),
            (.text, .document),
            (.content, .document),
        ]
        self = rules.first { fileType.conforms(to: $0.0) }?.1 ?? .file
    }
}

extension UTType {
    /// macOS 安装包（`.pkg`）。系统没有提供对应的常量。
    static let installerPackage = UTType("com.apple.installer-package-archive") ?? .archive
}
