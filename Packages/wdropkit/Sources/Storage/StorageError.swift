import Foundation

/// 内容库操作失败的原因（PRD-02 §9、§12）。界面文字由 App 层翻译。
public enum StorageError: Error, Equatable, Sendable {
    /// 数据库打开失败，不能把文件交给没有持久记录的库。
    case databaseUnavailable
    /// 文件不存在或已被删除。
    case notFound
    /// 没有读取权限（PRD-02 §12）。
    case notReadable
    /// 文件在系统受保护的位置（`/System`、`/Library`、`/usr` 等），不能剪切（PRD-02 §9）。
    case protectedLocation
    /// 文件在 wdrop 自己的数据目录中。
    case insideLibrary
    /// 对原文件所在的目录没有写权限，剪切后无法移除原文件。
    case parentNotWritable
    /// 目标磁盘的空间不够（PRD-02 §12）。
    case notEnoughSpace(needed: Int64, available: Int64)
    /// 跨磁盘剪切时，复制后的内容和原文件不一致（PRD-02 §9 第 3 步）。
    case verificationFailed
    /// 放回原处时，原来的磁盘没有连接（PRD-02 §9）。
    case destinationUnavailable
}
