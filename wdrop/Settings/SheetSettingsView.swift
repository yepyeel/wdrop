import Core
import KeyboardShortcuts
import SwiftUI

/// 设置 → Sheet（PRD-00 §7、PRD-01 §10）：快捷键（D-61，原来的「快捷键」页）、弹出时打开的标签、卡片尺寸、
/// 拖出和投放后的行为。快捷键立即生效，其他改动在下次弹出时生效。
struct SheetSettingsView: View {
    @AppStorage(Preferences.Key.sheetDefaultTab) private var defaultTab = "clipboard"
    @AppStorage(Preferences.Key.sheetCardSize) private var cardSize = CardSize.medium
    @AppStorage(Preferences.Key.sheetHidesAfterDrag) private var sheetHidesAfterDrag = true
    @AppStorage(Preferences.Key.sheetHidesAfterShakeDrop) private var sheetHidesAfterShakeDrop = true

    var body: some View {
        SettingsForm(.sheet) {
            SettingsSection("Keyboard Shortcuts") {
                SettingsRow("Open Sheet", icon: "menubar.dock.rectangle") {
                    KeyboardShortcuts.Recorder(for: .toggleSheet)
                }
                // SH-02：默认不设置
                SettingsRow("Open Shelf", icon: "tray") {
                    KeyboardShortcuts.Recorder(for: .toggleShelf)
                }
                SettingsRow("Open Library", icon: "archivebox") {
                    KeyboardShortcuts.Recorder(for: .toggleLibrary)
                }
            }

            SettingsSection("Behavior & Appearance") {
                // SH-09
                SettingsRow("Open to", icon: "macwindow") {
                    Picker(selection: $defaultTab) {
                        Text("Clipboard").tag("clipboard")
                        Text("Last Used Tab").tag("lastUsed")
                    } label: {
                        Text("Open to")
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                }
                // SH-26
                SettingsRow("Card size", icon: "arrow.up.left.and.arrow.down.right") {
                    CardSizePicker(selection: $cardSize)
                }
            }

            SettingsSection("When Closing") {
                SettingsToggle(
                    "Close the Sheet after dragging an item out", icon: "arrow.up.forward.square",
                    isOn: $sheetHidesAfterDrag)
                SettingsToggle(
                    "Close the Sheet after dropping, when it was opened by shaking", icon: "cursorarrow.motionlines",
                    isOn: $sheetHidesAfterShakeDrop)
            }
        }
    }
}

/// 卡片尺寸（SH-26）：三个大小不同的卡片轮廓，直接看出差别。
private struct CardSizePicker: View {
    @Binding var selection: CardSize

    var body: some View {
        HStack(spacing: 4) {
            ForEach(CardSize.allCases, id: \.self) { size in
                let isSelected = selection == size
                Button {
                    selection = size
                } label: {
                    VStack(spacing: 5) {
                        CardGlyph(size: size)
                            .foregroundStyle(isSelected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.tertiary))
                        Text(size.title)
                            .font(.system(size: 11, weight: isSelected ? .medium : .regular))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                    }
                    .frame(width: 52, height: 62, alignment: .bottom)
                    .padding(.bottom, 5)
                    .background(
                        isSelected ? Color.accentColor.opacity(0.12) : .clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Card size"))
    }
}

/// 一张卡片的轮廓：头部一条色带，下面是内容区，比例和真实卡片相近。
private struct CardGlyph: View {
    let size: CardSize

    private var width: CGFloat {
        switch size {
        case .small: 20
        case .medium: 25
        case .large: 30
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        shape
            .strokeBorder(lineWidth: 1.5)
            .overlay(alignment: .top) {
                Rectangle().frame(height: 6)
            }
            .clipShape(shape)
            .frame(width: width, height: (width * 1.15).rounded())
    }
}
