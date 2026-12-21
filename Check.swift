import AppKit
import IOSurface

func waitFor(_ message: String, until done: () -> Bool) {
    let deadline = ProcessInfo.processInfo.systemUptime + 3
    while !done() && ProcessInfo.processInfo.systemUptime < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
    }
    precondition(done(), "超时：\(message)")
}

private func checkGeometry() {
    for fraction: CGFloat in [0.25, 0.75] {
        var model = PinGeometry(size: CGSize(width: 824, height: 412), center: CGPoint(x: 412, y: 206))
        let point = CGPoint(x: 824 * fraction, y: 206)
        model.zoom(to: 1.1, at: point)
        precondition(abs(model.frame.minX + 82.4 * fraction) < 0.001)
        model.zoom(to: 1, at: point)
        precondition(abs(model.frame.minX) < 0.001)
    }
    var image = PinGeometry(size: CGSize(width: 816, height: 408), center: CGPoint(x: 408, y: 204))
    precondition(image.edge(at: CGPoint(x: 813, y: 200)) == .zero)
    for width: CGFloat in [776, 736, 696] {
        let edge = image.edge(at: CGPoint(x: image.frame.maxX + 3, y: 200))
        image = image.dragged(edge: edge, dx: -40, dy: 0)
        precondition(
            abs(image.frame.width - width) < 0.001 && image.frame.minX == 0 && abs(image.frame.maxY - 408) < 0.001)
    }
    let anchor = CGPoint(x: 300, y: 200)
    image.zoom(to: 3, at: anchor)
    let screen = CGRect(x: 0, y: 0, width: 640, height: 480)
    precondition(image.viewport(in: screen) == screen && image.edge(at: .zero) == .zero)
    print("通过：25%/75% 指针锚点、图内移动、外沿缩放、固定角、超屏无假边缘")
}

private func checkSurface() {
    // 两行半透明样本同时检查上下方向、通道次序和预乘 alpha。
    let rgba = Data([255, 0, 0, 255, 0, 0, 128, 128])
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let image = CGImage(
        width: 1, height: 2, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
        space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: CGDataProvider(data: rgba as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let surface = displaySurface(image)!
    precondition(surface.width == 1 && surface.height == 2 && surface.lock(options: .readOnly, seed: nil) == 0)
    defer { surface.unlock(options: .readOnly, seed: nil) }
    precondition(Data(bytes: surface.baseAddress, count: 4) == Data([0, 0, 255, 255]))
    precondition(Data(bytes: surface.baseAddress + surface.bytesPerRow, count: 4) == Data([128, 0, 0, 128]))
    let encoded = NSMutableData()
    let dest = CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    precondition(CGImageDestinationFinalize(dest))
    let png = CGImageSourceCreateWithData(encoded, nil)!
    let direct = renderImage(png, pixels: 2) as! IOSurface
    precondition(direct.lock(options: .readOnly, seed: nil) == 0)
    defer { direct.unlock(options: .readOnly, seed: nil) }
    for y in 0..<2 {
        precondition(
            memcmp(direct.baseAddress + y * direct.bytesPerRow, surface.baseAddress + y * surface.bytesPerRow, 4) == 0)
    }
    let rotated = NSMutableData()
    let tiff = CGImageDestinationCreateWithData(rotated, "public.tiff" as CFString, 1, nil)!
    CGImageDestinationAddImage(tiff, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
    precondition(CGImageDestinationFinalize(tiff))
    let transformed = renderImage(CGImageSourceCreateWithData(rotated, nil)!, pixels: 2) as! IOSurface
    precondition(transformed.width == 2 && transformed.height == 1)
    print("通过：PNG 直接渲染通道、行跨度、预乘透明度及 TIFF 方向回退")
}

@MainActor private func checkUpdateOutcomes() async {
    let url = "https://example.com/updates.json"
    let offline: (URL, String) async throws -> UpdateRelease? = { _, _ in
        preconditionFailure("没有有效配置时不应访问网络")
    }
    let missing = await UpdateCheck.outcome(feed: nil, installed: "0.1.0", fetch: offline)
    let invalid = await UpdateCheck.outcome(feed: "http://example.com/updates.json", installed: "0.1.0", fetch: offline)
    let payload = Data(#"{"version":"0.2.0","releaseURL":"https://example.com/releases"}"#.utf8)
    let fixture: (URL, String) async throws -> UpdateRelease? = { address, installed in
        precondition(address.absoluteString == url)
        return try UpdateRelease.available(in: payload, installed: installed)
    }
    let newer = await UpdateCheck.outcome(feed: url, installed: "0.1.0", fetch: fixture)
    let current = await UpdateCheck.outcome(feed: url, installed: "0.2.0", fetch: fixture)
    let failed = await UpdateCheck.outcome(feed: url, installed: "0.1.0") { _, _ in
        throw URLError(.notConnectedToInternet)
    }
    precondition(missing == .unconfigured && invalid == .invalidConfiguration && current == .noUpdate && failed == .failed)
    precondition(newer == .available(version: "0.2.0", page: URL(string: "https://example.com/releases")!))
    let previews = Data("""
        [
          {"tag_name":"v0.9.0","draft":false,"assets":[{"name":"Clipic-0.9.0-macos-arm64.zip"}]},
          {"tag_name":"v0.10.0","draft":false,"prerelease":true,"assets":[{"name":"Clipic-0.10.0-macos-arm64.zip"}]},
          {"tag_name":"v0.11.0","draft":false,"assets":[]},
          {"tag_name":"v0.12.0","draft":true,"assets":[{"name":"Clipic-0.12.0-macos-arm64.zip"}]}
        ]
        """.utf8)
    let preview = try! UpdateRelease.availablePreview(in: previews, installed: "0.9.0")
    precondition(preview?.releaseURL == "https://github.com/10yihang/clipic/releases/tag/v0.10.0")
    precondition(try! UpdateRelease.availablePreview(in: previews, installed: "0.10.0") == nil)
    print("通过：合成发布信息的无渠道、配置无效、新版本、无更新、网络失败和 GitHub 预览版")
}

func check() {
    let iconFile = Bundle.main.url(forResource: "AppIcon", withExtension: "icns")
    precondition(iconFile.flatMap { NSImage(contentsOf: $0) }?.isValid == true)
    let feed = Data(#"{"version":"0.10.0","releaseURL":"https://example.com/releases"}"#.utf8)
    precondition((try! UpdateRelease.available(in: feed, installed: "0.9.0"))?.version == "0.10.0")
    precondition(try! UpdateRelease.available(in: feed, installed: "0.10.0") == nil)
    precondition(try! UpdateRelease.available(in: feed, installed: "1.0.0") == nil)
    let invalidFeed = Data(#"{"version":"0.10.0","releaseURL":"http://example.com/releases"}"#.utf8)
    if case .success = Result(catching: { try UpdateRelease.available(in: invalidFeed, installed: "0.9.0") }) {
        preconditionFailure("拒绝非 HTTPS 的发布页")
    }
    precondition(UpdateRelease.httpsURL("https://user@example.com/") == nil)
    print("通过：应用图标及更新版本比较、发行页校验")
    checkSurface()
    checkGeometry()
    let board = NSPasteboard.withUniqueName()
    let owner = Clipic(board: board)
    defer {
        owner.setPaused(true)
        board.releaseGlobally()
    }
    owner.setPaused(false)
    func put(_ text: String) {
        board.clearContents()
        precondition(board.setString(text, forType: .string))
        owner.poll()
        waitFor("采集完成") { !owner.busy }
    }
    put("示例 hello world")
    put("第二条")
    put("示例 hello world")
    precondition(owner.history.items.count == 2 && owner.history.results("HELLO world").count == 1)
    board.clearContents()
    board.setString("在途", forType: .string)
    owner.poll()
    owner.setPaused(true)
    put("暂停")
    owner.setPaused(false)
    owner.poll()
    precondition(owner.history.items.count == 2)
    board.clearContents()
    board.setString("保密", forType: .string)
    board.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
    precondition(Clip.capture(board) == nil)
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 400, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
        isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    bitmap.size = NSSize(width: 800, height: 400)
    board.clearContents()
    board.setData(bitmap.representation(using: .png, properties: [:])!, forType: .png)
    let image = Clip.decode(Clip.capture(board)!)!
    precondition(image.thumbnail?.width == 96 && image.logicalSize?.width == 800)
    bitmap.size = NSSize(width: 400, height: 200)
    let retina = Clip.decode(.init(type: .png, data: bitmap.representation(using: .png, properties: [:])!))!
    precondition(retina.logicalSize?.width == 400 && retina.pixelSize?.width == 800)
    let initial = FloatPanel.decodeCount
    for _ in 0..<6 { owner.pin(image) }
    owner.pins.first!.discard()
    waitFor("同图五窗就绪") { owner.pins.allSatisfy(\.ready) }
    func surfaceCount() -> Int {
        Set(owner.pins.compactMap { $0.displayedSurface.map(ObjectIdentifier.init) }).count
    }
    precondition(surfaceCount() == 1 && FloatPanel.decodeCount == initial + 1)
    let resizeOne = NSMenuItem()
    resizeOne.tag = 50
    owner.pins.first!.changeSize(resizeOne)
    resizeOne.tag = 33
    owner.pins.first!.changeSize(resizeOne)
    waitFor("单窗缩小") { owner.pins.first!.ready }
    precondition(surfaceCount() == 2 && FloatPanel.decodeCount == initial + 1, "缩小现有表面不应重复解码原图")
    resizeOne.tag = 100
    owner.pins.first!.changeSize(resizeOne)
    precondition(surfaceCount() == 1 && owner.pins.first!.ready && FloatPanel.decodeCount == initial + 1)
    owner.pins.first!.discard()
    precondition(owner.pins.count == 4 && surfaceCount() == 1)
    resizeOne.tag = 33
    for pin in owner.pins { pin.changeSize(resizeOne) }
    owner.respond(to: .critical)
    precondition(surfaceCount() == 0 && owner.pins.allSatisfy { $0.clip.data == image.data })
    owner.togglePins()
    owner.togglePins()
    precondition(surfaceCount() == 0 && owner.pins.count == 4)
    owner.respond(to: .normal)
    waitFor("压力解除后重新共享") { owner.pins.allSatisfy(\.ready) }
    precondition(surfaceCount() == 1 && owner.pins[0].displayedSurface!.width < 800)
    // 让上一代解码完成但主线程尚未安装图层，再触发临界压力。
    let previous = FloatPanel.decodeCount
    resizeOne.tag = 100
    for pin in owner.pins { pin.changeSize(resizeOne) }
    let queued = DispatchSemaphore(value: 0)
    FloatPanel.afterRendering { queued.signal() }
    precondition(queued.wait(timeout: .now() + 2) == .success)
    owner.respond(to: .critical)
    waitFor("过期解码回调") { FloatPanel.decodeCount > previous }
    precondition(surfaceCount() == 0)
    owner.closePins()
    owner.respond(to: .normal)
    print("通过：合并五窗请求、首个窗口取消、单窗缩放和复用、临界压力中隐藏恢复")
    put("保留当前内容")
    let version = board.changeCount
    owner.history.insert(image)
    let window = HistoryPanel(owner)
    window.refresh(reset: true)
    window.pin()
    owner.pinCurrent()
    precondition(owner.pins.count == 2 && board.changeCount == version)
    precondition(owner.pins[1].frame.height < 100)
    func resize(_ panel: FloatPanel, dx: CGFloat, dy: CGFloat, edge: NSPoint = NSPoint(x: 1, y: 0)) {
        let start = panel.frame
        let origin = NSPoint(
            x: start.minX + 2 + (start.width - 4) * edge.x, y: start.minY + 2 + (start.height - 4) * edge.y)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
            let pos = type == .leftMouseDown ? origin : NSPoint(x: origin.x + dx, y: origin.y - dy)
            NSApp.sendEvent(
                NSEvent.mouseEvent(
                    with: type, location: panel.convertPoint(fromScreen: pos), modifierFlags: [], timestamp: 0,
                    windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
        }
        precondition(panel.frame.size != start.size, "边缘拖动未改变贴图尺寸")
    }
    let original = owner.pins[0].contentRectOnScreen.size
    precondition(original.width == 800, "1× 图片错误地按屏幕倍率缩小")
    resize(owner.pins[1], dx: 80, dy: 55)
    resize(owner.pins[1], dx: 25, dy: 0, edge: NSPoint(x: 0, y: 0.5))
    resize(owner.pins[0], dx: -90, dy: -45)
    precondition(abs(owner.pins[0].contentRectOnScreen.width - owner.pins[0].contentRectOnScreen.height * 2) <= 2)
    let item = NSMenuItem()
    let photo = owner.pins[0]
    item.tag = 0
    photo.changeSize(item)
    precondition(photo.contentRectOnScreen.size == original)
    item.tag = 1
    photo.changeSize(item)
    precondition(photo.contentRectOnScreen.width > original.width)
    item.tag = 100
    photo.changeSize(item)
    precondition(abs(photo.contentRectOnScreen.width - 800) < 3)
    for x in [0.0, 0.5, 1.0] {
        for y in [0.0, 0.5, 1.0] where x != 0.5 || y != 0.5 {
            resize(photo, dx: (0.5 - x) * 72, dy: (y - 0.5) * 36, edge: NSPoint(x: x, y: y))
            precondition(abs(photo.contentRectOnScreen.width - photo.contentRectOnScreen.height * 2) <= 2)
            photo.changeSize(item)
        }
    }
    func key(_ window: FloatPanel, _ value: String, _ code: UInt16, flags: NSEvent.ModifierFlags = []) {
        NSApp.sendEvent(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                context: nil, characters: value, charactersIgnoringModifiers: value, isARepeat: false, keyCode: code)!)
    }
    func doubleClick(_ window: FloatPanel, shift: Bool) {
        NSApp.sendEvent(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: NSPoint(x: window.frame.width / 2, y: window.frame.height / 2),
                modifierFlags: shift ? .shift : [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                eventNumber: 1, clickCount: 2, pressure: 1)!)
    }
    let normal = photo.contentRectOnScreen.size
    let startFrame = photo.contentRectOnScreen
    let pointOnImage = CGPoint(x: startFrame.midX, y: startFrame.midY)
    let wasKey = photo.isKeyWindow
    for (type, dx) in [
        (NSEvent.EventType.leftMouseDown, 0.0), (.leftMouseDragged, 40), (.leftMouseDragged, 0), (.leftMouseUp, 0),
    ] {
        let point = CGPoint(x: pointOnImage.x + dx, y: pointOnImage.y)
        NSApp.sendEvent(
            NSEvent.mouseEvent(
                with: type, location: photo.convertPoint(fromScreen: point), modifierFlags: [], timestamp: 0,
                windowNumber: photo.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
    }
    precondition(photo.contentRectOnScreen == startFrame && photo.isKeyWindow == wasKey)
    let click = NSPoint(x: 70, y: 70)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        NSApp.sendEvent(
            NSEvent.mouseEvent(
                with: type, location: click, modifierFlags: [], timestamp: 0, windowNumber: photo.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
    }
    doubleClick(photo, shift: true)
    precondition(photo.contentRectOnScreen.width < normal.width && photo.isVisible)
    doubleClick(photo, shift: true)
    precondition(photo.contentRectOnScreen.size == normal)
    key(photo, "1", 18)
    precondition(photo.contentRectOnScreen.height == normal.width && photo.orientation.a == 0)
    key(photo, "2", 19)
    key(photo, "3", 20)
    key(photo, "4", 21)
    precondition(photo.orientation.a == -1 && photo.orientation.d == -1)
    key(photo, "-", 27, flags: .command)
    precondition(photo.alphaValue < 1)
    for _ in 0..<20 { key(photo, "+", 24) }
    photo.relocate(to: CGPoint(x: -420, y: -95), on: pointerScreen)
    let expanded = photo.contentRectOnScreen
    doubleClick(photo, shift: true)
    doubleClick(photo, shift: true)
    precondition(photo.contentRectOnScreen == expanded, "超屏缩略再展开应恢复原始位置")
    let beforeClose = photo.frame
    doubleClick(photo, shift: false)
    precondition(owner.pins.count == 1 && photo.clip.data.isEmpty && photo.clip.thumbnail == nil)
    owner.pinCurrent()
    let reopened = owner.pins.last!
    precondition(reopened.contentRectOnScreen == expanded)
    precondition(
        reopened.clip.id == image.id && reopened.clip.data == image.data && reopened.frame == beforeClose
            && reopened.alphaValue < 1
            && reopened.orientation == photo.orientation)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        NSApp.sendEvent(
            NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 70, y: 70), modifierFlags: [], timestamp: 0,
                windowNumber: reopened.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
    }
    precondition(reopened.isKeyWindow)
    key(reopened, "\u{1b}", 53, flags: .shift)
    precondition(reopened.discarded, "销毁键未到达目标浮窗")
    owner.restoreLast()
    precondition(owner.pins.count == 1)
    owner.pin(image)
    owner.replace(owner.pins.last!)
    precondition(owner.pins.count == 2 && owner.pins.last?.clip.title == "保留当前内容")
    print("通过：应用事件分发、四边四角缩放、缩略切换、旋转翻转、关闭恢复、销毁、原位替换")
    let target = owner.pins[0]
    target.enablePassThrough()
    precondition(target.ignoresMouseEvents)
    owner.restoreMouse()
    precondition(!target.ignoresMouseEvents && board.changeCount == version)
    print("通过：图片等比拖拽、文字便签调整大小、放大、复位、原始像素及穿透恢复")
    owner.togglePins()
    precondition(owner.pins.isEmpty && owner.hiddenPins.count == 2)
    owner.togglePins()
    precondition(owner.hiddenPins.isEmpty && owner.pins.count == 2 && owner.pins.allSatisfy(\.isVisible))
    owner.closePins()
    precondition(owner.pins.isEmpty && board.changeCount == version)
    owner.toggle()
    let history = owner.panel!
    history.look()
    let preview = NSApp.windows.compactMap { $0 as? FloatPanel }.first { $0.isVisible }!
    func closeButton(_ view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.toolTip?.hasPrefix("关闭") == true { return button }
        return view.subviews.lazy.compactMap(closeButton).first
    }
    precondition(!preview.ignoresMouseEvents && preview.parent === history)
    closeButton(preview.contentView!)?.performClick(nil)
    precondition(!preview.isVisible && history.isVisible, "无法单独点击关闭预览")
    history.look()
    let escape = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: history.windowNumber,
        context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
    history.sendEvent(escape)
    precondition(history.isVisible && history.childWindows?.isEmpty != false)
    history.sendEvent(escape)
    precondition(!history.isVisible && owner.panel == nil)
    owner.pin(image)
    let pin = owner.pins[0]
    let button = closeButton(pin.contentView!)!
    let enter = NSEvent.enterExitEvent(
        with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: pin.windowNumber,
        context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
    pin.mouseExited(with: enter)
    precondition(button.isHidden || NSWorkspace.shared.isVoiceOverEnabled)
    pin.mouseEntered(with: enter)
    precondition(!button.isHidden)
    for _ in 0..<12 {
        pin.sendEvent(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: pin.windowNumber,
                context: nil, characters: "-", charactersIgnoringModifiers: "-", isARepeat: false, keyCode: 27)!)
    }
    pin.mouseEntered(with: enter)
    precondition(button.isHidden && pin.geometry?.scale == 0.05)
    pin.changeSize(item)
    pin.mouseEntered(with: enter)
    precondition(!button.isHidden)
    let point = button.convert(NSPoint(x: 12, y: 12), to: nil)
    pin.sendEvent(
        NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: pin.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
    precondition(owner.pins.isEmpty && !pin.isVisible)
    print("通过：点击关闭预览、两次 Esc 分层退出、点击关闭独立贴图")
    owner.toggle()
    let editor = owner.panel!.search.currentEditor() as! NSTextView
    editor.insertText("输入测试", replacementRange: NSRange(location: 0, length: 0))
    precondition(owner.panel!.search.stringValue == "输入测试")
    precondition(owner.panel!.makeFirstResponder(owner.panel!.table))
    owner.panel!.dismiss()
    precondition(editor.string.isEmpty)
    owner.toggle()
    precondition(owner.panel!.search.currentEditor() === editor && editor.string.isEmpty && !editor.hasMarkedText())
    owner.panel!.dismiss()
    print("通过：复用搜索编辑器，重开不保留上次输入")
    let closed = NSHashTable<NSWindow>.weakObjects()
    for _ in 0..<5 {
        autoreleasepool {
            owner.toggle()
            closed.add(owner.panel!)
            precondition(owner.panel?.selected?.id == image.id)
            owner.panel?.look()
            let child = owner.panel?.childWindows?.first
            owner.panel?.pin()
            precondition(child?.isVisible == false)
            closed.add(child!)
            closed.add(owner.pins.first!)
            precondition(owner.panel == nil)
            owner.closePins()
        }
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    }
    owner.toggle()
    let filtered = owner.panel!
    filtered.search.stringValue = "第二"
    filtered.refresh(reset: true)
    let commandOne = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: filtered.windowNumber,
        context: nil, characters: "1", charactersIgnoringModifiers: "1", isARepeat: false, keyCode: 18)!
    filtered.sendEvent(commandOne)
    precondition(owner.panel == nil && board.string(forType: .string) == "第二条")
    print("通过：悬停显示关闭按钮，⌘1 复制筛选后的首条结果")
    owner.copy(image)
    precondition(board.data(forType: .png) == image.data)
    owner.pinCurrent()
    waitFor("异步贴图") { owner.decodingPins == 0 }
    precondition(owner.pins.first?.clip.data == image.data)
    let directID = owner.pins.first!.clip.id
    owner.pinCurrent()
    waitFor("直接贴同图复用") { owner.decodingPins == 0 && owner.pins.allSatisfy(\.ready) }
    precondition(owner.pins.count == 2 && surfaceCount() == 1)
    owner.togglePins()
    owner.pinCurrent()
    waitFor("隐藏后同图复用") { owner.decodingPins == 0 }
    precondition(owner.pins.first?.clip.id == directID)
    board.setData(retina.data, forType: .png)
    owner.pinCurrent()
    waitFor("剪贴板重写后字节校验") { owner.decodingPins == 0 }
    precondition(owner.pins.last?.clip.data == retina.data && owner.pins.last?.clip.id != directID)
    owner.closePins()
    board.clearContents()
    board.setData(image.data, forType: .png)
    owner.pinCurrent()
    owner.closePins()
    waitFor("取消后的任务完成") { owner.decodingPins == 0 }
    precondition(owner.pins.isEmpty)
    owner.setPaused(true)
    owner.pinCurrent()
    owner.setPaused(false)
    waitFor("暂停期间发起贴图") { owner.decodingPins == 0 }
    precondition(owner.pins.first?.canRestore == false)
    owner.pins.first?.close()
    owner.restoreLast()
    precondition(owner.pins.isEmpty)
    board.clearContents()
    board.setData(image.data, forType: .png)
    owner.poll()
    let recent = owner.history.results("第二条")[0]
    owner.copy(recent)
    waitFor("旧图解码完成") { !owner.busy }
    precondition(owner.history.items.first?.id == recent.id)
    print("通过：暂停时贴图不留恢复项，异步采集不覆盖更新的复制顺序")
    print("通过：短便签自适应、图片异步贴出、关闭后不再弹出")
    print("通过：独立剪贴板、去重、搜索、暂停、保密过滤、缩略图、历史贴图、文字便签、隐藏恢复、关闭及复制")
    DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
        fatalError("渲染队列或窗口释放超时")
    }
    FloatPanel.afterRendering {
        DispatchQueue.main.async {
            let deadline = CACurrentMediaTime() + 3
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { timer in
                if !closed.allObjects.isEmpty && CACurrentMediaTime() < deadline { return }
                timer.invalidate()
                precondition(closed.allObjects.isEmpty, "窗口未释放：\(closed.allObjects.map { type(of: $0) })")
                precondition(owner.pins.isEmpty && !owner.busy && owner.decodingPins == 0)
                print("通过：5 轮面板预览、贴图、关闭；全部 15 个窗口引用均已释放")
                Task { @MainActor in
                    await checkUpdateOutcomes()
                    exit(0)
                }
            }
        }
    }
}
