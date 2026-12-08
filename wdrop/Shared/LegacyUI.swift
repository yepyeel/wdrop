import AppKit
import SwiftUI

/// D-107：macOS 26 起的界面（Liquid Glass、窗口拖动手势、新版工具栏）与 macOS 14、15 替代实现的分界。
///
/// 各处统一写成 `if #available(macOS 26, *), !LegacyUI.isForced { 现有代码 } else { 替代实现 }`：
/// 26 及以上的代码不变，14 和 15 共用一套替代实现。
enum LegacyUI {
    /// 仅调试版：在开发机上强制走替代实现，检查 macOS 14、15 的外观。重新启动后生效：
    /// `defaults write com.yepyeel.wdrop.dev debug.forcesLegacyUI -bool YES`
    static let isForced: Bool = {
        #if DEBUG
            UserDefaults.standard.bool(forKey: "debug.forcesLegacyUI")
        #else
            false
        #endif
    }()
}

// MARK: - 材质

extension View {
    /// macOS 26 起是原生 Liquid Glass；更早的系统用随外观变化的系统模糊材质，按 `shape` 裁切。
    ///
    /// - Parameter blending: 浮在其他 App 上方的面板混合窗口后方的内容；
    ///   查看窗口里的胶囊浮在图片上，混合窗口内的内容。
    func glassSurface<S: Shape>(
        in shape: S, blending: NSVisualEffectView.BlendingMode = .behindWindow
    ) -> some View {
        modifier(GlassSurface(shape: shape, blending: blending))
    }
}

private struct GlassSurface<S: Shape>: ViewModifier {
    let shape: S
    let blending: NSVisualEffectView.BlendingMode

    func body(content: Content) -> some View {
        if #available(macOS 26, *), !LegacyUI.isForced {
            content.glassEffect(.regular, in: shape)
        } else {
            content.background { LegacyMaterial(shape: shape, blending: blending) }
        }
    }
}

/// `NSVisualEffectView` 的 SwiftUI 包装。用 `maskImage` 按形状裁切：混合窗口后方内容的材质由窗口服务绘制，
/// 图层的圆角和 SwiftUI 的 `clipShape` 都裁不掉，圆角外会留下方形的模糊残边。
struct LegacyMaterial<S: Shape>: NSViewRepresentable {
    let shape: S
    var blending: NSVisualEffectView.BlendingMode = .behindWindow

    func makeNSView(context: Context) -> MaskedVisualEffectView {
        let view = MaskedVisualEffectView()
        view.material = .popover
        // 这些面板不会激活 wdrop，材质固定为活跃状态，否则会显示成失活的灰色。
        view.state = .active
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: MaskedVisualEffectView, context: Context) {
        view.blendingMode = blending
        view.path = { [shape] rect in shape.path(in: rect).cgPath }
    }
}

final class MaskedVisualEffectView: NSVisualEffectView {
    var path: ((CGRect) -> CGPath)? {
        didSet { updateMask() }
    }
    private var maskedSize: CGSize?

    override func layout() {
        super.layout()
        if maskedSize != bounds.size { updateMask() }
    }

    /// 只是背景：鼠标事件交给上层的 SwiftUI 内容，不拦截点击。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func updateMask() {
        let size = bounds.size
        maskedSize = size
        guard let path, size.width > 0, size.height > 0 else {
            maskImage = nil
            return
        }
        let outline = path(CGRect(origin: .zero, size: size))
        // 用绘制闭包生成遮罩，按屏幕的缩放比例绘制，边缘清晰。SwiftUI 的坐标原点在左上角。
        maskImage = NSImage(size: size, flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.addPath(outline)
            context.setFillColor(.black)
            context.fillPath()
            return true
        }
    }
}

/// 「用默认 App 打开」这类浮在材质上的按钮：macOS 26 的可交互玻璃在悬停和按下时有反馈，
/// 更早的系统用材质胶囊叠一层高亮。
struct LegacyGlassButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        LegacyGlassButton(configuration: configuration)
    }

    private struct LegacyGlassButton: View {
        let configuration: ButtonStyleConfiguration
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .background {
                    Capsule().fill(Color.primary.opacity(highlight))
                }
                .background { LegacyMaterial(shape: Capsule(), blending: .withinWindow) }
                .overlay { Capsule().strokeBorder(.separator, lineWidth: 0.5) }
                .opacity(isEnabled ? 1 : 0.5)
                .onHover { isHovered = $0 }
                .animation(.easeOut(duration: 0.12), value: isHovered)
        }

        private var highlight: Double {
            guard isEnabled else { return 0 }
            if configuration.isPressed { return 0.16 }
            return isHovered ? 0.08 : 0
        }
    }
}

// MARK: - 拖动窗口

extension View {
    /// 按住卡片的空白处拖动窗口，按钮和输入框仍然响应点击；wdrop 不在前台时第一次按下就能拖动。
    ///
    /// macOS 26 起用 `WindowDragGesture`，由 `shape` 决定空白处的范围。更早的系统在内容后面放一个 AppKit 视图，
    /// 只在 `shape` 之内接收按下，交给 `performDrag(with:)`；圆角外不会拖动窗口。
    /// 不用 `isMovableByWindowBackground`：SwiftUI 按钮没有自己的 AppKit 视图，点按钮也会被当成拖动窗口。
    func windowDraggable<S: Shape>(in shape: S) -> some View {
        modifier(WindowDraggable(shape: shape, coversContent: false))
    }

    /// 用于只有文字和图标、没有可点击控件的区域（如查看窗口的标题胶囊）：`shape` 之内整块都可以拖动。
    /// macOS 26 起沿用不设 `contentShape` 的 `WindowDragGesture`。
    func windowDraggable<S: Shape>(over shape: S) -> some View {
        modifier(WindowDraggable(shape: shape, coversContent: true))
    }
}

private struct WindowDraggable<S: Shape>: ViewModifier {
    let shape: S
    let coversContent: Bool

    func body(content: Content) -> some View {
        if #available(macOS 26, *), !LegacyUI.isForced {
            if coversContent {
                content
                    .gesture(WindowDragGesture())
                    .allowsWindowActivationEvents(true)
            } else {
                content
                    .contentShape(shape)
                    .gesture(WindowDragGesture())
                    .allowsWindowActivationEvents(true)
            }
        } else if coversContent {
            content.overlay { WindowDragArea(shape: shape) }
        } else {
            // 放在内容后面，只接收没有控件的空白处
            content.background { WindowDragArea(shape: shape) }
        }
    }
}

private struct WindowDragArea<S: Shape>: NSViewRepresentable {
    let shape: S

    func makeNSView(context: Context) -> WindowDragView {
        let view = WindowDragView()
        view.setAccessibilityElement(false)
        return view
    }

    func updateNSView(_ view: WindowDragView, context: Context) {
        view.outline = { [shape] rect in shape.path(in: rect).cgPath }
    }
}

/// 旧系统的拖动区域。只在形状之内接收鼠标：圆角外的点交给后面的视图，不触发拖动。
final class WindowDragView: NSView {
    var outline: ((CGRect) -> CGPath)?

    /// SwiftUI 的路径以左上角为原点
    override var isFlipped: Bool { true }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        guard let outline else { return self }
        return outline(bounds).contains(local) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}
