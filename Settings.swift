import AppKit
import Carbon.HIToolbox

final class SettingsWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    private let shortcuts: GlobalShortcuts
    private let tabs = NSSegmentedControl(labels: ["快捷键", "历史与隐私"], trackingMode: .selectOne, target: nil, action: nil)
    private let keyboardPage = NSStackView()
    private let historyPage = NSStackView()
    private let recording: NSButton
    private let status = NSTextField(wrappingLabelWithString: "")
    private let clearRecent: NSButton
    private let clearAll: NSButton
    private let feedback = NSTextField(wrappingLabelWithString: "")
    private var keys: [ShortcutAction: NSButton] = [:]
    private var resets: [ShortcutAction: NSButton] = [:]
    private var editing: ShortcutAction?
    private let instructions = "点按键位后输入新组合。按 Esc 取消。"

    init(owner: Clipic) {
        shortcuts = owner.shortcuts
        recording = NSButton(checkboxWithTitle: "记录剪贴板历史", target: owner, action: #selector(Clipic.pause))
        clearRecent = NSButton(title: "清空普通历史…", target: owner, action: #selector(Clipic.clearRecent(_:)))
        clearAll = NSButton(title: "清除全部历史…", target: owner, action: #selector(Clipic.clearAll(_:)))
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 528, height: 358),
            styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Clipic 设置"
        isReleasedWhenClosed = false
        animationBehavior = .none
        hidesOnDeactivate = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]

        let content: NSView
        if #available(macOS 26.0, *) {
            styleMask.insert(.fullSizeContentView)
            titlebarAppearsTransparent = true
            isOpaque = false
            backgroundColor = .clear
            setContentSize(NSSize(width: 528, height: 390))
            content = WindowMaterial(frame: NSRect(origin: .zero, size: frame.size), radius: 22, popoverFallback: false)
        } else {
            content = NSView()
        }
        contentView = content
        let contentTop = (contentLayoutGuide as? NSLayoutGuide)?.topAnchor ?? content.topAnchor
        tabs.target = self
        tabs.action = #selector(switchPage)
        tabs.selectedSegment = 0
        tabs.segmentStyle = .rounded
        tabs.setWidth(105, forSegment: 0)
        tabs.setWidth(105, forSegment: 1)
        let divider = NSBox()
        divider.boxType = .separator
        for view in [tabs, divider, keyboardPage, historyPage] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            tabs.topAnchor.constraint(equalTo: contentTop, constant: 16),
            tabs.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            divider.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 15),
            divider.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
        for page in [keyboardPage, historyPage] {
            page.orientation = .vertical
            page.alignment = .leading
            page.spacing = 12
            NSLayoutConstraint.activate([
                page.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 19),
                page.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
                page.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            ])
        }

        heading("全局快捷键", on: keyboardPage)
        let rows = NSStackView()
        rows.orientation = .vertical
        rows.alignment = .leading
        rows.spacing = 0
        add(rows, to: keyboardPage, fullWidth: true)
        for (index, action) in ShortcutAction.allCases.enumerated() {
            if index > 0 {
                let separator = NSBox()
                separator.boxType = .separator
                add(separator, to: rows, fullWidth: true)
            }
            let label = NSTextField(labelWithString: action.title)
            label.font = .systemFont(ofSize: 13, weight: .medium)
            let key = NSButton(title: "", target: self, action: #selector(record(_:)))
            key.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
            key.widthAnchor.constraint(equalToConstant: 132).isActive = true
            let reset = NSButton(title: "恢复默认", target: self, action: #selector(restore(_:)))
            reset.controlSize = .small
            reset.setAccessibilityLabel("恢复「\(action.title)」的默认快捷键")
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            let row = NSStackView(views: [label, spacer, key, reset])
            row.alignment = .centerY
            row.spacing = 8
            row.heightAnchor.constraint(equalToConstant: 41).isActive = true
            add(row, to: rows, fullWidth: true)
            keys[action] = key
            resets[action] = reset
        }
        feedback.textColor = .secondaryLabelColor
        feedback.font = .systemFont(ofSize: 12)
        add(feedback, to: keyboardPage, fullWidth: true)

        heading("剪贴板历史", on: historyPage)
        historyPage.addArrangedSubview(recording)
        status.textColor = .secondaryLabelColor
        add(status, to: historyPage, fullWidth: true)
        let note = NSTextField(wrappingLabelWithString: "历史保存在这台 Mac 上，未单独加密。默认保留最近 200 条普通记录，收藏不会自动删除。")
        note.textColor = .secondaryLabelColor
        add(note, to: historyPage, fullWidth: true)
        let rule = NSBox()
        rule.boxType = .separator
        add(rule, to: historyPage, fullWidth: true)
        heading("清理历史", on: historyPage)
        add(NSTextField(labelWithString: "清空普通历史会保留收藏。两种清理都保留系统剪贴板。"), to: historyPage)
        let buttons = NSStackView(views: [clearRecent, clearAll])
        buttons.spacing = 8
        historyPage.addArrangedSubview(buttons)
        switchPage()
    }

    private func add(_ view: NSView, to stack: NSStackView, fullWidth: Bool = false) {
        stack.addArrangedSubview(view)
        if fullWidth { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
    }
    private func heading(_ title: String, on page: NSStackView) {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 20, weight: .semibold)
        page.addArrangedSubview(label)
    }
    @objc private func switchPage() {
        keyboardPage.isHidden = tabs.selectedSegment != 0
        historyPage.isHidden = !keyboardPage.isHidden
        finishRecording()
    }
    func update(available: Bool, paused: Bool, message: String?) {
        recording.state = available && !paused ? .on : .off
        for button in [recording, clearRecent, clearAll] { button.isEnabled = available }
        status.stringValue = message ?? (available ? (paused ? "已暂停记录" : "正在记录") : "正在打开本地历史…")
        updateKeys()
    }
    private func updateKeys() {
        for action in ShortcutAction.allCases {
            let key = shortcuts.key(action)
            let active = shortcuts.active(action)
            let title = editing == action ? "请按新组合…" : active ? key.label : "\(key.label) · 不可用"
            keys[action]?.title = title
            keys[action]?.setAccessibilityLabel("\(action.title)，\(title)")
            keys[action]?.isEnabled = shortcuts.started
            resets[action]?.isEnabled = shortcuts.started && (key != action.standard || !active)
        }
    }
    private func finishRecording(_ message: String? = nil, error: Bool = false) {
        editing = nil
        feedback.stringValue = message ?? instructions
        feedback.textColor = error ? .systemRed : .secondaryLabelColor
        updateKeys()
    }
    @objc private func record(_ button: NSButton) {
        guard let action = keys.first(where: { $0.value === button })?.key else { return }
        editing = action
        feedback.stringValue = "正在设置「\(action.title)」。按 Esc 取消。"
        feedback.textColor = .secondaryLabelColor
        updateKeys()
    }
    @objc private func restore(_ button: NSButton) {
        guard let action = resets.first(where: { $0.value === button })?.key else { return }
        let error = shortcuts.assign(action.standard, to: action)
        finishRecording(error ?? "已恢复「\(action.title)」的默认快捷键。", error: error != nil)
    }
    func consumeRegisteredShortcut(_ action: ShortcutAction) -> Bool {
        guard isKeyWindow, let editing else { return false }
        apply(shortcuts.key(action), to: editing)
        return true
    }
    private func apply(_ key: ShortcutKey, to action: ShortcutAction) {
        if let error = shortcuts.assign(key, to: action) {
            feedback.stringValue = error + " 请重试或按 Esc。"
            feedback.textColor = .systemRed
        } else {
            finishRecording("已将「\(action.title)」设为 \(key.label)。")
        }
    }
    private func capture(_ event: NSEvent) -> Bool {
        guard let editing, event.type == .keyDown else { return false }
        if event.isARepeat { return true }
        if event.keyCode == kVK_Escape {
            finishRecording()
            return true
        }
        guard let key = ShortcutKey.from(event) else {
            feedback.stringValue = "请用 ⌘、⌃ 或 ⌥ 搭配按键，或输入 F1–F20。按 Esc 取消。"
            feedback.textColor = .systemRed
            return true
        }
        apply(key, to: editing)
        return true
    }
    func present() {
        level = .floating
        orderFrontRegardless()
        makeKeyAndOrderFront(nil)
    }

    override func resignKey() {
        if editing != nil { finishRecording() }
        super.resignKey()
        if attachedSheet == nil { level = .normal }
    }
    override func close() {
        finishRecording()
        level = .normal
        super.close()
    }
    override func sendEvent(_ event: NSEvent) {
        if !capture(event) { super.sendEvent(event) }
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if capture(event) { return true }
        if attachedSheet == nil, event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "w":
                performClose(nil)
                return true
            case ",": return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}
