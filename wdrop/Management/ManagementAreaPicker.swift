import AppKit
import QuartzCore
import SwiftUI

/// MW-01、D-61：「内容管理 / 设置」切换。两段等分可用宽度，和下面的导航行对齐；中性色的底，
/// 选中的一段是浮起的滑块，带图标。
///
/// 滑块用 Core Animation 画：切换区域时要换掉侧边栏和内容区、重建工具栏，主线程会忙一两百毫秒。
/// SwiftUI 的动画靠主线程逐帧推进，这段时间里滑块停住，之后直接跳到终点，看起来抽一下。
/// 点击时先把滑块的动画提交给渲染服务，再切换区域，滑块在主线程忙的时候照样滑过去。
struct ManagementAreaPicker: View {
    @Binding var selection: ManagementModel.Area
    @State private var thumb = AreaPickerThumb.Handle()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let areas = ManagementModel.Area.allCases

    var body: some View {
        HStack(spacing: AreaPickerThumb.spacing) {
            ForEach(Self.areas, id: \.self) { area in
                let isSelected = selection == area
                Button {
                    guard selection != area else { return }
                    thumb.move(to: index(of: area), animated: !reduceMotion)
                    selection = area
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: area.systemImage)
                            .font(.system(size: 11, weight: .medium))
                            .accessibilityHidden(true)
                        Text(area.title)
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isSelected ? .primary : .secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 24)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(AreaPickerThumb.inset)
        .background {
            AreaPickerThumb(
                index: index(of: selection), count: Self.areas.count, handle: thumb, animates: !reduceMotion
            )
            .accessibilityHidden(true)
        }
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Navigation"))
    }

    private func index(of area: ManagementModel.Area) -> Int {
        Self.areas.firstIndex(of: area) ?? 0
    }
}

/// 区域切换中浮起的滑块（D-61）：一个不接收点击的图层，铺满整个切换，按选中的一段摆放。
private struct AreaPickerThumb: NSViewRepresentable {
    static let inset: CGFloat = 2
    static let spacing: CGFloat = 2

    let index: Int
    let count: Int
    let handle: Handle
    let animates: Bool

    /// 让点击处理直接移动滑块，不等 SwiftUI 的下一次更新。
    @MainActor final class Handle {
        fileprivate weak var view: ThumbView?

        func move(to index: Int, animated: Bool) {
            view?.move(to: index, animated: animated)
            // 立即提交给渲染服务；否则要等这一轮的界面更新做完才提交，滑块还是会停住
            CATransaction.flush()
        }
    }

    func makeNSView(context: Context) -> ThumbView {
        let view = ThumbView(index: index, count: count)
        handle.view = view
        return view
    }

    func updateNSView(_ view: ThumbView, context: Context) {
        handle.view = view
        view.count = count
        // 选中项从别处改变时（如 ⌘, 打开设置）也滑过去；点击时已经在移动，这里不再重复
        view.move(to: index, animated: animates)
    }

    final class ThumbView: NSView {
        private let thumb = CALayer()
        private var index: Int
        var count: Int {
            didSet { if count != oldValue { needsLayout = true } }
        }

        init(index: Int, count: Int) {
            self.index = index
            self.count = count
            super.init(frame: .zero)
            wantsLayer = true
            thumb.cornerRadius = 7
            thumb.cornerCurve = .continuous
            thumb.shadowColor = NSColor.black.cgColor
            thumb.shadowOpacity = 0.12
            thumb.shadowRadius = 1.5
            // 视图不翻转，y 轴朝上：负值是往下
            thumb.shadowOffset = CGSize(width: 0, height: -0.5)
            layer?.addSublayer(thumb)
            updateColor()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        // 侧边栏宽度变化时重新摆放
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            needsLayout = true
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            thumb.frame = thumbFrame
            CATransaction.commit()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            updateColor()
        }

        func move(to newIndex: Int, animated: Bool) {
            guard newIndex != index else { return }
            let start = thumb.presentation()?.position ?? thumb.position
            index = newIndex
            // 终点和动画放在同一次提交里，否则渲染服务可能先画出一帧停在终点的滑块
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            thumb.frame = thumbFrame
            if animated, bounds.width > 0 {
                // 和 SwiftUI 的 .snappy(duration: 0.2) 一样的弹簧
                let spring = CASpringAnimation(perceptualDuration: 0.2, bounce: 0.15)
                spring.keyPath = "position"
                spring.fromValue = NSValue(point: start)
                spring.toValue = NSValue(point: thumb.position)
                spring.duration = spring.settlingDuration
                // 渲染服务可能先画一帧时间早于动画开始的画面，这时保持在起点，不露出终点
                spring.fillMode = .backwards
                thumb.add(spring, forKey: "move")
            } else {
                thumb.removeAnimation(forKey: "move")
            }
            CATransaction.commit()
        }

        /// 选中的一段在视图中的位置。
        private var thumbFrame: CGRect {
            let inset = AreaPickerThumb.inset
            let spacing = AreaPickerThumb.spacing
            let segments = CGFloat(max(count, 1))
            let width = max((bounds.width - inset * 2 - spacing * (segments - 1)) / segments, 0)
            return CGRect(
                x: inset + CGFloat(index) * (width + spacing), y: inset,
                width: width, height: max(bounds.height - inset * 2, 0))
        }

        private func updateColor() {
            // 浅色为白色，深色为半透明白（D-61）
            let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            thumb.backgroundColor = (isDark ? NSColor(white: 1, alpha: 0.16) : .white).cgColor
            CATransaction.commit()
        }
    }
}

extension ManagementModel.Area {
    /// 区域切换上的符号，不和侧边栏中的导航行重复（D-61）。
    fileprivate var systemImage: String {
        switch self {
        case .content: "square.grid.2x2"
        case .settings: "slider.horizontal.3"
        }
    }
}
