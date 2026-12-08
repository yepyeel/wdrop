import AppKit

/// SH-12：悬停时淡入通宽顶栏和底部阴影，空白处的拖动交给系统窗口服务。
final class QuickLookTitlebarHoverView: NSView {
    private let surface = NSView()
    private let material = NSVisualEffectView()
    private let bottomShadow = CAGradientLayer()
    private let onHover: (Bool) -> Void
    private var pointerTracking: NSTrackingArea?
    private weak var trackingHost: NSView?
    private var mouseMonitor: Any?
    private var isHovered = false

    init(onHover: @escaping (Bool) -> Void) {
        self.onHover = onHover
        super.init(frame: .zero)
        clipsToBounds = false
        surface.wantsLayer = true
        surface.clipsToBounds = false
        // SH-12：阴影只在顶栏下沿，避免整块投影被半透明材质采样，令浅色顶栏发灰。
        bottomShadow.startPoint = CGPoint(x: 0.5, y: 1)
        bottomShadow.endPoint = CGPoint(x: 0.5, y: 0)
        bottomShadow.locations = [0, 0.35, 1]
        surface.layer?.addSublayer(bottomShadow)
        updateShadowAppearance()
        material.material = .titlebar
        material.blendingMode = .withinWindow
        material.state = .followsWindowActiveState
        material.setAccessibilityElement(false)
        surface.addSubview(material)
        surface.alphaValue = 0
        surface.isHidden = true
        surface.setAccessibilityElement(false)
        addSubview(surface)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        surface.frame = bounds
        material.frame = surface.bounds
        // 通宽铺到窗口边缘，阴影单独向下淡出，不覆盖顶栏材质，也不增加内容留白。
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bottomShadow.frame = CGRect(x: 0, y: -10, width: bounds.width, height: 10)
        CATransaction.commit()
        updateTrackingAreas()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateShadowAppearance()
    }

    private func updateShadowAppearance() {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let opacity = isDark ? 0.12 : 0.055
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bottomShadow.colors = [
            NSColor.black.withAlphaComponent(opacity).cgColor,
            NSColor.black.withAlphaComponent(opacity * 0.3).cgColor,
            NSColor.black.withAlphaComponent(0).cgColor,
        ]
        CATransaction.commit()
    }

    // 位于系统工具栏和窗口按钮下方；只承接空白区域，避免把标题栏拖动传给下层图片平移。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard window?.styleMask.contains(.fullScreen) != true,
            bounds.insetBy(dx: 6, dy: 4).contains(convert(point, from: superview))
        else { return nil }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard let host = superview, window != nil else {
            removePointerTracking()
            return
        }
        let rect = convert(bounds, to: host)
        if trackingHost === host, pointerTracking?.rect == rect { return }
        removePointerTracking()
        let tracking = NSTrackingArea(
            rect: rect,
            options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways],
            owner: self, userInfo: nil)
        // 在原生窗口层跟踪，才能覆盖工具栏按钮上方；跟踪不会改变事件的实际接收者。
        host.addTrackingArea(tracking)
        trackingHost = host
        pointerTracking = tracking
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            removePointerTracking()
            if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
            mouseMonitor = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, mouseMonitor == nil else { return }
        // 标题栏可能先消费 tracking 事件；窗口内的鼠标事件在系统派发前更新外观，不拦截操作。
        mouseMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp]
        ) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            self.updateHover(at: event.locationInWindow)
            if event.type != .leftMouseDragged { self.updateCursor(at: event.locationInWindow) }
            return event
        }
    }

    private func removePointerTracking() {
        if let pointerTracking { trackingHost?.removeTrackingArea(pointerTracking) }
        pointerTracking = nil
        trackingHost = nil
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(at: event.locationInWindow)
        updateCursor(at: event.locationInWindow)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(at: event.locationInWindow)
        updateCursor(at: event.locationInWindow)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false)
        NSCursor.arrow.set()
    }

    override func cursorUpdate(with event: NSEvent) {
        updateCursor(at: event.locationInWindow)
    }

    func reset() {
        setHovered(false, animated: false)
        surface.alphaValue = 0
        surface.isHidden = true
    }

    private func updateHover(at point: NSPoint) {
        let canMoveWindow = window.map { !$0.styleMask.contains(.fullScreen) } ?? false
        setHovered(canMoveWindow && bounds.contains(convert(point, from: nil)))
    }

    private func setHovered(_ hovered: Bool, animated: Bool = true) {
        guard hovered != isHovered else { return }
        isHovered = hovered
        onHover(hovered)
        if hovered { surface.isHidden = false }
        let duration = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.18 : 0
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            surface.animator().alphaValue = hovered ? 1 : 0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isHovered else { return }
                self.surface.isHidden = true
            }
        }
    }

    private func updateCursor(at point: NSPoint) {
        guard isHovered else { return }
        let local = convert(point, from: nil)
        // SH-12：顶部统一使用默认箭头，只在边缘保留系统缩放光标。
        guard bounds.insetBy(dx: 6, dy: 4).contains(local) else { return }
        NSCursor.arrow.set()
    }
}
