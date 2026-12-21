import AppKit

/// 窗口材质独立于控件层，切换辅助显示偏好时保留现有布局和焦点。
final class WindowMaterial: NSView {
    private let radius: CGFloat
    private let usePopoverFallback: Bool
    private var backdrop: NSView?

    init(frame: NSRect, radius: CGFloat, popoverFallback: Bool) {
        self.radius = radius
        usePopoverFallback = popoverFallback
        super.init(frame: frame)
        wantsLayer = true
        refreshMaterial()
    }
    required init?(coder: NSCoder) { nil }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        layer?.backgroundColor = backdrop == nil ? NSColor.windowBackgroundColor.cgColor : nil
        let popover = backdrop is NSVisualEffectView
        layer?.cornerRadius = radius
        layer?.borderWidth = contrast ? 1 : (popover ? 0.5 : 0)
        layer?.borderColor = (contrast ? NSColor.labelColor : NSColor.white.withAlphaComponent(0.32)).cgColor
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NSWorkspace.shared.notificationCenter
        center.removeObserver(self)
        if window != nil {
            center.addObserver(
                self, selector: #selector(refreshMaterial),
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
            refreshMaterial()
        }
    }

    @objc private func refreshMaterial() {
        applyMaterial(reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
    }

    func applyMaterial(reduceTransparency: Bool) {
        if #available(macOS 26.0, *), !reduceTransparency {
            if !(backdrop is NSGlassEffectView) {
                let glass = NSGlassEffectView(frame: bounds)
                glass.style = .regular
                glass.cornerRadius = radius
                setBackdrop(glass)
            }
        } else if usePopoverFallback && !reduceTransparency {
            if !(backdrop is NSVisualEffectView) {
                let effect = NSVisualEffectView(frame: bounds)
                effect.material = .popover
                effect.blendingMode = .behindWindow
                effect.state = .active
                effect.wantsLayer = true
                effect.layer?.cornerRadius = radius
                effect.layer?.masksToBounds = true
                setBackdrop(effect)
            }
        } else {
            setBackdrop(nil)
        }
        needsDisplay = true
    }

    private func setBackdrop(_ view: NSView?) {
        backdrop?.removeFromSuperview()
        backdrop = view
        guard let view else { return }
        view.autoresizingMask = [.width, .height]
        addSubview(view, positioned: .below, relativeTo: nil)
    }
}
