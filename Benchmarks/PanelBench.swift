import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit

private enum Failure: Error { case invalid(Int) }
private func expect(_ value: Bool, _ line: Int = #line) throws { if !value { throw Failure.invalid(line) } }
@MainActor private func checkGlass(_ window: NSWindow) throws {
    guard #available(macOS 26.0, *) else { return }
    guard let material = window.contentView as? WindowMaterial else { throw Failure.invalid(#line) }
    let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
    let focus = window.firstResponder
    let frame = window.frame
    func glass() -> NSGlassEffectView? { material.subviews.first as? NSGlassEffectView }
    try expect((glass() == nil) == reduced)
    if let glass = glass() { try expect(glass.style == .regular && glass.frame == material.bounds) }
    material.applyMaterial(reduceTransparency: true)
    material.updateLayer()
    try expect(glass() == nil && material.layer?.backgroundColor?.alpha == 1)
    material.applyMaterial(reduceTransparency: reduced)
    material.updateLayer()
    try expect((glass() == nil) == reduced && window.firstResponder === focus && window.frame == frame)
}
private func text(_ value: String, favorite: Bool = false) -> Clip {
    Clip(type: .string, data: Data(value.utf8), title: value, thumbnail: nil, favorite: favorite)
}
@MainActor private func glassComposite(_ window: NSWindow, in dir: URL, name: String) async throws {
    guard #available(macOS 26.0, *), !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency else { return }
    let backdrop = NSPanel(
        contentRect: window.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered,
        defer: false)
    backdrop.level = window.level
    backdrop.ignoresMouseEvents = true
    backdrop.hasShadow = false
    let canvas = NSView(frame: NSRect(origin: .zero, size: window.frame.size))
    for (i, color) in [NSColor.systemTeal, .systemIndigo, .systemPink, .systemOrange].enumerated() {
        let width = canvas.bounds.width / 4
        let strip = NSView(frame: NSRect(x: CGFloat(i) * width, y: 0, width: width, height: canvas.bounds.height))
        strip.wantsLayer = true
        strip.layer?.backgroundColor = color.cgColor
        canvas.addSubview(strip)
    }
    backdrop.contentView = canvas
    backdrop.order(.below, relativeTo: window.windowNumber)
    defer { backdrop.orderOut(nil) }
    try await Task.sleep(for: .milliseconds(240))
    let shareable = try await SCShareableContent.currentProcess
    guard let front = shareable.windows.first(where: { $0.windowID == CGWindowID(window.windowNumber) }),
        let rear = shareable.windows.first(where: { $0.windowID == CGWindowID(backdrop.windowNumber) }),
        let display = shareable.displays.first(where: { $0.frame.contains(front.frame) })
    else {
        print("Glass composite unavailable for test window \(name)")
        return
    }
    let filter = SCContentFilter(display: display, including: [front, rear])
    let config = SCStreamConfiguration()
    config.showsCursor = false
    config.sourceRect = front.frame.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
    config.width = Int(window.frame.width * window.backingScaleFactor)
    config.height = Int(window.frame.height * window.backingScaleFactor)
    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    guard let bytes = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
        throw Failure.invalid(#line)
    }
    try bytes.write(to: dir.appendingPathComponent(name + ".png"), options: .withoutOverwriting)
}
@MainActor private func shots(_ owner: Clipic, _ board: NSPasteboard, _ dir: URL) async throws {
    try expect(CGPreflightScreenCaptureAccess())
    let area = pointerScreen.visibleFrame
    let panel = HistoryPanel(owner)
    panel.delegate = owner
    panel.ignoresMouseEvents = true
    defer { panel.dismiss() }
    func shot(_ name: String, of windowToCapture: NSWindow? = nil) async throws {
        let panel: NSWindow = windowToCapture ?? panel
        try await Task.sleep(for: .milliseconds(200))
        let list = try await SCShareableContent.currentProcess
        guard let window = list.windows.first(where: { $0.windowID == CGWindowID(panel.windowNumber) }) else {
            throw Failure.invalid(#line)
        }
        let config = SCStreamConfiguration()
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.width = Int(panel.frame.width * panel.backingScaleFactor)
        config.height = Int(panel.frame.height * panel.backingScaleFactor)
        let image = try await SCScreenshotManager.captureImage(
            contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config)
        let bytes = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
        try bytes.write(to: dir.appendingPathComponent(name + ".png"), options: .withoutOverwriting)
    }
    panel.appearance = NSAppearance(named: .aqua)
    panel.present(at: NSPoint(x: area.midX, y: area.maxY - 36))
    try await shot("empty")
    panel.dismiss()
    for name in [
        "项目周报 · 12 月", "周三下午三点，设计评审", "git status --short", "https://developer.apple.com/documentation/appkit",
        "把这些整理成一份清单，明早开会前发到项目群里。", "书店、咖啡、展览", "hello world",
    ] {
        owner.history.insert(text(name))
    }
    owner.history.insert(Clip.decode(.init(type: .png, data: Benchmark.fixture()))!)
    owner.history.insert(text("https://swift.org/documentation/"))
    owner.history.insert(text("设计系统 · 颜色和间距", favorite: true))
    owner.history.insert(text("剪贴板与悬浮贴图交互规范（更新至第三版）", favorite: true))
    panel.present(at: NSPoint(x: area.midX, y: area.maxY - 36))
    let openFrame = panel.frame
    let searchFrame = panel.search.frame
    try expect(openFrame.height == 394)
    try expect(panel.isKeyWindow && panel.search.currentEditor() != nil && panel.table.selectedRow == 0)
    let space = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
        context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: UInt16(kVK_Space))!
    panel.sendEvent(space)
    try expect(
        panel.search.stringValue.isEmpty && panel.childWindows?.count == 1
            && (panel.childWindows?.first as? FloatPanel)?.clip.id == panel.selected?.id)
    panel.sendEvent(space)
    try expect(panel.search.stringValue.isEmpty && panel.childWindows?.isEmpty != false)
    panel.sendEvent(
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
            context: nil, characters: "\u{f701}", charactersIgnoringModifiers: "\u{f701}", isARepeat: false,
            keyCode: UInt16(kVK_DownArrow))!)
    try expect(panel.table.selectedRow == 1)
    panel.refresh(reset: true)
    panel.makeFirstResponder(panel.search)
    try checkGlass(panel)
    try await shot("light")
    try await glassComposite(panel, in: dir, name: "glass-history")
    panel.appearance = NSAppearance(named: .darkAqua)
    panel.table.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
    try await shot("dark")
    panel.previewArea = panel.frame.insetBy(dx: -80, dy: 0)
    panel.makeFirstResponder(panel.table)
    panel.look()
    guard let inlinePreview = panel.childWindows?.first else { throw Failure.invalid(#line) }
    try expect(panel.frame.contains(inlinePreview.frame))
    let previewPoint = CGPoint(x: inlinePreview.frame.width / 2, y: inlinePreview.frame.height / 2)
    inlinePreview.sendEvent(
        NSEvent.mouseEvent(
            with: .leftMouseDown, location: previewPoint, modifierFlags: [], timestamp: 0,
            windowNumber: inlinePreview.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
    try expect(inlinePreview.isVisible && panel.isKeyWindow && panel.childWindows?.first === inlinePreview)
    func key(_ code: UInt16, _ value: String, _ flags: NSEvent.ModifierFlags = []) {
        panel.sendEvent(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, characters: value, charactersIgnoringModifiers: value, isARepeat: false, keyCode: code)!)
    }
    key(125, "\u{f701}")
    try expect(
        panel.table.selectedRow == 4 && (panel.childWindows?.first as? FloatPanel)?.clip.id == panel.selected?.id)
    key(126, "\u{f700}")
    try expect(panel.table.selectedRow == 3 && panel.childWindows?.count == 1)
    key(53, "\u{1b}")
    try expect(panel.isVisible && panel.childWindows?.isEmpty != false && panel.table.selectedRow == 3)
    try expect(panel.firstResponder === panel.table)
    key(125, "\u{f701}")
    try expect(panel.table.selectedRow == 4)
    panel.makeFirstResponder(panel.search)
    guard let spaceEditor = panel.search.currentEditor() as? NSTextView else { throw Failure.invalid(#line) }
    spaceEditor.insertText("hello", replacementRange: NSRange(location: 0, length: 0))
    panel.look()
    try expect(panel.childWindows?.first.map { panel.frame.contains($0.frame) } == true)
    key(49, " ")
    try expect(panel.search.stringValue == "hello ")
    if panel.childWindows?.isEmpty == false { panel.look() }
    panel.search.stringValue = ""
    panel.refresh(reset: true)
    panel.previewArea = nil
    func menu(_ row: Int, _ offset: CGFloat) -> NSMenu? {
        let r = panel.table.rect(ofRow: row)
        let point = panel.table.convert(CGPoint(x: r.midX, y: r.minY + offset), to: nil)
        let event = NSEvent.mouseEvent(
            with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        return panel.table.menu(for: event)
    }
    func click(_ point: CGPoint, count: Int = 1) {
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: panel.windowNumber, context: nil, eventNumber: 1, clickCount: count, pressure: 1)!
        }
        NSApp.postEvent(event(.leftMouseUp), atStart: true)
        panel.sendEvent(event(.leftMouseDown))
    }
    let headingPoint = panel.table.convert(CGPoint(x: 60, y: panel.table.rect(ofRow: 0).minY + 10), to: nil)
    let prior = panel.selected?.id
    click(headingPoint, count: 2)
    try expect(panel.isVisible && panel.selected?.id == prior)
    try expect(menu(0, 5) == nil)
    try expect(menu(0, 32)?.item(withTitle: "删除") == nil && menu(0, 32)?.item(withTitle: "取消收藏") != nil)
    guard let target = menu(4, 12), let preview = target.item(withTitle: "预览") else { throw Failure.invalid(#line) }
    try expect(target.item(withTitle: "删除") != nil)
    target.performActionForItem(at: target.index(of: preview))
    try expect(panel.selected?.title == "hello world" && panel.childWindows?.count == 1)
    panel.look()
    panel.search.stringValue = "没有这个标题"
    panel.refresh(reset: true)
    try expect(panel.frame == openFrame && panel.search.frame.midY == searchFrame.midY)
    try await shot("miss")
    target.performActionForItem(at: target.index(of: preview))
    try expect(panel.selected == nil && panel.childWindows?.isEmpty != false)
    panel.search.stringValue = ""
    for i in 0..<48 { owner.history.insert(text("收藏目录 \(i)", favorite: true)) }
    panel.refresh(reset: true)
    try await shot("favorites")
    try expect(panel.table.numberOfRows == 12)
    func disclosure() throws -> NSButton {
        guard let view = panel.table.view(atColumn: 0, row: 0, makeIfNecessary: true),
            let button = view.subviews.compactMap({ $0 as? NSButton }).first(where: {
                $0.toolTip?.contains("收藏") == true && !$0.isHidden
            })
        else { throw Failure.invalid(#line) }
        return button
    }
    let expand = try disclosure()
    click(expand.convert(CGPoint(x: expand.bounds.midX, y: expand.bounds.midY), to: nil))
    try expect(panel.table.numberOfRows == 59)
    try disclosure().performClick(nil)
    try expect(panel.table.numberOfRows == 12)
    panel.search.stringValue = "设计系统"
    panel.refresh(reset: true)
    try expect(panel.table.numberOfRows == 1 && panel.selected?.favorite == true)
    let narrow = CGRect(x: 0, y: 0, width: 700, height: 600)
    let centered = CGRect(x: 174, y: 40, width: 352, height: 460)
    let slot = centered.insetBy(dx: 10, dy: 50)
    let placement = HistoryPanel.previewPlacement(
        CGSize(width: 560, height: 315), beside: centered, inside: slot, area: narrow)
    try expect(placement.inline && slot.contains(placement.frame))
    panel.makeFirstResponder(panel.table)
    key(3, "f", .command)
    guard let editor = panel.search.currentEditor() as? NSTextView else { throw Failure.invalid(#line) }
    try expect(editor.selectedRange() == NSRange(location: 0, length: editor.string.utf16.count))
    editor.insertText("设计", replacementRange: editor.selectedRange())
    func firstTitle() throws -> NSAttributedString {
        guard let cell = panel.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as? NSTableCellView,
            let label = cell.textField
        else { throw Failure.invalid(#line) }
        return label.attributedStringValue
    }
    try expect(panel.frame == openFrame && panel.search.frame.midY == searchFrame.midY)
    try expect(panel.table.numberOfRows == 2 && panel.selected?.favorite == true)
    try expect(panel.table.rect(ofRow: 0).height == 58 && panel.table.rect(ofRow: 1).height == 34)
    try expect(menu(0, 5) == nil && menu(1, 5) != nil)
    let match = try firstTitle()
    try expect(match.attribute(.backgroundColor, at: 0, effectiveRange: nil) != nil)
    try await shot("search-dark")
    panel.appearance = NSAppearance(named: .aqua)
    try await shot("search-light")
    func clear() throws {
        guard
            let button = panel.contentView?.subviews.compactMap({ $0 as? NSButton }).first(where: {
                $0.toolTip == "清除搜索"
            })
        else { throw Failure.invalid(#line) }
        try expect(!button.isHidden)
        button.performClick(nil)
        try expect(panel.search.stringValue.isEmpty && button.isHidden && panel.search.currentEditor() != nil)
    }
    try clear()
    try expect(panel.frame == openFrame && panel.search.frame == searchFrame)
    let plain = try firstTitle()
    try expect(plain.attribute(.backgroundColor, at: 0, effectiveRange: nil) == nil)
    panel.makeFirstResponder(panel.table)
    key(47, ".")
    try expect(panel.search.stringValue == ".")
    key(49, " ")
    try expect(panel.search.stringValue == ". ")
    try clear()
    panel.makeFirstResponder(panel.table)
    key(43, "，")
    try expect(panel.search.stringValue == "，")
    try clear()
    let long = String(repeating: "文字段落", count: 50) + "尾部命中"
    owner.history.insert(text(long))
    editor.insertText("尾部命中", replacementRange: NSRange(location: 0, length: 0))
    let summary = try firstTitle().string
    try expect(summary.hasPrefix("正文匹配") && !summary.contains("尾部命中") && panel.selected?.title == long)
    try clear()
    panel.dismiss()
    for x in [area.minX, area.maxX] {
        for y in [area.minY, area.maxY] {
            panel.present(at: CGPoint(x: x, y: y))
            try expect(area.contains(panel.frame))
            panel.table.selectRowIndexes(IndexSet(integer: 4), byExtendingSelection: false)
            let id = panel.selected?.id
            panel.look()
            guard let preview = panel.childWindows?.first else { throw Failure.invalid(#line) }
            try expect(area.contains(preview.frame) && !panel.frame.intersects(preview.frame))
            panel.look()
            try expect(panel.selected?.id == id && panel.childWindows?.isEmpty != false)
            panel.dismiss()
        }
    }
    panel.present(at: CGPoint(x: area.midX, y: area.midY))
    panel.makeFirstResponder(panel.table)
    let selected = panel.selected!.id
    guard let selectedCell = panel.table.view(atColumn: 0, row: 0, makeIfNecessary: true),
        let pin = selectedCell.subviews.compactMap({ $0 as? NSButton }).first(where: { $0.title == "贴图" })
    else { throw Failure.invalid(#line) }
    try expect(!pin.isHidden)
    pin.performClick(nil)
    try expect(!panel.isVisible && owner.pins.first?.clip.id == selected)
    owner.closePins()
    board.clearContents()
    try expect(board.setString("当前剪贴板文字", forType: .string))
    let version = board.changeCount
    panel.present(at: NSPoint(x: area.midX, y: area.maxY - 36))
    panel.search.stringValue = "1920"
    panel.refresh(reset: true)
    key(125, "\u{f701}")
    key(49, " ")
    let oldImage = panel.selected?.id
    try expect(panel.selected?.type == .png && panel.childWindows?.count == 1)
    key(35, "p", .command)
    try expect(!panel.isVisible && panel.childWindows?.isEmpty != false && owner.pins.first?.clip.id == oldImage)
    try expect(board.changeCount == version && board.string(forType: .string) == "当前剪贴板文字")
    owner.closePins()
    let original = Benchmark.fixture()
    guard let variant = NSBitmapImageRep(data: original) else { throw Failure.invalid(#line) }
    variant.setColor(.red, atX: 30, y: 30)
    guard let modified = variant.representation(using: .png, properties: [:]),
        let alternate = Clip.decode(.init(type: .png, data: modified)), alternate.title == "图片  1920 × 1080"
    else { throw Failure.invalid(#line) }
    owner.history.insert(alternate)
    panel.present(at: CGPoint(x: area.minX, y: area.maxY - 36))
    panel.search.stringValue = "1920"
    panel.refresh(reset: true)
    try expect(panel.table.numberOfRows == 2 && panel.selected?.id == alternate.id)
    panel.look()
    guard let firstPreview = panel.childWindows?.first else { throw Failure.invalid(#line) }
    try expect(!panel.frame.intersects(firstPreview.frame))
    let nextRow = panel.table.rect(ofRow: 1)
    click(panel.table.convert(CGPoint(x: nextRow.midX, y: nextRow.midY), to: nil))
    guard let secondPreview = panel.childWindows?.first as? FloatPanel else { throw Failure.invalid(#line) }
    try expect(panel.selected?.id == oldImage && secondPreview.clip.id == oldImage && !firstPreview.isVisible)
    try expect(secondPreview.contentView?.subviews.contains(where: { $0 is NSButton }) == false)
    let imageCenter = CGPoint(x: secondPreview.frame.width / 2, y: secondPreview.frame.height / 2)
    for count in 1...2 {
        secondPreview.sendEvent(
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: imageCenter, modifierFlags: [], timestamp: 0,
                windowNumber: secondPreview.windowNumber, context: nil, eventNumber: count, clickCount: count,
                pressure: 1)!)
        try expect(secondPreview.isVisible == (count == 1))
    }
    try expect(panel.isVisible && panel.selected?.id == oldImage && panel.childWindows?.isEmpty != false)
    try expect(board.changeCount == version)
    print("通过：紧凑布局保持位置、单一搜索分组、侧边预览随鼠标选中项更新")
    print("通过：⌘F、清除搜索、全角标点、空格、正文命中、标题防误复制、旧图贴出保留剪贴板")
    print("通过：50 条收藏折叠、隐藏收藏搜索、窄屏布局、四角窗口和预览关闭")
    panel.dismiss()
    owner.toggle()
    guard let opened = owner.panel else { throw Failure.invalid(#line) }
    owner.setPaused(true)
    try expect(opened.isKeyWindow && opened.search.currentEditor() != nil)
    let chosen = opened.selected
    try expect(chosen?.type == .string)
    opened.sendEvent(
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: opened.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false,
            keyCode: UInt16(kVK_Return))!)
    try expect(!opened.isVisible && !opened.isKeyWindow && owner.panel == nil)
    try expect(board.string(forType: .string) == chosen?.title)
    print("通过：唤出即聚焦搜索、首次下键换行、回车复制并释放面板键盘焦点")
    NSApp.setActivationPolicy(.accessory)
    try await checkSettings(
        board,
        snapshot: {
            try await shot($1, of: $0)
            if $1 == "settings-shortcuts" { try await glassComposite($0, in: dir, name: "glass-settings") }
        })
}
@MainActor private func checkSettings(_ board: NSPasteboard, snapshot: (NSWindow, String) async throws -> Void)
    async throws
{
    let suite = "app.clipic.test." + UUID().uuidString
    guard let defaults = UserDefaults(suiteName: suite) else { throw Failure.invalid(#line) }
    let modifiers = controlKey | optionKey | shiftKey | cmdKey
    for (index, action) in ShortcutAction.allCases.enumerated() {
        let key = ShortcutKey(
            code: [kVK_F16, kVK_F17, kVK_F18, kVK_F19][index], modifiers: modifiers, name: "F\(16 + index)")
        defaults.set(try JSONEncoder().encode(key), forKey: "shortcut.\(action.rawValue)")
    }
    let owner = Clipic(board: board, defaults: defaults)
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent(suite)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer {
        owner.setPaused(true)
        defaults.removePersistentDomain(forName: suite)
        try? fm.removeItem(at: dir)
    }
    owner.setPaused(true)
    owner.toggle()
    guard let history = owner.panel else { throw Failure.invalid(#line) }
    let key = NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: history.windowNumber, context: nil, characters: ",", charactersIgnoringModifiers: ",",
        isARepeat: false, keyCode: 43)!
    history.sendEvent(key)
    guard let window = NSApp.windows.compactMap({ $0 as? SettingsWindow }).first(where: \.isVisible) else {
        throw Failure.invalid(#line)
    }
    defer { window.close() }
    func waitForKey() async throws {
        let deadline = CACurrentMediaTime() + 2
        while !window.isKeyWindow && CACurrentMediaTime() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try expect(window.isKeyWindow)
    }
    try expect(owner.panel == nil)
    try await waitForKey()
    var delivered = false
    owner.shortcuts.start { delivered = window.consumeRegisteredShortcut($0) }
    window.update(available: false, paused: true, message: nil)
    try expect(ShortcutAction.allCases.allSatisfy(owner.shortcuts.active))
    func button(_ title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == title { return button }
        return view.subviews.lazy.compactMap { button(title, in: $0) }.first
    }
    func keyEvent(_ code: Int, _ value: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: value, charactersIgnoringModifiers: value,
            isARepeat: false, keyCode: UInt16(code))!
    }
    let initial = owner.shortcuts.key(.history)
    guard let recorder = button(initial.label, in: window.contentView!),
        let tabs = window.contentView?.subviews.compactMap({ $0 as? NSSegmentedControl }).first
    else { throw Failure.invalid(#line) }
    recorder.performClick(nil)
    try expect(window.consumeRegisteredShortcut(.pin) && owner.shortcuts.key(.history) == initial)
    window.sendEvent(keyEvent(kVK_ANSI_A, "a"))
    try expect(owner.shortcuts.key(.history) == initial)
    window.sendEvent(keyEvent(kVK_Escape, "\u{1b}"))
    try expect(recorder.title == initial.label && !delivered)
    recorder.performClick(nil)
    let flags: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
    // An independent Carbon registration simulates a combination already in use.
    var taken: EventHotKeyRef?
    try expect(
        RegisterEventHotKey(
            UInt32(kVK_F20), UInt32(modifiers), EventHotKeyID(signature: 0x5453_5421, id: 1),
            GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &taken) == noErr)
    window.sendEvent(keyEvent(kVK_F20, "", flags))
    if let taken { UnregisterEventHotKey(taken) }
    try expect(owner.shortcuts.key(.history) == initial && owner.shortcuts.active(.history))
    window.sendEvent(keyEvent(kVK_F20, "", flags))
    try expect(owner.shortcuts.key(.history).code == kVK_F20 && owner.shortcuts.active(.history))
    try expect(GlobalShortcuts(defaults: defaults).key(.history) == owner.shortcuts.key(.history))
    try expect(ShortcutKey.from(keyEvent(kVK_Home, "\u{f729}", .option))?.label == "⌥↖")
    try checkGlass(window)
    try await snapshot(window, "settings-shortcuts")
    window.appearance = NSAppearance(named: .darkAqua)
    try await snapshot(window, "settings-shortcuts-dark")
    window.appearance = nil
    let standard = ShortcutAction.history.standard
    // The default can be owned by the user's running tools. Only exercise the live success path if available.
    var probe: EventHotKeyRef?
    if RegisterEventHotKey(
        UInt32(standard.code), UInt32(standard.modifiers), EventHotKeyID(signature: 0x5453_5421, id: 2),
        GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &probe) == noErr, let probe
    {
        UnregisterEventHotKey(probe)
        // The recorder and restore control are siblings in the same command row.
        guard
            let reset = recorder.superview?.subviews.compactMap({ $0 as? NSButton }).first(where: { $0.title == "恢复默认" }
            )
        else { throw Failure.invalid(#line) }
        reset.performClick(nil)
        try expect(
            owner.shortcuts.key(.history) == standard && owner.shortcuts.active(.history)
                && defaults.data(forKey: "shortcut.history") == nil)
        print("通过：恢复默认注册并清理覆盖值")
    } else {
        print("默认键已占用，跳过恢复成功案例")
    }
    tabs.selectedSegment = 1
    tabs.sendAction(tabs.action, to: tabs.target)
    guard let recording = button("记录剪贴板历史", in: window.contentView!),
        let recent = button("清空普通历史…", in: window.contentView!),
        let all = button("清除全部历史…", in: window.contentView!)
    else { throw Failure.invalid(#line) }
    try expect(!recording.isEnabled && !recent.isEnabled && !all.isEnabled)
    let opened = await withCheckedContinuation { c in owner.history.open(dir) { c.resume(returning: $0) } }
    try expect(opened)
    owner.setPaused(false)
    try expect(recording.isEnabled && recording.state == .on)
    recording.performClick(nil)
    try expect(owner.paused && defaults.bool(forKey: "paused") && recording.state == .off)
    recording.performClick(nil)
    try expect(!owner.paused && !defaults.bool(forKey: "paused") && recording.state == .on)
    owner.setPaused(true)
    func drain() async { await withCheckedContinuation { c in owner.history.drain { c.resume() } } }
    owner.history.insert(text("设置测试普通历史"))
    owner.history.insert(text("设置测试收藏"))
    await drain()
    guard let favorite = owner.history.items.first else { throw Failure.invalid(#line) }
    owner.history.change(.favorite(favorite.id, true))
    await drain()
    try await snapshot(window, "settings-privacy")
    let version = board.changeCount
    func confirm(_ control: NSButton, _ response: NSApplication.ModalResponse) async throws {
        control.performClick(nil)
        guard let sheet = window.attachedSheet else { throw Failure.invalid(#line) }
        owner.clearAll(nil)
        try expect(window.attachedSheet === sheet)
        window.endSheet(sheet, returnCode: response)
        let until = CACurrentMediaTime() + 2
        while window.attachedSheet != nil && CACurrentMediaTime() < until {
            try await Task.sleep(for: .milliseconds(10))
        }
        try expect(window.attachedSheet == nil)
        await drain()
    }
    try await confirm(recent, .alertFirstButtonReturn)
    try expect(owner.history.items.count == 2)
    try await confirm(recent, .alertSecondButtonReturn)
    try expect(owner.history.items.count == 1 && owner.history.items.first?.favorite == true)
    try await confirm(all, .alertSecondButtonReturn)
    try expect(owner.history.items.isEmpty && board.changeCount == version)
    window.close()
    owner.toggle()
    guard let history = owner.panel,
        let gear = history.contentView?.subviews.compactMap({ $0 as? NSButton }).first(where: {
            $0.toolTip == "设置 (⌘,)"
        })
    else { throw Failure.invalid(#line) }
    let otherScreen = NSScreen.screens.first { !$0.frame.intersects(window.frame) }
    if let otherScreen {
        let area = otherScreen.visibleFrame
        history.setFrameOrigin(
            NSPoint(x: area.midX - history.frame.width / 2, y: area.midY - history.frame.height / 2))
        try expect(history.screen?.frame == otherScreen.frame)
    }
    gear.performClick(nil)
    try expect(window.isVisible && owner.panel == nil)
    try await waitForKey()
    if let area = otherScreen?.visibleFrame {
        try expect(area.contains(window.frame))
        print("通过：在另一块屏幕打开已有设置窗口")
    }
    window.close()
    try expect(!window.isVisible && window.level == .normal)
    let menu = NSMenu()
    let item = menu.addItem(withTitle: "设置…", action: #selector(Clipic.showSettings), keyEquivalent: "")
    item.target = owner
    item.representedObject = pointerScreen
    menu.performActionForItem(at: 0)
    try await waitForKey()
    try expect(window.isVisible && window.level == .floating && window.collectionBehavior.contains(.fullScreenAuxiliary))
    print("通过：设置键盘、齿轮、菜单动作、窗口前置、两类清理和窗口复用")
}

@MainActor func startPanelBenchmark() {
    alarm(390)
    Task { @MainActor in
        let board = NSPasteboard.withUniqueName()
        let owner = Clipic(board: board)
        do {
            let args = CommandLine.arguments
            if args.count == 3 && args[1] == "shots" {
                try expect(args[2].range(of: #"^\.build/panel\.[A-Za-z0-9]{6}$"#, options: .regularExpression) != nil)
                try await shots(owner, board, URL(fileURLWithPath: args[2], isDirectory: true))
            } else if args == [args[0], "idle"] {
                try await idle(owner)
            } else if args == [args[0], "speed"] {
                try await speed(owner)
            } else {
                throw Failure.invalid(#line)
            }
            board.releaseGlobally()
            exit(0)
        } catch {
            board.releaseGlobally()
            print("面板验证中止", error)
            exit(1)
        }
    }
    NSApp.run()
}

private func footprint(_ phase: String) throws {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
    let code = withUnsafeMutablePointer(to: &info) { p in
        p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    try expect(code == KERN_SUCCESS)
    print(
        phase, "MiB", Double(info.phys_footprint) / 1_048_576, "peak",
        Double(info.ledger_phys_footprint_peak) / 1_048_576)
    fflush(stdout)
}
@MainActor private func speed(_ owner: Clipic) async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("clipic-panel-" + UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer {
        owner.panel?.dismiss()
        try? fm.removeItem(at: dir)
    }
    let history = owner.history
    var failed = false
    history.failed = { _ in failed = true }
    let opened = await withCheckedContinuation { c in history.open(dir) { c.resume(returning: $0) } }
    try expect(opened)
    func drain() async throws {
        await withCheckedContinuation { c in history.drain { c.resume() } }
        try expect(!failed)
    }
    for i in 0..<180 {
        let prefix = i.isMultiple(of: 2) ? "项目" : "sample"
        history.insert(text("\(prefix) #\(1000+i) 会议记录"))
        if i % 6 == 5 { try await drain() }
    }
    let input = FileHandle.standardInput
    for _ in 0..<20 {
        try autoreleasepool {
            let header = input.readData(ofLength: 4)
            try expect(header.count == 4)
            let length = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian })
            try expect((1...33_554_432).contains(length))
            let data = input.readData(ofLength: length)
            guard data.count == length, let clip = Clip.decode(.init(type: .png, data: data)),
                clip.pixelSize == CGSize(width: 3840, height: 2160)
            else { throw Failure.invalid(#line) }
            history.insert(clip)
        }
        try await drain()
    }
    try expect(history.items.count == 200)
    owner.setPaused(false)
    defer { owner.setPaused(true) }
    try footprint("loaded")
    let panels = NSHashTable<HistoryPanel>.weakObjects()
    var opens = [Double]()
    var searches = [Double]()
    func drawFirst(_ panel: HistoryPanel) throws {
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        try expect(
            panel.isVisible && panel.isKeyWindow && panel.table.selectedRow == 0 && panel.search.currentEditor() != nil
                && panel.table.view(atColumn: 0, row: 0, makeIfNecessary: false) != nil)
    }
    for i in 0..<105 {
        try autoreleasepool {
            let start = CACurrentMediaTime()
            owner.toggle()
            guard let panel = owner.panel else { throw Failure.invalid(#line) }
            panel.ignoresMouseEvents = true
            try drawFirst(panel)
            if i >= 5 { opens.append((CACurrentMediaTime() - start) * 1000) }
            panels.add(panel)
            panel.dismiss()
        }
        try await Task.sleep(for: .milliseconds(5))
    }
    func queryChecks() async throws {
        owner.toggle()
        guard let panel = owner.panel, let editor = panel.search.currentEditor() as? NSTextView else {
            throw Failure.invalid(#line)
        }
        panels.add(panel)
        panel.ignoresMouseEvents = true
        for i in 0..<100 {
            let query = (i.isMultiple(of: 2) ? "项目" : "sample") + " #" + String(1000 + i)
            let start = CACurrentMediaTime()
            editor.insertText(query, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            while panel.selected?.title.hasPrefix(query) != true {
                try expect(CACurrentMediaTime() - start < 2 && !failed)
                await Task.yield()
            }
            try drawFirst(panel)
            try expect(panel.table.numberOfRows == 1)
            searches.append((CACurrentMediaTime() - start) * 1000)
        }
        editor.insertText("会议记录", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await drain()
        try expect(panel.table.numberOfRows == 180)
        panel.refresh()
        panel.table.selectRowIndexes(IndexSet(integer: 4), byExtendingSelection: false)
        let target = panel.selected?.id
        try await drain()
        try expect(target != nil && target == panel.selected?.id)
        editor.insertText("sample #1001", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        editor.insertText("项目 #1002", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await drain()
        try expect(panel.selected?.title.hasPrefix("项目 #1002") == true)
        editor.insertText("sample", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        guard
            let clear = panel.contentView?.subviews.compactMap({ $0 as? NSButton }).first(where: {
                $0.toolTip == "清除搜索"
            })
        else { throw Failure.invalid(#line) }
        clear.performClick(nil)
        try await drain()
        try expect(panel.search.stringValue.isEmpty && panel.table.numberOfRows == 200)
        panel.look()
        panel.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        panel.sendEvent(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: "\u{1b}",
                charactersIgnoringModifiers: "\u{1b}",
                isARepeat: false, keyCode: 53)!)
        try await drain()
        try expect(panel.isVisible && panel.childWindows?.isEmpty != false && panel.table.selectedRow == 1)
        print("通过：异步刷新保留最新选择，清除及连续搜索取消过期结果，Esc 取消在途预览")
        panel.dismiss()
        try await drain()
    }
    try await queryChecks()
    print(
        "open100 P95", opens.sorted()[94], "max", opens.max()!, "search100 P95", searches.sorted()[94], "max",
        searches.max()!)
    try footprint("after")
    try await Task.sleep(for: .seconds(60))
    try footprint("idle60")
    try expect(panels.allObjects.isEmpty)
    try expect(opens.sorted()[94] < 50 && searches.sorted()[94] < 20)
}

@MainActor private func idle(_ owner: Clipic) async throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("clipic-idle-" + UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer {
        owner.setPaused(true)
        try? fm.removeItem(at: dir)
    }
    let ok = await withCheckedContinuation { c in owner.history.open(dir) { c.resume(returning: $0) } }
    try expect(ok)
    owner.setPaused(false)
    func wakeups() throws -> task_power_info_data_t {
        var info = task_power_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
        let code = withUnsafeMutablePointer(to: &info) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_POWER_INFO), $0, &count)
            }
        }
        try expect(code == KERN_SUCCESS)
        return info
    }
    try await Task.sleep(for: .seconds(60))
    try footprint("empty60")
    let a = try wakeups()
    let start = CACurrentMediaTime()
    let cpu = clock()
    try await Task.sleep(for: .seconds(300))
    let percentage = 100 * Double(clock() - cpu) / Double(CLOCKS_PER_SEC) / (CACurrentMediaTime() - start)
    let b = try wakeups()
    print(
        "cpuPercent", percentage, "interruptWakeups", b.task_interrupt_wakeups - a.task_interrupt_wakeups,
        "platformIdleWakeups", b.task_platform_idle_wakeups - a.task_platform_idle_wakeups)
    try footprint("empty360")
    try expect(owner.history.items.isEmpty && percentage < 0.1)
}
