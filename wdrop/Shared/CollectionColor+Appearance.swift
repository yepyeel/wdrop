import AppKit
import Core
import SwiftUI

// 集合颜色的具体色值和名称（D-87）。

extension CollectionColor {
    /// 白色文字在这些颜色上的对比度都不低于 4.5:1，所以色块在浅色和深色模式下用同一个颜色。
    var nsColor: NSColor {
        let rgb: Int =
            switch self {
            case .red: 0xC93C37
            case .orange: 0xB85A00
            case .amber: 0x8F6D00
            case .green: 0x2B7D4F
            case .teal: 0x0E7C86
            case .blue: 0x2B6CD4
            case .indigo: 0x4F52C9
            case .purple: 0x8445B5
            case .pink: 0xC2357A
            case .gray: 0x66666B
            }
        return NSColor(
            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }

    var color: Color { Color(nsColor: nsColor) }

    var title: LocalizedStringResource {
        switch self {
        case .red: LocalizedStringResource("collection.color.red", defaultValue: "Red")
        case .orange: LocalizedStringResource("collection.color.orange", defaultValue: "Orange")
        case .amber: LocalizedStringResource("collection.color.amber", defaultValue: "Amber")
        case .green: LocalizedStringResource("collection.color.green", defaultValue: "Green")
        case .teal: LocalizedStringResource("collection.color.teal", defaultValue: "Teal")
        case .blue: LocalizedStringResource("collection.color.blue", defaultValue: "Blue")
        case .indigo: LocalizedStringResource("collection.color.indigo", defaultValue: "Indigo")
        case .purple: LocalizedStringResource("collection.color.purple", defaultValue: "Purple")
        case .pink: LocalizedStringResource("collection.color.pink", defaultValue: "Pink")
        case .gray: LocalizedStringResource("collection.color.gray", defaultValue: "Gray")
        }
    }

    /// 菜单中的色点。菜单会把 SwiftUI 的符号当成模板图像着色，所以画成不是模板的图片。
    var menuImage: NSImage {
        let image = NSImage(size: NSSize(width: 12, height: 12), flipped: false) { rect in
            nsColor.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 1, dy: 1)).fill()
            return true
        }
        image.isTemplate = false
        return image
    }
}

/// 选择集合的颜色（D-87）：一排色点，选中的带白色对勾。
struct CollectionColorPicker: View {
    @Binding var selection: CollectionColor

    var body: some View {
        // 十个色点铺满名称卡片的宽度（300 pt）
        HStack(spacing: 11) {
            ForEach(CollectionColor.allCases, id: \.self) { color in
                Button {
                    selection = color
                } label: {
                    Circle()
                        .fill(color.color)
                        .frame(width: 20, height: 20)
                        .overlay {
                            if color == selection {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                        }
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(Text(color.title))
                .accessibilityLabel(Text(color.title))
                .accessibilityAddTraits(color == selection ? .isSelected : [])
            }
        }
    }
}
