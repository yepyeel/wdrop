import Core
import SwiftUI

/// SH-26：卡片尺寸，默认中。Sheet 的高度随卡片的高度变化（PRD-01 §3）；管理窗口的网格也用它。
enum CardSize: String, CaseIterable {
    case small, medium, large

    /// 设置中的选择。
    static var current: CardSize {
        UserDefaults.standard.string(forKey: Preferences.Key.sheetCardSize).flatMap(Self.init) ?? .medium
    }

    var size: CGSize {
        switch self {
        case .small: CGSize(width: 164, height: 188)
        case .medium: CGSize(width: 196, height: 224)
        case .large: CGSize(width: 236, height: 270)
        }
    }

    /// Sheet 的高度：卡片加上顶部栏和四周的边距（中号卡片时约 300 pt，PRD-01 §3）。
    var sheetHeight: CGFloat { size.height + 76 }

    /// 文字预览最多显示几行，正好填满预览区。
    var textLineLimit: Int {
        switch self {
        case .small: 5
        case .medium: 7
        case .large: 9
        }
    }

    /// 文件预览中缩略图的边长。
    var thumbnailSize: CGFloat {
        switch self {
        case .small: 64
        case .medium: 84
        case .large: 108
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .small: LocalizedStringResource("cardSize.small", defaultValue: "Small")
        case .medium: LocalizedStringResource("cardSize.medium", defaultValue: "Medium")
        case .large: LocalizedStringResource("cardSize.large", defaultValue: "Large")
        }
    }
}

extension EnvironmentValues {
    /// 卡片按这个尺寸布局（SH-26）。
    @Entry var cardSize = CardSize.medium
}
