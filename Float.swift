import Accelerate
import AppKit
import Carbon.HIToolbox
import IOSurface
import ImageIO

// 只按降采样像素生成一次不可变表面。保留色彩标记，高位深等未支持格式走原生 CGImage。
func displaySurface(_ image: CGImage, pixels: Int? = nil) -> IOSurface? {
    guard image.bitsPerComponent <= 8, let space = image.colorSpace, space.model == .rgb,
        let profile = space.copyPropertyList()
    else { return nil }
    let longest = max(image.width, image.height)
    let scale = Double(min(pixels ?? longest, longest)) / Double(longest)
    let w = max(1, Int((Double(image.width) * scale).rounded()))
    let h = max(1, Int((Double(image.height) * scale).rounded()))
    guard let surface = IOSurface(properties: [.width: w, .height: h, .bytesPerElement: 4, .pixelFormat: 0x4247_5241]),
        surface.lock(options: [], seed: nil) == 0
    else { return nil }
    defer { surface.unlock(options: [], seed: nil) }
    let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    guard
        let context = CGContext(
            data: surface.baseAddress, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: surface.bytesPerRow, space: space, bitmapInfo: flags)
    else { return nil }
    context.interpolationQuality = .medium
    context.setBlendMode(.copy)
    context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    surface.setAttachment(profile, forKey: kIOSurfaceColorSpace as String)
    return surface
}

// 普通方向的 RGB PNG 直接绘入最终表面，省去 ImageIO 中间缩略位图。
// 小尺寸预览继续让 ImageIO 降采样，避免展开整张原图。
func renderImage(_ source: CGImageSource, pixels: Int) -> AnyObject? {
    if CGImageSourceGetType(source) as String? == "public.png",
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
        (props[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
        let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
        max(w, h) < pixels * 2, max(w, h) <= 8192, w * h <= 34_000_000,
        let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary),
        let surface = displaySurface(image, pixels: pixels)
    {
        return surface
    }
    guard let image = Clip.downsample(source, pixels: pixels) else { return nil }
    return displaySurface(image) as AnyObject? ?? image
}

// 告警时复用已经解码的预乘 BGRA 像素，避免为了降低画质再次展开 8K PNG。
func reducedSurface(_ source: IOSurface, pixels: Int) -> IOSurface? {
    let scale = Double(pixels) / Double(max(source.width, source.height))
    let w = max(1, Int((Double(source.width) * scale).rounded()))
    let h = max(1, Int((Double(source.height) * scale).rounded()))
    guard scale < 1, let profile = source.attachment(forKey: kIOSurfaceColorSpace as String),
        let dest = IOSurface(properties: [.width: w, .height: h, .bytesPerElement: 4, .pixelFormat: 0x4247_5241]),
        source.lock(options: .readOnly, seed: nil) == 0
    else { return nil }
    defer { source.unlock(options: .readOnly, seed: nil) }
    guard dest.lock(options: [], seed: nil) == 0 else { return nil }
    defer { dest.unlock(options: [], seed: nil) }
    var src = vImage_Buffer(
        data: source.baseAddress, height: UInt(source.height), width: UInt(source.width), rowBytes: source.bytesPerRow)
    var dst = vImage_Buffer(data: dest.baseAddress, height: UInt(h), width: UInt(w), rowBytes: dest.bytesPerRow)
    // 4096→2560 的临时区约 22.5 MiB。主动解除映射，避免该区域留在分配器空闲池。
    let bytes = vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageGetTempBufferSize))
    guard bytes >= 0 else { return nil }
    let scratch = bytes >= 1024 * 1024 ? mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0) : nil
    guard scratch != MAP_FAILED else { return nil }
    defer { if let scratch { munmap(scratch, bytes) } }
    guard vImageScale_ARGB8888(&src, &dst, scratch, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
    dest.setAttachment(profile, forKey: kIOSurfaceColorSpace as String)
    return dest
}

private final class PinImageView: NSView {
    let picture = CALayer()
    var surface: IOSurface? { picture.contents as? IOSurface }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.02).cgColor
        picture.contentsGravity = .resizeAspect
        layer?.addSublayer(picture)
    }
    required init?(coder: NSCoder) { nil }

    func display(_ image: AnyObject?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.contents = image
        CATransaction.commit()
        updateGeometry()
    }

    func updateGeometry() {
        guard let panel = window as? FloatPanel else { return }
        let rect = panel.convertFromScreen(panel.contentRectOnScreen)
        let size = panel.orientation.a == 0 ? CGSize(width: rect.height, height: rect.width) : rect.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.position = CGPoint(x: rect.midX, y: rect.midY)
        picture.bounds = CGRect(origin: .zero, size: size)
        picture.setAffineTransform(panel.orientation)
        CATransaction.commit()
    }
}

final class FloatPanel: NSPanel {
    private(set) var clip: Clip
    // 主线程管理订阅。只索引仍显示的窗口，不用全局强缓存延长原图或表面的生命周期。
    private static let images = NSHashTable<FloatPanel>.weakObjects()
    private static var pixelLimit = 4096
    private(set) static var decodeCount = 0
    private final class RenderRequest {
        let pixels: Int
        var data: Data?
        var result: AnyObject?
        var prior: IOSurface?
        init(_ clip: Clip, pixels: Int) {
            self.pixels = pixels
            data = clip.data
        }
    }
    private var request: RenderRequest?
    private static let queue = DispatchQueue(
        label: "app.clipic.preview", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let isPreview: Bool
    private let closeControl = NSButton()
    private let resizeGrip = NSImageView()
    private let initialSize: NSSize
    private var dragStart: (frame: NSRect, point: NSPoint, edge: NSPoint, geometry: PinGeometry?)?
    private(set) var geometry: PinGeometry?
    var contentRectOnScreen: CGRect { geometry?.frame ?? frame }
    private let scaleLabel = NSTextField(labelWithString: "")
    private var dismissLabel: DispatchWorkItem?
    private(set) var ready = false
    var displayedSurface: IOSurface? { (contentView as? PinImageView)?.surface }
    private var didDrag = false
    private var expandedGeometry: PinGeometry?
    private(set) var orientation = CGAffineTransform.identity
    private(set) var discarded = false
    var canRestore = true
    private weak var note: NSTextView?
    #if TILE_WINDOWS
        override var canBecomeKey: Bool { false }
        var benchmarkPicture: CALayer { (contentView as! PinImageView).picture }
        func benchmarkZoom(_ scale: CGFloat) { setScale(scale, at: center) }
    #else
        override var canBecomeKey: Bool { !isPreview }
    #endif

    init(_ clip: Clip, preview: Bool = false) {
        self.clip = clip
        isPreview = preview
        let area = pointerScreen.visibleFrame
        let size: NSSize
        let noteFont = NSFont.systemFont(ofSize: 15)
        if let source = clip.logicalSize {
            if preview {
                let scale = min(560, min(area.width, area.height) * 0.75) / max(source.width, source.height)
                size = NSSize(width: max(64, source.width * scale), height: max(64, source.height * scale))
            } else {
                let model = PinGeometry(size: source, center: CGPoint(x: area.midX, y: area.midY))
                geometry = model
                size = model.viewport(in: area).size
            }
        } else {
            let limit = min(area.height * 0.55, preview ? 420 : 300)
            let measured = (clip.title as NSString).boundingRect(
                with: NSSize(width: preview ? 392 : 300, height: limit),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: noteFont])
            size = NSSize(
                width: max(176, ceil(measured.width) + 40),
                height: min(limit, max(72, ceil(measured.height) + 46)))
        }
        initialSize = size
        super.init(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        animationBehavior = .none
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isFloatingPanel = true
        level = preview ? .popUpMenu : .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = false
        if clip.thumbnail == nil {
            let base = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
            base.material = .popover
            base.state = .active
            base.wantsLayer = true
            base.layer?.cornerRadius = 13
            base.layer?.masksToBounds = true
            contentView = base
            let scroll = NSScrollView(frame: NSRect(x: 12, y: 10, width: size.width - 24, height: size.height - 38))
            scroll.autoresizingMask = [.width, .height]
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            let text = NSTextView(frame: scroll.contentView.bounds)
            note = text
            text.autoresizingMask = .width
            text.isEditable = false
            text.drawsBackground = false
            text.font = noteFont
            text.string = clip.title
            text.textContainer?.widthTracksTextView = true
            text.isVerticallyResizable = true
            text.textContainer?.containerSize.height = .greatestFiniteMagnitude
            scroll.documentView = text
            base.addSubview(scroll)
            let grip = NSTextField(labelWithString: "━")
            grip.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin]
            grip.textColor = .tertiaryLabelColor
            grip.frame.origin = NSPoint(x: size.width / 2 - 8, y: size.height - 22)
            base.addSubview(grip)
            closeControl.frame = NSRect(x: 4, y: size.height - 27, width: 24, height: 24)
            closeControl.autoresizingMask = [.maxXMargin, .minYMargin]
            closeControl.isBordered = false
            closeControl.image = NSImage(
                systemSymbolName: "xmark.circle.fill", accessibilityDescription: preview ? "关闭预览" : "关闭贴图")
            closeControl.imageScaling = .scaleProportionallyUpOrDown
            closeControl.contentTintColor = .white
            closeControl.wantsLayer = true
            closeControl.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
            closeControl.layer?.cornerRadius = 12
            closeControl.toolTip = preview ? "关闭预览 (Esc)" : "关闭贴图"
            closeControl.target = self
            closeControl.action = #selector(close)
            base.addSubview(closeControl)
        } else {
            let view = PinImageView(frame: NSRect(origin: .zero, size: size))
            view.setAccessibilityLabel(clip.title)
            contentView = view
        }
        if !preview {
            if geometry == nil {
                resizeGrip.frame = NSRect(x: size.width - 24, y: 2, width: 22, height: 22)
                resizeGrip.autoresizingMask = [.minXMargin, .maxYMargin]
                resizeGrip.image = NSImage(
                    systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: "拖动调整大小")
                resizeGrip.toolTip = "拖动调整大小 · 右键查看更多操作"
                resizeGrip.contentTintColor = .white
                resizeGrip.wantsLayer = true
                resizeGrip.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.58).cgColor
                resizeGrip.layer?.cornerRadius = 8
                contentView?.addSubview(resizeGrip)
            }
            contentView?.addTrackingArea(
                NSTrackingArea(
                    rect: .zero,
                    options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .enabledDuringMouseDrag],
                    owner: self, userInfo: nil))
        }
        if let geometry {
            scaleLabel.frame = NSRect(x: 34, y: size.height - 26, width: 60, height: 20)
            scaleLabel.autoresizingMask = [.minYMargin, .maxXMargin]
            scaleLabel.drawsBackground = true
            scaleLabel.backgroundColor = .black.withAlphaComponent(0.7)
            scaleLabel.textColor = .white
            scaleLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            scaleLabel.alignment = .center
            scaleLabel.isHidden = true
            contentView?.addSubview(scaleLabel)
            setFrame(geometry.viewport(in: area), display: false)
        } else {
            place(near: NSEvent.mouseLocation, in: area)
        }
    }

    func place(near p: NSPoint, in area: NSRect) {
        let x = p.x + 12 + frame.width <= area.maxX ? p.x + 12 : p.x - frame.width - 12
        setFrameOrigin(
            NSPoint(x: max(area.minX, x), y: max(area.minY, min(area.maxY - frame.height, p.y - frame.height / 2))))
    }

    private func showControls(_ visible: Bool) {
        let hidden = !visible && !isPreview && !NSWorkspace.shared.isVoiceOverEnabled
        closeControl.isHidden = hidden
        resizeGrip.isHidden = hidden
    }

    override func mouseEntered(with event: NSEvent) { showControls(true) }
    override func mouseExited(with event: NSEvent) { showControls(dragStart != nil) }

    func show() {
        showControls(frame.contains(NSEvent.mouseLocation))
        orderFrontRegardless()
        guard let view = contentView as? PinImageView, let thumb = clip.thumbnail else { return }
        Self.images.add(self)
        view.display(thumb)
        render(immediate: true)
    }

    func hide() {
        orderOut(nil)
        dragStart = nil
        dismissLabel?.cancel()
        scaleLabel.isHidden = true
        ready = false
        Self.images.remove(self)
        request = nil
        (contentView as? PinImageView)?.display(nil)
    }

    static func respond(to pressure: DispatchSource.MemoryPressureEvent) {
        let limit = pressure.contains(.critical) ? 0 : (pressure.contains(.warning) ? 1536 : 4096)
        guard limit != pixelLimit else { return }
        let dropping = limit < pixelLimit
        pixelLimit = limit
        for window in images.allObjects {
            let prior = dropping && limit > 0 ? window.displayedSurface : nil
            if dropping && (limit == 0 || (window.request?.pixels ?? 0) > limit || !window.ready) {
                // 先撤下大表面。警告时缩放任务暂借像素；临界时不再发起缩放。
                window.request = nil
                (window.contentView as? PinImageView)?.display(window.clip.thumbnail)
            }
            window.render(reducing: prior, immediate: dropping)
        }
    }

    private func render(reducing prior: IOSurface? = nil, immediate: Bool = false) {
        guard let source = clip.pixelSize, Self.images.contains(self) else { return }
        guard Self.pixelLimit > 0 else {
            ready = true
            return
        }
        let rect = contentRectOnScreen
        let pixels = min(
            Self.pixelLimit, Int(max(source.width, source.height)),
            Int(ceil(max(rect.width, rect.height) * backingScaleFactor)))
        guard request?.pixels != pixels else { return }
        // 方向、位置、透明度和缩放变换由各自图层维护；同一 ID 对应不可变源字节。
        if let shared = Self.images.allObjects.first(where: { $0.clip.id == clip.id && $0.request?.pixels == pixels })?
            .request
        {
            request = shared
            ready = shared.result != nil
            if let result = shared.result { (contentView as? PinImageView)?.display(result) }
            return
        }
        let job = RenderRequest(clip, pixels: pixels)
        // 只从原始目标尺寸缩小一次，禁止多次滚轮操作级联缩小造成模糊。
        let full = min(4096, Int(max(source.width, source.height)))
        if let larger = prior ?? displayedSurface {
            let size = max(larger.width, larger.height)
            if size > pixels && (prior != nil || size == full) { job.prior = larger }
        }
        let warning = Self.pixelLimit < 4096
        ready = false
        request = job
        Self.queue.asyncAfter(deadline: .now() + (immediate ? 0 : 0.06)) { [weak job] in
            let image: AnyObject?
            let decoded: Bool
            if let prior = job?.prior, let smaller = reducedSurface(prior, pixels: pixels) {
                decoded = false
                image = smaller
            } else if warning && job?.prior != nil {
                // 降级失败时维持缩略图，不在压力期间重解原图。
                decoded = false
                image = nil
            } else {
                guard let data = job?.data else { return }
                decoded = true
                image = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
                    .flatMap { job == nil ? nil : renderImage($0, pixels: pixels) }
            }
            DispatchQueue.main.async { [weak job] in
                if decoded { Self.decodeCount += 1 }
                guard let job else { return }
                job.prior = nil
                job.data = nil
                job.result = image
                for window in Self.images.allObjects where window.request === job {
                    guard let image else {
                        window.request = nil
                        if warning {
                            (window.contentView as? PinImageView)?.display(window.clip.thumbnail)
                            window.ready = true
                        }
                        continue
                    }
                    (window.contentView as? PinImageView)?.display(image)
                    window.ready = true
                }
            }
        }
    }

    // 隔离自检在解码队列设置检查点，不依赖图层提交的快慢。
    static func afterRendering(_ completion: @escaping @Sendable () -> Void) {
        queue.asyncAfter(deadline: .now() + 0.07, execute: completion)
    }

    private var center: NSPoint { NSPoint(x: frame.midX, y: frame.midY) }

    private func apply(_ model: PinGeometry, in area: CGRect, feedback: Bool = false) {
        var next = model
        next.move(to: next.frame.origin, in: area)
        geometry = next
        let viewport = next.viewport(in: area)
        if frame != viewport {
            setFrame(viewport, display: false)
            showControls(dragStart != nil || frame.contains(NSEvent.mouseLocation))
        }
        (contentView as? PinImageView)?.updateGeometry()
        if isVisible { render() }
        if viewport.width <= 100 || viewport.height <= 32 {
            scaleLabel.isHidden = true
        } else if feedback {
            scaleLabel.stringValue = "\(Int((next.scale * 100).rounded()))%"
            scaleLabel.isHidden = false
            dismissLabel?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.scaleLabel.isHidden = true }
            dismissLabel = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.65, execute: work)
        }
    }

    func refreshBacking() {
        if isVisible && geometry != nil { render() }
    }

    func relocate(to origin: CGPoint, on screen: NSScreen) {
        if var geometry {
            geometry.move(to: origin, in: screen.visibleFrame)
            apply(geometry, in: screen.visibleFrame)
        } else {
            setFrameOrigin(origin)
        }
    }

    private func setScale(_ value: CGFloat, at point: CGPoint) {
        guard var geometry else { return }
        geometry.zoom(to: value, at: point)
        apply(geometry, in: (screen ?? pointerScreen).visibleFrame, feedback: true)
    }

    private func resizeNote(to requested: NSSize, anchor: NSPoint, from start: NSRect? = nil) {
        let area = (screen ?? pointerScreen).visibleFrame
        let base = start ?? frame
        let size = NSSize(
            width: min(area.width, max(156, requested.width)), height: min(area.height, max(72, requested.height)))
        let x = anchor.x - (anchor.x - base.minX) * size.width / base.width
        let y = anchor.y - (anchor.y - base.minY) * size.height / base.height
        let origin = NSPoint(
            x: min(area.maxX - size.width, max(area.minX, x)), y: min(area.maxY - size.height, max(area.minY, y)))
        guard size != frame.size else { return }
        setFrame(NSRect(origin: origin, size: size), display: true)

    }

    private func step(_ delta: CGFloat, at point: CGPoint) {
        expandedGeometry = nil
        if let geometry {
            setScale(geometry.scale + delta, at: point)
        } else {
            resizeNote(to: CGSize(width: frame.width * (1 + delta), height: frame.height * (1 + delta)), anchor: point)
        }
    }

    @objc func changeSize(_ item: NSMenuItem) {
        switch item.tag {
        case -1, 1: step(CGFloat(item.tag) / 10, at: center)
        case 33, 50, 100, 200:
            expandedGeometry = nil
            setScale(item.tag == 33 ? 1 / 3 : CGFloat(item.tag) / 100, at: center)
        default: resetSize()
        }
    }

    @objc private func resetSize() { reset(at: center) }
    private func reset(at point: CGPoint) {
        expandedGeometry = nil
        alphaValue = 1
        if geometry != nil { setScale(1, at: point) } else { resizeNote(to: initialSize, anchor: center) }
    }

    @objc private func toggleThumbnail() {
        guard let geometry else { return }
        if let original = expandedGeometry {
            expandedGeometry = nil
            apply(original, in: (screen ?? pointerScreen).visibleFrame, feedback: true)
        } else {
            expandedGeometry = geometry
            setScale(min(geometry.scale / 2, 128 / max(geometry.base.width, geometry.base.height)), at: center)
        }
    }

    @objc private func transformImage(_ item: NSMenuItem) { transformImage(by: item.tag) }
    private func transformImage(by action: Int) {
        guard geometry != nil else { return }
        let transform: CGAffineTransform
        switch action {
        case 1: transform = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)
        case 2: transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
        case 3: transform = CGAffineTransform(scaleX: -1, y: 1)
        default: transform = CGAffineTransform(scaleX: 1, y: -1)
        }
        orientation = orientation.concatenating(transform)
        if action <= 2 {
            expandedGeometry = nil
            if var model = geometry {
                model.rotate()
                apply(model, in: (screen ?? pointerScreen).visibleFrame)
            }
        }
        (contentView as? PinImageView)?.updateGeometry()
    }

    struct SavedPin {
        let clip: Clip
        let frame: NSRect
        let geometry: PinGeometry?
        let opacity: CGFloat
        let orientation: CGAffineTransform
        let expanded: PinGeometry?
        let font: NSFont?
        let canRestore: Bool
        var passThrough: Bool
    }
    var saved: SavedPin {
        SavedPin(
            clip: clip, frame: frame, geometry: geometry, opacity: alphaValue, orientation: orientation,
            expanded: expandedGeometry, font: note?.font, canRestore: canRestore, passThrough: ignoresMouseEvents)
    }
    func restore(_ pin: SavedPin) {
        orientation = pin.orientation
        expandedGeometry = pin.expanded
        alphaValue = pin.opacity
        note?.font = pin.font
        canRestore = pin.canRestore
        ignoresMouseEvents = pin.passThrough
        let area = (NSScreen.screens.first { $0.visibleFrame.intersects(pin.frame) } ?? pointerScreen).visibleFrame
        if let model = pin.geometry {
            apply(model, in: area)
        } else if area.intersects(pin.frame) {
            setFrame(pin.frame, display: false)
        }
    }
    @objc func discard() {
        discarded = true
        close()
    }
    @objc private func replaceContent() { (delegate as? Clipic)?.replace(self) }

    @objc func enablePassThrough() {
        showControls(false)
        ignoresMouseEvents = true
    }

    @objc private func copyContent() { (delegate as? Clipic)?.copy(clip) }
    @objc private func setOpacity(_ item: NSMenuItem) { alphaValue = CGFloat(item.tag) / 100 }

    private func pinMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector, tag: Int = 0) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.tag = tag
        }
        add("复制原内容    ⌘C", #selector(copyContent))
        add("替换为剪贴板内容    ⌘V", #selector(replaceContent))
        menu.addItem(.separator())
        add("放大", #selector(changeSize(_:)), tag: 1)
        add("缩小", #selector(changeSize(_:)), tag: -1)
        add("重置尺寸与不透明度    中键", #selector(resetSize))
        if geometry != nil {
            for tag in [33, 50, 100, 200] {
                add(tag == 33 ? "33.3%" : "\(tag)%", #selector(changeSize(_:)), tag: tag)
            }
            add(expandedGeometry == nil ? "缩略图    ⇧双击" : "展开    ⇧双击", #selector(toggleThumbnail))
            menu.addItem(.separator())
            for (i, label) in ["顺时针旋转 90°", "逆时针旋转 90°", "水平翻转", "垂直翻转"].enumerated() {
                add("\(label)    \(i + 1)", #selector(transformImage(_:)), tag: i + 1)
            }
        }
        let opacity = NSMenu()
        for percent in [100, 75, 50, 25] {
            let item = opacity.addItem(withTitle: "\(percent)%", action: #selector(setOpacity(_:)), keyEquivalent: "")
            item.target = self
            item.tag = percent
            item.state = Int((alphaValue * 100).rounded()) == percent ? .on : .off
        }
        menu.addItem(withTitle: "不透明度", action: nil, keyEquivalent: "").submenu = opacity
        add("启用鼠标穿透", #selector(enablePassThrough))
        menu.addItem(.separator())
        add("关闭贴图    Esc", #selector(close))
        add("销毁贴图    ⇧Esc", #selector(discard))
        return menu
    }

    override func close() {
        hide()
        super.close()
        // windowWillClose 已按需保存恢复快照。系统即使延迟释放窗口，也不再占有正文。
        note?.string = ""
        clip = Clip(id: clip.id, type: clip.type, data: Data(), title: "", thumbnail: nil)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let key = Int(event.keyCode)
        let command = event.modifierFlags.contains(.command)
        if key == kVK_Escape {
            if event.modifierFlags.contains(.shift) { discard() } else { close() }
            return true
        }
        if command {
            switch key {
            case kVK_ANSI_W: close()
            case kVK_ANSI_C:
                if let note, note.selectedRange().length > 0 { return false }
                copyContent()
            case kVK_ANSI_V: replaceContent()
            default: break
            }
            if [kVK_ANSI_W, kVK_ANSI_C, kVK_ANSI_V].contains(key) { return true }
        }
        if let ch = event.charactersIgnoringModifiers, ["+", "=", "-"].contains(ch) {
            let more = ch != "-"
            if command {
                alphaValue = min(1, max(0.1, alphaValue + (more ? 0.1 : -0.1)))
            } else {
                step(more ? 0.1 : -0.1, at: center)
            }
            return true
        }
        guard !command, geometry != nil else { return false }
        if let n = Int(event.charactersIgnoringModifiers ?? ""), (1...4).contains(n) {
            transformImage(by: n)
            return true
        }
        let step = 1 / backingScaleFactor
        var origin = contentRectOnScreen.origin
        switch key {
        case kVK_LeftArrow: origin.x -= step
        case kVK_RightArrow: origin.x += step
        case kVK_UpArrow: origin.y += step
        case kVK_DownArrow: origin.y -= step
        default: return false
        }
        relocate(to: origin, on: screen ?? pointerScreen)
        return true
    }

    override func sendEvent(_ event: NSEvent) {
        if !isPreview, event.type == .keyDown, handleKey(event) { return }
        if event.type == .leftMouseDown, note != nil, !closeControl.isHidden,
            isPreview || (event.locationInWindow.x >= 8 && event.locationInWindow.y < frame.height - 8),
            let view = contentView,
            closeControl.frame.contains(view.convert(event.locationInWindow, from: nil))
        {
            closeControl.performClick(nil)
            return
        }
        if isPreview {
            if note == nil, event.type == .leftMouseDown, event.clickCount == 2 {
                close()
            } else {
                super.sendEvent(event)
            }
            return
        }
        if event.type == .rightMouseDown, let view = contentView {
            NSMenu.popUpContextMenu(pinMenu(), with: event, for: view)
            return
        }
        let point = convertPoint(toScreen: event.locationInWindow)
        if event.type == .otherMouseDown, event.buttonNumber == 2 {
            reset(at: point)
            return
        }
        if event.type == .leftMouseDown {
            let p = event.locationInWindow
            if event.clickCount == 2 && (geometry != nil || p.y > frame.height - 28) {
                if event.modifierFlags.contains(.shift), geometry != nil { toggleThumbnail() } else { close() }
                return
            }
            let grip = p.x >= frame.width - 26 && p.y <= 26
            let edge =
                geometry?.edge(at: point)
                ?? NSPoint(
                    x: p.x < 8 ? -1 : (grip || p.x >= frame.width - 8 ? 1 : 0),
                    y: grip || p.y < 8 ? -1 : (p.y >= frame.height - 8 ? 1 : 0))
            if edge != .zero || geometry != nil || p.y > frame.height - 28 {
                didDrag = false
                dragStart = (contentRectOnScreen, point, edge, geometry)
                showControls(true)
                return
            }
        }
        if let start = dragStart, event.type == .leftMouseDragged || event.type == .leftMouseUp {
            let dx = point.x - start.point.x
            let dy = point.y - start.point.y
            let edge = start.edge
            let rect = start.frame
            if dx != 0 || dy != 0 { didDrag = true }
            if edge == .zero {
                var moved = rect.offsetBy(dx: dx, dy: dy)
                if event.modifierFlags.contains(.shift), let owner = delegate as? Clipic {
                    let targets =
                        owner.pins.filter { $0 !== self && $0.isVisible }.map(\.contentRectOnScreen) + [
                            pointerScreen.visibleFrame
                        ]
                    func snap(_ offsets: [CGFloat]) -> CGFloat {
                        let nearest = offsets.min { abs($0) < abs($1) } ?? 0
                        return abs(nearest) <= 10 ? nearest : 0
                    }
                    let xs = targets.flatMap { [$0.minX, $0.maxX] }
                    let ys = targets.flatMap { [$0.minY, $0.maxY] }
                    let offsetX = snap(xs.flatMap { [$0 - moved.minX, $0 - moved.maxX] })
                    let offsetY = snap(ys.flatMap { [$0 - moved.minY, $0 - moved.maxY] })
                    moved = moved.offsetBy(dx: offsetX, dy: offsetY)
                }
                if didDrag {
                    relocate(to: moved.origin, on: pointerScreen)
                } else if event.type == .leftMouseUp && geometry != nil {
                    makeKeyAndOrderFront(nil)
                }
            } else if let model = start.geometry {
                if dx != 0 || dy != 0 { expandedGeometry = nil }
                apply(
                    model.dragged(edge: edge, dx: dx, dy: dy), in: (screen ?? pointerScreen).visibleFrame,
                    feedback: true)
            } else {
                let width = rect.width + dx * edge.x
                let height = rect.height + dy * edge.y
                let anchor = NSPoint(x: rect.midX - edge.x * rect.width / 2, y: rect.midY - edge.y * rect.height / 2)
                if dx != 0 || dy != 0 { expandedGeometry = nil }
                resizeNote(to: NSSize(width: width, height: height), anchor: anchor, from: rect)
            }
            if event.type == .leftMouseUp {
                dragStart = nil
                showControls(frame.contains(point))
            }
            return
        }
        if event.type == .magnify {
            step(event.magnification, at: point)
            return
        }
        if event.type == .scrollWheel {
            guard event.momentumPhase.isEmpty else {
                if note != nil { super.sendEvent(event) }
                return
            }
            let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 8)
            if event.modifierFlags.contains(.option) || (geometry != nil && event.modifierFlags.contains(.command)) {
                alphaValue = max(0.15, min(1, alphaValue + delta / 300))
                return
            }
            if clip.thumbnail != nil {
                if delta != 0 {
                    step(event.hasPreciseScrollingDeltas ? delta / 240 : (delta > 0 ? 0.1 : -0.1), at: point)
                }
                return
            }
            if event.modifierFlags.contains(.command), let text = note {
                text.font = .systemFont(ofSize: min(48, max(10, (text.font?.pointSize ?? 15) + delta / 10)))
                return
            }
        }
        super.sendEvent(event)
    }
}

var pointerScreen: NSScreen {
    NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main!
}
