import AppKit
import Carbon.HIToolbox

final class Clipic: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let history = History()
    private var sequence = 0
    private var action = Progress(totalUnitCount: 1)
    private var storageMessage: String?
    private var terminating = false
    @MainActor private lazy var updateCheck = UpdateCheck()
    private var clearingHistory = false
    private(set) var paused = false
    private var epoch = 0
    private var seen = 0
    private(set) var busy = false
    private(set) var decodingPins = 0
    private var timer: Timer?
    let shortcuts: GlobalShortcuts
    private lazy var status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private(set) var panel: HistoryPanel?
    private(set) var pins = [FloatPanel]()
    private(set) var hiddenPins = [FloatPanel.SavedPin]()
    private let defaults: UserDefaults
    private var settings: SettingsWindow?
    private let board: NSPasteboard
    private let pressureSource = DispatchSource.makeMemoryPressureSource(
        eventMask: [.normal, .warning, .critical], queue: .main)
    init(board: NSPasteboard, defaults: UserDefaults = .standard) {
        self.board = board
        self.defaults = defaults
        shortcuts = GlobalShortcuts(defaults: defaults)
        super.init()
        pressureSource.setEventHandler { [weak self] in
            guard let self else { return }
            self.respond(to: self.pressureSource.data)
        }
        pressureSource.resume()
    }
    deinit { pressureSource.cancel() }

    func respond(to event: DispatchSource.MemoryPressureEvent) {
        history.respond(to: event)
        FloatPanel.respond(to: event)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let button = status.button else { return }
        button.target = self
        button.action = #selector(clicked)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        setPaused(true)
        history.changed = { [weak self] in
            self?.storageMessage = nil
            self?.status.button?.toolTip = "Clipic · 左键查看历史，右键打开菜单"
            self?.panel?.refresh()
            self?.refreshSettings()
        }
        history.failed = { [weak self] message in
            self?.storageMessage = message
            self?.refreshSettings()
            self?.status.button?.toolTip = message
            NSSound.beep()
        }
        if !defaults.bool(forKey: "localHistoryNotice") {
            let alert = NSAlert()
            alert.messageText = "在这台 Mac 上保存剪贴板历史？"
            alert.informativeText = "文字和图片会保存在本机，未单独加密。默认保留最近 200 条普通记录，收藏不会自动删除。右键菜单栏图标可暂停记录或清除历史，清除不会改变系统剪贴板。"
            alert.addButton(withTitle: "开始记录")
            alert.addButton(withTitle: "暂时暂停")
            defaults.set(alert.runModal() != .alertFirstButtonReturn, forKey: "paused")
            defaults.set(true, forKey: "localHistoryNotice")
        }
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("app.clipic.mac", isDirectory: true)
        history.open(directory) { [weak self] success in
            guard let self else { return }
            guard success else {
                self.history.failed?("无法打开本地历史，请检查权限或其他 Clipic 实例后重启")
                return
            }
            self.sequence = self.history.items.map(\.copyOrder).max() ?? 0
            self.setPaused(defaults.bool(forKey: "paused"))
            self.panel?.refresh()
        }
        shortcuts.start { [weak self] action in
            guard let self else { return }
            if self.settings?.consumeRegisteredShortcut(action) == true { return }
            switch action {
            case .history: self.toggle()
            case .pin: self.pinCurrent()
            case .visibility: self.togglePins()
            case .passThrough: self.toggleMouse()
            }
        }
        refreshSettings()
    }

    @objc func showSettings(_ sender: Any? = nil) {
        let screen = (sender as? NSMenuItem)?.representedObject as? NSScreen ?? panel?.screen ?? pointerScreen
        let area = screen.visibleFrame
        panel?.dismiss()
        let window = settings ?? SettingsWindow(owner: self)
        if settings == nil || !area.contains(window.frame) {
            let size = window.frame.size
            window.setFrameTopLeftPoint(
                NSPoint(x: max(area.minX, area.midX - size.width / 2), y: min(area.maxY, area.midY + size.height / 2)))
        }
        settings = window
        refreshSettings()
        window.makeKeyAndOrderFront(nil)
    }

    private func refreshSettings() {
        settings?.update(available: history.persistent, paused: paused, message: storageMessage)
    }
    @MainActor @objc private func clicked() {
        if NSApp.currentEvent?.type != .rightMouseUp {
            toggle()
            return
        }
        let menu = NSMenu()
        if let storageMessage { menu.addItem(withTitle: storageMessage, action: nil, keyEquivalent: "") }
        if lastClosed != nil {
            menu.addItem(withTitle: "恢复最近关闭的贴图", action: #selector(restoreLast), keyEquivalent: "").target = self
        }
        if pins.contains(where: \.ignoresMouseEvents) || hiddenPins.contains(where: \.passThrough) {
            menu.addItem(withTitle: "关闭全部鼠标穿透", action: #selector(restoreMouse), keyEquivalent: "").target = self
            menu.addItem(.separator())
        }
        let unavailable = ShortcutAction.allCases.filter { !shortcuts.active($0) }
        if !unavailable.isEmpty {
            let labels = unavailable.map { shortcuts.key($0).label }.joined(separator: "、")
            menu.addItem(withTitle: "快捷键不可用：" + labels, action: nil, keyEquivalent: "")
        }
        func hint(_ title: String, _ action: ShortcutAction) -> String {
            shortcuts.active(action) ? "\(title)   \(shortcuts.key(action).label)" : title
        }
        for (title, action) in [
            (hint("剪贴板历史", .history), #selector(toggle)),
            (hint(lastClosed?.version == board.changeCount ? "恢复贴图" : "贴当前内容", .pin), #selector(pinCurrent)),
            (hint("隐藏 / 显示全部贴图", .visibility), #selector(togglePins)), ("关闭全部贴图", #selector(closePins)),
            (paused ? "恢复记录" : "暂停记录", #selector(pause)),
        ] {
            menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
        }
        let settingsItem = menu.addItem(withTitle: "设置…", action: #selector(showSettings), keyEquivalent: ",")
        settingsItem.target = self
        settingsItem.representedObject = pointerScreen
        if history.persistent {
            menu.addItem(.separator())
            menu.addItem(withTitle: "清空普通历史…", action: #selector(clearRecent), keyEquivalent: "").target = self
            menu.addItem(withTitle: "清除全部历史…", action: #selector(clearAll), keyEquivalent: "").target = self
        }
        menu.addItem(.separator())
        let update = menu.addItem(withTitle: "检查更新…", action: #selector(checkForUpdates), keyEquivalent: "")
        update.target = self
        if updateCheck.running {
            update.title = "正在检查更新…"
            update.action = nil
        }
        menu.addItem(withTitle: "退出 Clipic", action: #selector(quit), keyEquivalent: "").target = self
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
    @MainActor @objc private func checkForUpdates() {
        Task { @MainActor in await updateCheck.check() }
    }
    @objc private func quit() { NSApp.terminate(nil) }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        terminating = true
        timer?.invalidate()
        epoch += 1
        action.cancel()
        history.drain { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    @objc func clearRecent(_ sender: Any?) { clearHistory(all: false, from: (sender as? NSView)?.window) }
    @objc func clearAll(_ sender: Any?) { clearHistory(all: true, from: (sender as? NSView)?.window) }
    private func clearHistory(all: Bool, from window: NSWindow?) {
        guard history.persistent, !clearingHistory, window?.attachedSheet == nil else { return }
        clearingHistory = true
        let alert = NSAlert()
        let saved = history.items.filter(\.favorite).count
        alert.messageText = all ? "清除全部历史和收藏？" : "清空普通历史？"
        alert.informativeText =
            "将删除 \(history.items.count - saved) 条普通记录" + (all ? "和 \(saved) 条收藏，关闭所有贴图并移除恢复记录。" : "，保留收藏和独立贴图。")
            + "系统剪贴板不会改变。此操作无法撤销。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "确认清除").hasDestructiveAction = true
        if let window {
            alert.beginSheetModal(for: window) { [weak self] response in
                self?.finishClearConfirmation(all: all, response: response)
            }
        } else {
            finishClearConfirmation(all: all, response: alert.runModal())
        }
    }
    private func finishClearConfirmation(all: Bool, response: NSApplication.ModalResponse) {
        guard response == .alertSecondButtonReturn else {
            clearingHistory = false
            return
        }
        epoch += 1
        action.cancel()
        history.cancelCaptures()
        seen = board.changeCount
        panel?.dismiss()
        history.change(.clear(all)) { [weak self] success in
            guard let self else { return }
            self.clearingHistory = false
            if success && all { self.closePins() }
        }
    }
    @objc func pause() {
        guard history.persistent else {
            NSSound.beep()
            return
        }
        setPaused(!paused)
        defaults.set(paused, forKey: "paused")
        panel?.refresh()
    }
    func setPaused(_ value: Bool) {
        epoch += 1
        paused = value
        refreshSettings()
        if value {
            history.cancelCaptures()
            action.cancel()
            lastClosed = nil
            cancelPendingPin()
        }
        timer?.invalidate()
        status.button?.image = NSImage(
            systemSymbolName: value ? "pause.circle" : "clipboard", accessibilityDescription: "Clipic")
        status.button?.toolTip = "Clipic · 左键查看历史，右键打开菜单"
        guard !paused else { return }
        seen = board.changeCount
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
        timer?.tolerance = 0.1
    }
    private func nextOrder() -> Int {
        sequence = max(sequence, history.items.map(\.copyOrder).max() ?? 0) + 1
        return sequence
    }
    func poll() {
        guard !terminating, !paused, !busy, board.changeCount != seen else { return }
        seen = board.changeCount
        let ticket = epoch
        let order = nextOrder()
        guard let snapshot = Clip.capture(board) else { return }
        busy = true
        DispatchQueue.global(qos: .utility).async {
            let clip = Clip.decode(snapshot)
            DispatchQueue.main.async {
                self.busy = false
                guard self.epoch == ticket, let clip else { return }
                self.history.insert(clip, order: order)
                if !self.history.persistent { self.panel?.refresh() }
            }
        }
    }
    func use(_ entry: Clip, asPin: Bool) {
        action.cancel()
        action = Progress(totalUnitCount: 1)
        if asPin, let loaded = retainedClip(entry.id) {
            pin(loaded)
            return
        }
        let version = board.changeCount
        let request = pinRequest
        history.load(entry, ticket: action) { [weak self] clip in
            guard let self, let clip else { return }
            if asPin {
                if request == self.pinRequest { self.pin(clip) }
            } else if self.board.changeCount == version {
                self.copy(clip)
            } else {
                NSSound.beep()
            }
        }
    }
    func copy(_ clip: Clip) {
        action.cancel()
        guard clip.write(to: board) else {
            NSSound.beep()
            return
        }
        seen = board.changeCount
        if !paused && !terminating { history.insert(clip, order: nextOrder()) }
    }
    @objc func toggle() {
        if let panel, panel.isVisible {
            panel.dismiss()
            return
        }
        let window = HistoryPanel(self)
        panel = window
        window.delegate = self
        window.present(at: NSEvent.mouseLocation)
        DispatchQueue.main.async { [weak self] in self?.poll() }
    }
    // 同一时刻只有一个搜索框，沿用输入上下文，避免反复创建输入法菜单。
    private lazy var searchEditor: NSTextView = {
        let editor = NSTextView()
        editor.isFieldEditor = true
        editor.isRichText = false
        editor.allowsUndo = false
        return editor
    }()
    func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? {
        guard let history = sender as? HistoryPanel, client as? NSTextField === history.search else { return nil }
        return searchEditor
    }
    func windowDidChangeBackingProperties(_ notification: Notification) {
        (notification.object as? FloatPanel)?.refreshBacking()
    }
    func windowDidResignKey(_ notification: Notification) {
        if let window = notification.object as? HistoryPanel, window === panel { window.dismiss() }
    }
    private var pinRequest = 0

    private var lastClosed: (pin: FloatPanel.SavedPin, version: Int)?

    @objc func restoreLast() {
        guard let saved = lastClosed?.pin else { return }
        lastClosed = nil
        pin(saved.clip, restoring: saved)
    }

    @objc func pinCurrent() {
        if lastClosed?.version == board.changeCount {
            restoreLast()
            return
        }
        readForPin(replacing: nil)
    }

    func replace(_ window: FloatPanel) { readForPin(replacing: window) }

    private func retainedClip(_ id: UUID) -> Clip? {
        if let clip = pins.first(where: { $0.clip.id == id })?.clip { return clip }
        if let clip = hiddenPins.first(where: { $0.clip.id == id })?.clip { return clip }
        if let clip = lastClosed?.pin.clip, clip.id == id { return clip }
        return nil
    }

    private func readForPin(replacing window: FloatPanel?) {
        guard decodingPins == 0, let snapshot = Clip.capture(board) else {
            NSSound.beep()
            return
        }
        if snapshot.type == .string, let text = Clip.decode(snapshot) {
            pin(text, replacing: window)
            return
        }
        pinRequest += 1
        let request = pinRequest
        let restorable = !paused
        decodingPins += 1
        // changeCount 不是内容标识。只比对在用的同类型同长度源，字节核对不阻塞主线程。
        var ids = Set<UUID>()
        let candidates = (pins.map(\.clip) + hiddenPins.map(\.clip) + [lastClosed?.pin.clip].compactMap { $0 }).filter {
            $0.type == snapshot.type && $0.data.count == snapshot.data.count && ids.insert($0.id).inserted
        }
        let work = DispatchWorkItem { [weak self] in
            let image = candidates.first { $0.data == snapshot.data } ?? Clip.decode(snapshot)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.decodingPins -= 1
                guard request == self.pinRequest else { return }
                guard let image else {
                    NSSound.beep()
                    return
                }
                self.pin(image, replacing: window, restorable: restorable)
            }
        }
        DispatchQueue.global(qos: .userInitiated).async(execute: work)
    }

    func pin(
        _ clip: Clip, replacing old: FloatPanel? = nil, restoring saved: FloatPanel.SavedPin? = nil,
        restorable: Bool = true
    ) {
        if let old, !pins.contains(where: { $0 === old }) || !old.isVisible { return }
        let clip = retainedClip(clip.id) ?? clip
        var ids = Set<UUID>()
        let live = pins.filter { $0 !== old }.map(\.clip) + hiddenPins.map(\.clip) + [clip]
        let size = live.reduce(0) { $0 + (ids.insert($1.id).inserted ? $1.data.count : 0) }
        let budget = 64 * 1024 * 1024
        guard size <= budget else {
            NSSound.beep()
            return
        }
        if let previous = lastClosed?.pin.clip, !ids.contains(previous.id), size + previous.data.count > budget {
            lastClosed = nil
        }
        let window = FloatPanel(clip)
        window.canRestore = restorable && !paused
        window.delegate = self
        if let saved { window.restore(saved) }
        if let old {
            let origin = CGPoint(
                x: old.contentRectOnScreen.minX, y: old.contentRectOnScreen.maxY - window.contentRectOnScreen.height)
            window.relocate(to: origin, on: old.screen ?? pointerScreen)
            window.alphaValue = old.alphaValue
            old.discard()
        }
        pins.append(window)
        window.show()
    }
    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? HistoryPanel, window === panel {
            searchEditor.string = ""
            panel = nil
            return
        }
        guard let window = notification.object as? FloatPanel else { return }
        if !window.discarded && window.canRestore && !paused { lastClosed = (window.saved, board.changeCount) }
        pins.removeAll { $0 === window }
    }
    func toggleMouse() {
        let point = NSEvent.mouseLocation
        guard
            let target = NSApp.orderedWindows.first(where: { w in
                w.isVisible && w.frame.contains(point) && pins.contains(where: { $0 === w })
            }) as? FloatPanel
        else {
            restoreMouse()
            return
        }
        if target.ignoresMouseEvents { target.ignoresMouseEvents = false } else { target.enablePassThrough() }
    }
    @objc func restoreMouse() {
        for pin in pins { pin.ignoresMouseEvents = false }
        for i in hiddenPins.indices { hiddenPins[i].passThrough = false }
    }
    @objc func togglePins() {
        cancelPendingPin()
        if pins.isEmpty {
            let snapshots = hiddenPins
            hiddenPins.removeAll()
            for pin in snapshots { self.pin(pin.clip, restoring: pin) }
        } else {
            // 只保留状态，不让不可见窗口继续持有渲染表面。
            for window in pins {
                hiddenPins.append(window.saved)
                window.discard()
            }
        }
    }
    private func cancelPendingPin() {
        pinRequest += 1
        // 让已派发的任务完成并核对代次；即使取消也必须收到完成回调。
    }
    @objc func closePins() {
        cancelPendingPin()
        lastClosed = nil
        hiddenPins.removeAll()
        for window in pins { window.discard() }
    }
}

let app = NSApplication.shared
#if TILE_WINDOWS
    MainActor.assumeIsolated { startTileWindows() }
#elseif PANEL_BENCH
    MainActor.assumeIsolated { startPanelBenchmark() }
#else
    if CommandLine.arguments.contains("--large-fixtures") {
        MainActor.assumeIsolated { Benchmark.largeFixtures() }
    } else if CommandLine.arguments.contains("--fixture") {
        MainActor.assumeIsolated {
            let image = Benchmark.fixture()
            if CommandLine.arguments.contains("--tiff") {
                FileHandle.standardOutput.write(
                    NSBitmapImageRep(data: image)!.tiffRepresentation(using: .none, factor: 1)!)
            } else {
                FileHandle.standardOutput.write(image)
            }
        }
    } else if CommandLine.arguments.contains(where: { ["--bench", "--storage-ui", "--large-images"].contains($0) }) {
        Task { @MainActor in
            do {
                if CommandLine.arguments.contains("--large-images") {
                    try await Benchmark().largeImages()
                } else if CommandLine.arguments.contains("--storage-ui") {
                    try await Benchmark().storageUI()
                } else {
                    try await Benchmark().start()
                }
                exit(0)
            } catch {
                print("基准中止：\(error)")
                exit(1)
            }
        }
        app.run()
    } else if CommandLine.arguments.contains("--check") {
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in check() }
        app.run()
    } else {
        let delegate = Clipic(board: .general)
        app.delegate = delegate
        app.run()
    }
#endif
