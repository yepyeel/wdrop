import AppKit
import SwiftUI

/// 设置页共用的尺寸和颜色（D-61）：浅灰的页面上放白色卡片；深色模式下卡片比页面亮一级。
enum SettingsStyle {
    /// 内容最宽 600 pt，窗口拉宽时居中。
    static let maxWidth: CGFloat = 600
    static let cardRadius: CGFloat = 12
    /// 卡片中每一行左右的留白，分隔线也按它缩进。
    static let rowInset: CGFloat = 12
    static let rowVerticalPadding: CGFloat = 9
    static let sectionSpacing: CGFloat = 22

    static let canvas = Color(light: NSColor(white: 0.96, alpha: 1), dark: NSColor(white: 0.115, alpha: 1))
    static let card = Color(light: .white, dark: NSColor(white: 0.175, alpha: 1))
    static let cardBorder = Color(light: NSColor(white: 0, alpha: 0.09), dark: NSColor(white: 1, alpha: 0.1))
}

/// 一页设置（D-61），存储空间页面也用它：顶部是页面名称和一行说明，下面是各个分组的卡片。
/// 内容居中，宽度不超过 `SettingsStyle.maxWidth`；滚动条仍在窗口的右边缘。
struct SettingsForm<Content: View>: View {
    private let page: SettingsPage
    private let content: Content
    @State private var width: CGFloat = 0
    @State private var scroll = SettingsScrollState()
    /// 标题栏的高度：页面名称滚上去后停在它的中间。
    @State private var titlebarHeight: CGFloat = 40
    /// macOS 14、15 计算滚动距离用：滚动区域顶部的安全区域。
    @State private var scrollInsetTop: CGFloat = 0
    private static var scrollSpace: String { "SettingsForm.scroll" }

    init(_ page: SettingsPage, @ViewBuilder content: () -> Content) {
        self.page = page
        self.content = content()
    }

    /// 两边至少各留 24 pt；还没量到页面宽度时先按最宽排。
    private var contentWidth: CGFloat {
        width > 0 ? max(0, min(SettingsStyle.maxWidth, width - 48)) : SettingsStyle.maxWidth
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: SettingsStyle.sectionSpacing) {
                VStack(alignment: .leading, spacing: 4) {
                    // 只占位置：看得见的页面名称浮在上面（SettingsPageTitle），滚动时缩小并移到标题栏
                    Text(page.title)
                        .font(.system(size: SettingsPageTitle.largeSize, weight: .semibold))
                        .lineLimit(1)
                        .frame(height: SettingsPageTitle.lineHeight)
                        .hidden()
                        .accessibilityHidden(true)
                    Text(page.summary)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 4)
                content
            }
            // 宽度和左边距都按整页的宽度算，不按滚动区域，换页时内容的位置不会左右跳动。
            .frame(width: contentWidth, alignment: .leading)
            .padding(.leading, max(0, (width - contentWidth) / 2))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 4)
            .padding(.bottom, 28)
            .background { OverlayScrollerStyle() }
            .modifier(
                LegacyScrollOffsetReader(space: Self.scrollSpace) { minY in
                    updateScrollOffset(scrollInsetTop - minY)
                })
        }
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: {
            width = $0
        }
        .modifier(ScrollOffsetObserver(space: Self.scrollSpace, insetTop: $scrollInsetTop, action: updateScrollOffset))
        // 滚到上面的内容渐隐，不被直接切断
        .overlay(alignment: .top) {
            LinearGradient(
                colors: [SettingsStyle.canvas, SettingsStyle.canvas.opacity(0)], startPoint: .top, endPoint: .bottom
            )
            .frame(height: 10)
            .allowsHitTesting(false)
        }
        .overlay(alignment: .topLeading) {
            SettingsPageTitle(
                title: page.title, scroll: scroll, leading: max(0, (width - contentWidth) / 2) + 4,
                titlebarHeight: titlebarHeight, fadesBeforeDocking: Self.fadesPageTitle)
        }
        // 滚动区域从标题栏下面开始（D-61）：设置页的标题栏不画底色（见 ManagementWindowController），
        // 内容不滚到窗口按钮那一行，上方只有页面的底色。
        .padding(.top, 1)
        .background(SettingsStyle.canvas)
        .onGeometryChange(for: CGFloat.self) {
            $0.safeAreaInsets.top
        } action: {
            if $0 > 0 { titlebarHeight = $0 }
        }
    }

    /// D-107：macOS 14、15 没有 `.toolbar(removing: .title)`，标题栏一直显示窗口标题（页面名称），
    /// 页面名称滚上去时一边缩小一边淡出，不停进标题栏，避免和窗口标题叠在一起。
    private static var fadesPageTitle: Bool {
        if #available(macOS 26, *), !LegacyUI.isForced { return false }
        return true
    }

    private func updateScrollOffset(_ offset: CGFloat) {
        // 名称停进标题栏之后不用再更新
        let offset = min(offset, 200)
        if offset != scroll.offset { scroll.offset = offset }
    }
}

/// 滚动了多少：macOS 26 起直接读滚动视图的几何信息。macOS 14、15 用 `LegacyScrollOffsetReader`
/// 读内容在滚动视图坐标系里的位置，这里只给滚动视图命名坐标系并记下顶部的安全区域。
private struct ScrollOffsetObserver: ViewModifier {
    let space: String
    @Binding var insetTop: CGFloat
    let action: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if #available(macOS 26, *), !LegacyUI.isForced {
            content
                .onScrollGeometryChange(for: CGFloat.self) {
                    $0.contentOffset.y + $0.contentInsets.top
                } action: { _, offset in
                    action(offset)
                }
        } else {
            content
                .coordinateSpace(.named(space))
                .onGeometryChange(for: CGFloat.self) {
                    $0.safeAreaInsets.top
                } action: {
                    insetTop = $0
                }
        }
    }
}

/// macOS 14、15：滚动内容顶边在滚动视图坐标系里的位置。静止在顶部时等于顶部的安全区域，往下滚动时减小。
private struct LegacyScrollOffsetReader: ViewModifier {
    let space: String
    let action: (CGFloat) -> Void

    func body(content: Content) -> some View {
        if #available(macOS 26, *), !LegacyUI.isForced {
            content
        } else {
            content
                .onGeometryChange(for: CGFloat.self) {
                    $0.frame(in: .named(space)).minY
                } action: {
                    action($0)
                }
        }
    }
}

/// 让所在的滚动视图使用浮在内容上的滚动条：平时不显示，滚动时才出现。接了鼠标或系统设置为始终显示时，
/// 系统默认用常显的滚动条，在设置页的浅色页面上是一条一直在的竖栏（D-61）。放在滚动内容的背景里。
private struct OverlayScrollerStyle: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Probe: NSView {
        private var observer: (any NSObjectProtocol)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
            // 系统的偏好变化时，滚动视图会被改回系统的样式
            if window != nil, observer == nil {
                observer = NotificationCenter.default.addObserver(
                    forName: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.apply() }
                }
            } else if window == nil, let observer {
                NotificationCenter.default.removeObserver(observer)
                self.observer = nil
            }
        }

        private func apply() {
            enclosingScrollView?.scrollerStyle = .overlay
        }
    }
}

/// 设置页滚动了多少。单独放在一个对象里：滚动时只有页面名称重新排版，不牵动整页的设置项。
@Observable
final class SettingsScrollState {
    var offset: CGFloat = 0
}

/// 页面名称（D-61）：在页面顶部时是大标题；往下滚动时跟着内容上移，同时缩小并靠向左边，
/// 最后停在标题栏里，位置和大小同内容管理的窗口标题。变化跟着滚动走，往回滚时原路放大。
struct SettingsPageTitle: View {
    static let largeSize: CGFloat = 22
    static let smallSize: CGFloat = 13
    static let lineHeight: CGFloat = 26
    /// 停在标题栏里时到内容区左边的距离，同系统的窗口标题。
    private static let dockedLeading: CGFloat = 12
    /// 大标题的中线到滚动区域顶部的距离：页面顶部的留白加半行。
    private static let restingCenter: CGFloat = 4 + lineHeight / 2

    let title: LocalizedStringResource
    let scroll: SettingsScrollState
    /// 大标题的左边到内容区左边的距离。
    let leading: CGFloat
    let titlebarHeight: CGFloat
    /// macOS 14、15：标题栏里已有窗口标题，滚到顶时淡出而不是停进标题栏。
    var fadesBeforeDocking = false

    var body: some View {
        // 滚动区域从标题栏下面 1 pt 开始
        let dockedCenter = -1 - titlebarHeight / 2
        let travel = Self.restingCenter - dockedCenter
        let progress = min(max(scroll.offset / travel, 0), 1)
        // 回弹时（offset 为负）跟着内容下移
        let center = max(Self.restingCenter - scroll.offset, dockedCenter)
        Text(title)
            .font(
                .system(size: Self.largeSize + (Self.smallSize - Self.largeSize) * progress, weight: .semibold)
            )
            .lineLimit(1)
            .frame(height: Self.lineHeight)
            .offset(
                x: leading + (Self.dockedLeading - leading) * progress, y: center - Self.lineHeight / 2
            )
            .opacity(fadesBeforeDocking ? 1 - progress : 1)
            .accessibilityAddTraits(.isHeader)
            .allowsHitTesting(false)
    }
}

/// 一组设置：标题、卡片和卡片下面的说明。`accessory` 放在标题的右侧，用于「添加」这类作用于整组的按钮（D-61）。
struct SettingsSection<Content: View, Accessory: View, Footer: View>: View {
    private let title: LocalizedStringResource?
    private let content: Content
    private let accessory: Accessory
    private let footer: Footer

    init(
        _ title: LocalizedStringResource? = nil, @ViewBuilder content: () -> Content,
        @ViewBuilder accessory: () -> Accessory = { EmptyView() },
        @ViewBuilder footer: () -> Footer = { EmptyView() }
    ) {
        self.title = title
        self.content = content()
        self.accessory = accessory()
        self.footer = footer()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if title != nil || Accessory.self != EmptyView.self {
                HStack(spacing: 8) {
                    if let title {
                        Text(title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader)
                    }
                    Spacer(minLength: 0)
                    accessory
                        .controlSize(.small)
                }
                .frame(minHeight: 18)
                .padding(.horizontal, 4)
            }
            SettingsCard { content }
            // 说明按条件显示时可能为空，这时不留间距
            if #available(macOS 26, *), !LegacyUI.isForced {
                Group(subviews: footer) { subviews in
                    if !subviews.isEmpty {
                        VStack(alignment: .leading, spacing: 4) { subviews }
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                    }
                }
            } else {
                _VariadicView.Tree(LegacySettingsFooter()) { footer }
            }
        }
    }
}

/// macOS 14、15 没有 `Group(subviews:)`，用 `_VariadicView` 取得子视图列表（D-107）。
/// 带下划线的接口只用在这两个系统上，它们的系统框架不会再变。
private struct LegacySettingsFooter: _VariadicView_MultiViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        if !children.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(children) { $0 }
            }
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
        }
    }
}

/// 卡片：里面的每个视图是一行，行与行之间有分隔线。没有内容时不显示。
struct SettingsCard<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        if #available(macOS 26, *), !LegacyUI.isForced {
            Group(subviews: content) { subviews in
                if !subviews.isEmpty {
                    let shape = RoundedRectangle(cornerRadius: SettingsStyle.cardRadius, style: .continuous)
                    VStack(spacing: 0) {
                        ForEach(subviews) { subview in
                            if subview.id != subviews.first?.id {
                                Divider().padding(.horizontal, SettingsStyle.rowInset)
                            }
                            subview
                                .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                                .padding(.horizontal, SettingsStyle.rowInset)
                                .padding(.vertical, SettingsStyle.rowVerticalPadding)
                        }
                    }
                    .background(SettingsStyle.card, in: shape)
                    .overlay { shape.strokeBorder(SettingsStyle.cardBorder, lineWidth: 0.5) }
                    .shadow(color: .black.opacity(0.03), radius: 2, y: 1)
                }
            }
        } else {
            _VariadicView.Tree(LegacySettingsCard()) { content }
        }
    }
}

/// macOS 14、15：同上，用 `_VariadicView` 取得每一行（D-107）。
private struct LegacySettingsCard: _VariadicView_MultiViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        if !children.isEmpty {
            let shape = RoundedRectangle(cornerRadius: SettingsStyle.cardRadius, style: .continuous)
            VStack(spacing: 0) {
                ForEach(children) { child in
                    if child.id != children.first?.id {
                        Divider().padding(.horizontal, SettingsStyle.rowInset)
                    }
                    child
                        .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                        .padding(.horizontal, SettingsStyle.rowInset)
                        .padding(.vertical, SettingsStyle.rowVerticalPadding)
                }
            }
            .background(SettingsStyle.card, in: shape)
            .overlay { shape.strokeBorder(SettingsStyle.cardBorder, lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.03), radius: 2, y: 1)
        }
    }
}

/// 设置项前面的图标块：强调色的单色符号（D-61）。
struct SettingsIcon: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(Color.accentColor)
            .frame(width: 26, height: 26)
            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// 一行设置：图标、名称和说明在左，控件在右。
struct SettingsRow<Label: View, Control: View>: View {
    private let icon: String?
    private let label: Label
    private let control: Control
    @Environment(\.isEnabled) private var isEnabled

    init(
        icon: String? = nil, @ViewBuilder label: () -> Label, @ViewBuilder control: () -> Control = { EmptyView() }
    ) {
        self.icon = icon
        self.label = label()
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 10) {
            if let icon { SettingsIcon(systemName: icon) }
            VStack(alignment: .leading, spacing: 2) { label }
                .opacity(isEnabled ? 1 : 0.5)
            Spacer(minLength: 12)
            control
        }
    }
}

extension SettingsRow where Label == SettingsRowLabel {
    init(
        _ title: LocalizedStringResource, description: LocalizedStringResource? = nil, icon: String? = nil,
        @ViewBuilder control: () -> Control = { EmptyView() }
    ) {
        self.init(title: Text(title), description: description.map { Text($0) }, icon: icon, control: control)
    }

    /// 名称或说明不是固定文字时用（如 App 的名称、带数量的说明）。
    init(
        title: Text, description: Text? = nil, icon: String? = nil,
        @ViewBuilder control: () -> Control = { EmptyView() }
    ) {
        self.init(icon: icon) {
            SettingsRowLabel(title: title, description: description)
        } control: {
            control()
        }
    }
}

/// 设置项的名称和下面的一行说明。
struct SettingsRowLabel: View {
    let title: Text
    let description: Text?

    var body: some View {
        title
            .fixedSize(horizontal: false, vertical: true)
        if let description {
            description.settingsDescription()
        }
    }
}

extension View {
    /// 设置项名称下面的说明文字。
    func settingsDescription() -> some View {
        font(.system(size: 12))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// 开关一行。
struct SettingsToggle: View {
    private let title: Text
    private let description: Text?
    private let icon: String?
    @Binding private var isOn: Bool

    init(
        _ title: LocalizedStringResource, description: LocalizedStringResource? = nil, icon: String? = nil,
        isOn: Binding<Bool>
    ) {
        self.init(title: Text(title), description: description.map { Text($0) }, icon: icon, isOn: isOn)
    }

    init(title: Text, description: Text? = nil, icon: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.description = description
        self.icon = icon
        _isOn = isOn
    }

    var body: some View {
        SettingsRow(title: title, description: description, icon: icon) {
            Toggle(isOn: $isOn) { title }
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

/// 弹出菜单一行。
struct SettingsPicker<SelectionValue: Hashable, Options: View>: View {
    private let title: Text
    private let description: Text?
    private let icon: String?
    @Binding private var selection: SelectionValue
    private let options: Options

    init(
        _ title: LocalizedStringResource, description: LocalizedStringResource? = nil, icon: String? = nil,
        selection: Binding<SelectionValue>, @ViewBuilder options: () -> Options
    ) {
        self.title = Text(title)
        self.description = description.map { Text($0) }
        self.icon = icon
        _selection = selection
        self.options = options()
    }

    var body: some View {
        SettingsRow(title: title, description: description, icon: icon) {
            Picker(selection: $selection) {
                options
            } label: {
                title
            }
            .labelsHidden()
            .fixedSize()
        }
    }
}

/// 状态标记：带颜色的符号和文字，如「已允许」。
struct SettingsStatusBadge: View {
    let title: LocalizedStringResource
    let systemImage: String
    let color: Color

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            Text(title)
        }
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(color.opacity(0.12), in: Capsule())
    }
}

/// U-08：空列表的柔和单行占位，避免卡片消失导致标题下方视觉断层。
struct SettingsEmptyRow: View {
    let title: LocalizedStringResource

    init(_ title: LocalizedStringResource) {
        self.title = title
    }

    var body: some View {
        Text(title)
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 2)
    }
}

/// U-08：AI 设置因缺少前置配置跨页跳转时的顶部引导横幅，完成后一键返回原页。
struct SettingsRedirectBanner: View {
    let redirect: ManagementModel.SettingsRedirect
    let onReturn: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.accentColor)
            Text(redirect.message)
                .font(.system(size: 12.5))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button("Back to \(redirect.origin.title)", action: onReturn)
                .controlSize(.small)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .hoverHighlight(in: Circle())
            .accessibilityLabel(Text("Close"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            Color.accentColor.opacity(0.10),
            in: RoundedRectangle(cornerRadius: SettingsStyle.cardRadius, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: SettingsStyle.cardRadius, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.28), lineWidth: 0.5)
        }
    }
}

/// 可以展开的一行：标题整行可点，展开的内容仍是卡片中独立的行。
struct SettingsDisclosure<Content: View>: View {
    private let title: LocalizedStringResource
    private let content: Content
    @State private var isExpanded = false

    init(_ title: LocalizedStringResource, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        Group {
            Button {
                withAnimation { isExpanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                    Text(title)
                    Spacer()
                }
                .frame(minHeight: 22)
                .padding(.horizontal, SettingsStyle.rowInset)
                .padding(.vertical, SettingsStyle.rowVerticalPadding)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            // 按钮延伸到卡片的留白中，整行都能点，行高和对齐不变。
            .padding(.horizontal, -SettingsStyle.rowInset)
            .padding(.vertical, -SettingsStyle.rowVerticalPadding)
            .accessibilityValue(Text(isExpanded ? "Expanded" : "Collapsed"))

            if isExpanded { content }
        }
    }
}
