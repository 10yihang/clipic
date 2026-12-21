import AppKit
import Carbon.HIToolbox

private final class HistoryTable: NSTableView {
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let index = row(at: point)
        if index >= 0, let panel = window as? HistoryPanel,
            panel.isHeading(index, offset: point.y - rect(ofRow: index).minY)
        {
            return
        }
        super.mouseDown(with: event)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let index = row(at: point)
        guard index >= 0, let panel = window as? HistoryPanel else { return nil }
        return panel.itemMenu(at: index, offset: point.y - rect(ofRow: index).minY)
    }
}

private final class ClipCell: NSTableCellView {
    override var isFlipped: Bool { true }
    let heading = NSTextField(labelWithString: "")
    let disclosure = NSButton()
    let pin = NSButton()
    let shortcut = NSTextField(labelWithString: "")

    var thumbnailRequest: Progress?
    func setSelected(_ selected: Bool) {
        pin.isHidden = !selected
        textField?.frame.size.width = selected ? 178 : 242
        textField?.font = .systemFont(ofSize: 13, weight: selected ? .medium : .regular)
        shortcut.textColor = selected ? .labelColor : .secondaryLabelColor
    }
}

private final class HistoryRow: NSTableRowView {
    override var isSelected: Bool {
        didSet {
            guard numberOfColumns > 0 else { return }
            (view(atColumn: 0) as? ClipCell)?.setSelected(isSelected)
        }
    }
    override func drawSelection(in dirtyRect: NSRect) {
        let header =
            numberOfColumns > 0 && (view(atColumn: 0) as? ClipCell)?.heading.isHidden == false ? CGFloat(24) : 0
        let rect = bounds.divided(atDistance: header, from: isFlipped ? .minYEdge : .maxYEdge).remainder
        NSColor.controlAccentColor.withAlphaComponent(
            NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.34 : 0.19
        ).setFill()
        NSBezierPath(roundedRect: rect.insetBy(dx: 1, dy: 1), xRadius: 9, yRadius: 9).fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

final class HistoryPanel: NSPanel, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    let search = NSTextField()
    let table: NSTableView = HistoryTable()
    private let clearQuery = NSButton()
    private var returnToList = false
    private let empty = NSTextField(labelWithString: "")
    private var rows = [Clip]()
    private var expanded = false
    private var favoriteCount = 0
    private var loading = false
    private var resumePreview = false
    private let emptyIcon = NSImageView()
    private let emptyHint = NSTextField(labelWithString: "")
    private var preview: FloatPanel?
    private var previewRequest: Progress?
    private var searchRequest = Progress(totalUnitCount: 1)
    private var previewing: Bool { resumePreview || preview != nil || previewRequest != nil }
    private let app: Clipic
    private let scroll = NSScrollView()
    private var outsideClick: Any?
    private var closing = false
    private var actions = [NSButton]()
    override var canBecomeKey: Bool { true }
    var selected: Clip? { rows.indices.contains(table.selectedRow) ? rows[table.selectedRow] : nil }

    init(_ app: Clipic) {
        self.app = app
        let bounds = NSRect(x: 0, y: 0, width: 352, height: 410)
        super.init(contentRect: bounds, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        animationBehavior = .none
        level = .popUpMenu
        hidesOnDeactivate = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        let base = WindowMaterial(frame: bounds, radius: 17, popoverFallback: true)
        contentView = base
        let magnifier = NSImageView(frame: NSRect(x: 17, y: 377, width: 17, height: 17))
        magnifier.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        magnifier.contentTintColor = .secondaryLabelColor
        magnifier.autoresizingMask = .minYMargin
        base.addSubview(magnifier)
        search.frame = NSRect(x: 40, y: 374, width: 262, height: 22)
        search.usesSingleLineMode = true
        search.setAccessibilityLabel("搜索剪贴板")
        search.autoresizingMask = .minYMargin
        search.isBordered = false
        search.drawsBackground = false
        search.focusRingType = .none
        search.font = .systemFont(ofSize: 14)
        clearQuery.title = "清除"
        clearQuery.isBordered = false
        clearQuery.font = .systemFont(ofSize: 12, weight: .medium)
        clearQuery.contentTintColor = .secondaryLabelColor
        clearQuery.frame = NSRect(x: 264, y: 370, width: 44, height: 28)
        clearQuery.autoresizingMask = .minYMargin
        clearQuery.toolTip = "清除搜索"
        clearQuery.setAccessibilityLabel("清除搜索")
        clearQuery.target = self
        clearQuery.action = #selector(clearSearch)
        clearQuery.isHidden = true
        base.addSubview(clearQuery)
        let done = NSButton(
            image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "关闭历史")!, target: self,
            action: #selector(dismiss))
        done.isBordered = false
        done.frame = NSRect(x: 311, y: 370, width: 28, height: 28)
        done.contentTintColor = .secondaryLabelColor
        done.autoresizingMask = .minYMargin
        done.toolTip = "关闭历史 (Esc)"
        base.addSubview(done)
        for y in [39, 362] {
            let rule = NSBox(frame: NSRect(x: 14, y: y, width: 324, height: 1))
            rule.boxType = .separator
            rule.autoresizingMask = y == 39 ? .maxYMargin : .minYMargin
            base.addSubview(rule)
        }
        search.delegate = self
        base.addSubview(search)
        scroll.frame = NSRect(x: 7, y: 45, width: 338, height: 312)
        scroll.autoresizingMask = .height
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScroller?.controlSize = .small
        scroll.autohidesScrollers = true
        table.frame = scroll.contentView.bounds
        table.headerView = nil
        table.backgroundColor = .clear
        table.style = .fullWidth
        table.rowHeight = 34
        table.focusRingType = .none
        table.intercellSpacing = .zero
        let col = NSTableColumn(identifier: .init("history"))
        col.width = 336
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(doubleClickRow)
        scroll.documentView = table
        base.addSubview(scroll)
        empty.frame = NSRect(x: 10, y: 193, width: 328, height: 22)
        empty.autoresizingMask = [.minYMargin, .maxYMargin]
        empty.alignment = .center
        empty.font = .systemFont(ofSize: 14, weight: .medium)
        emptyIcon.contentTintColor = .secondaryLabelColor
        emptyHint.font = .systemFont(ofSize: 12)
        emptyHint.textColor = .secondaryLabelColor
        emptyHint.alignment = .center
        base.addSubview(emptyIcon)
        base.addSubview(emptyHint)
        base.addSubview(empty)
        for (i, pair) in [("预览", #selector(look)), ("贴图  ⌘P", #selector(pin)), ("复制  ↩", #selector(copyItem))]
            .enumerated()
        {
            let button = NSButton(title: pair.0, target: self, action: pair.1)
            button.frame = NSRect(x: 8 + i * 101, y: 7, width: 97, height: 26)
            button.isBordered = false
            button.font = .systemFont(ofSize: 12, weight: .regular)
            button.image = NSImage(
                systemSymbolName: ["eye", "rectangle.on.rectangle", "doc.on.doc"][i], accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
            if i == 1 { button.image = nil }
            button.imagePosition = .imageLeft
            button.imageHugsTitle = true
            button.setAccessibilityLabel(["切换预览", "贴到桌面", "复制所选记录"][i])
            button.contentTintColor = .secondaryLabelColor
            actions.append(button)
            base.addSubview(button)
        }
        let settings = NSButton(
            image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: "设置")!,
            target: app, action: #selector(Clipic.showSettings))
        settings.frame = NSRect(x: 317, y: 7, width: 27, height: 26)
        settings.isBordered = false
        settings.contentTintColor = .secondaryLabelColor
        settings.toolTip = "设置 (⌘,)"
        settings.setAccessibilityLabel("设置")
        base.addSubview(settings)
    }

    func present(at point: NSPoint) {
        let area = pointerScreen.visibleFrame
        search.stringValue = ""
        updateSearchControls()
        let initial = app.history.results("")
        let first = visibleRows(initial)
        let listHeight = first.prefix(7).enumerated().reduce(CGFloat(0)) { sum, pair in
            sum
                + heightFor(
                    pair.element, header: pair.offset == 0 || first[pair.offset - 1].favorite != pair.element.favorite)
        }
        let height = min(410, area.height, max(140, listHeight) + 98)
        setContentSize(NSSize(width: frame.width, height: height))
        setFrameOrigin(
            NSPoint(
                x: max(area.minX, min(point.x - frame.width / 2, area.maxX - frame.width)),
                y: max(area.minY, min(point.y, area.maxY) - frame.height)))
        display(initial, old: nil, reset: true)
        initialFirstResponder = search
        makeKeyAndOrderFront(nil)
        makeFirstResponder(search)
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.dismiss()
        }
    }

    private var spacePreviews: Bool {
        firstResponder === table || scroll.isHidden && returnToList || search.stringValue.isEmpty
    }

    private func updateHint() {
        let title = previewing ? "收起  Esc" : spacePreviews ? "预览  空格" : "预览"
        if actions.first?.title != title { actions.first?.title = title }
    }
    @discardableResult override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let changed = super.makeFirstResponder(responder)
        if changed { updateHint() }
        return changed
    }
    private func focusSearch() {
        returnToList = false
        stopPreview()
        makeFirstResponder(search)
        search.currentEditor()?.selectAll(nil)
    }
    @objc private func clearSearch() {
        focusSearch()
        search.stringValue = ""
        refresh(reset: true)
    }
    private func updateSearchControls() {
        clearQuery.isHidden = search.stringValue.isEmpty
        search.frame.size.width = clearQuery.isHidden ? 262 : 220
    }
    @objc func dismiss() { close() }

    private func finishSelection(_ entry: Clip) {
        dismiss()
        app.use(entry, asPin: false)
    }

    override func close() {
        guard !closing else { return }
        closing = true
        defer { closing = false }
        if let outsideClick {
            NSEvent.removeMonitor(outsideClick)
            self.outsideClick = nil
        }
        if search.currentEditor() != nil { endEditing(for: search) }
        search.stringValue = ""
        searchRequest.cancel()
        returnToList = false
        stopPreview()
        orderOut(nil)
        super.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let child = notification.object as? FloatPanel, child === preview else { return }
        removeChildWindow(child)
        preview = nil
        scroll.isHidden = false
        if returnToList && !loading && isKeyWindow { makeFirstResponder(table) }
        returnToList = false
        updateHint()
    }

    func refresh(reset: Bool = false) {
        updateSearchControls()
        updateHint()
        searchRequest.cancel()
        searchRequest = Progress(totalUnitCount: 1)
        if app.history.persistent && !search.stringValue.isEmpty && reset {
            loading = true
            let reopen = previewing
            stopPreview()
            resumePreview = reopen
            rows = []
            table.reloadData()
            for action in actions { action.isEnabled = false }
            for view in [empty, emptyHint, emptyIcon] { view.isHidden = true }
        }
        app.history.search(search.stringValue, ticket: searchRequest) { [weak self] results in
            guard let self else { return }
            // 等待后台搜索时仍可移动选择，以回调发生时的记录为准。
            self.display(results ?? [], old: reset ? nil : self.selected?.id, reset: reset)
            if results == nil {
                self.empty.stringValue = "无法搜索历史"
                self.emptyHint.stringValue = "请重新输入关键词"
            }
        }
    }

    private func display(_ results: [Clip], old: UUID?, reset: Bool) {
        loading = true
        favoriteCount = results.prefix(while: { $0.favorite }).count
        rows = visibleRows(results)
        search.placeholderString = app.paused ? "已暂停记录 · 搜索历史" : "搜索剪贴板"
        let blank = search.stringValue.isEmpty
        empty.stringValue = blank ? (app.paused ? "已暂停记录" : "暂无剪贴板历史") : "没有匹配的记录"
        emptyHint.stringValue = blank ? (app.paused ? "从菜单栏恢复记录" : "复制文字或图片后，会显示在这里") : "试试更短的关键词"
        emptyIcon.image = NSImage(
            systemSymbolName: blank ? "clipboard" : "magnifyingglass", accessibilityDescription: nil)
        let center = scroll.frame.midY
        emptyIcon.frame = NSRect(x: 161, y: center + 13, width: 30, height: 30)
        empty.frame = NSRect(x: 12, y: center - 16, width: 328, height: 20)
        emptyHint.frame = NSRect(x: 12, y: center - 37, width: 328, height: 18)
        for view in [empty, emptyHint, emptyIcon] { view.isHidden = !rows.isEmpty }
        for action in actions { action.isEnabled = !rows.isEmpty }
        let wasPreviewing = previewing
        table.reloadData()
        if !rows.isEmpty {
            let i = rows.firstIndex { $0.id == old } ?? 0
            table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
            if reset || !table.visibleRect.intersects(table.rect(ofRow: i)) { table.scrollRowToVisible(i) }
        }
        loading = false
        if wasPreviewing { updatePreview() }
    }

    private func visibleRows(_ all: [Clip]) -> [Clip] {
        guard !expanded, search.stringValue.isEmpty else { return all }
        let count = all.prefix(while: { $0.favorite }).count
        guard count > 3 else { return all }
        return Array(all.prefix(3)) + all.dropFirst(count)
    }
    private func hasHeading(_ row: Int) -> Bool {
        row == 0 || (search.stringValue.isEmpty && rows[row - 1].favorite != rows[row].favorite)
    }
    private func heightFor(_ clip: Clip, header: Bool) -> CGFloat {
        (clip.type == .string ? 34 : 44) + (header ? 24 : 0)
    }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        heightFor(rows[row], header: hasHeading(row))
    }
    @objc private func toggleFavorites() {
        expanded.toggle()
        refresh()
        if selected != nil { table.scrollRowToVisible(table.selectedRow) }
    }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { HistoryRow() }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("clip")
        let cell: ClipCell
        if let cached = tableView.makeView(withIdentifier: id, owner: self) as? ClipCell {
            cell = cached
        } else {
            cell = ClipCell(frame: NSRect(x: 0, y: 0, width: 336, height: 35))
            cell.identifier = id
            let icon = NSImageView(frame: NSRect(x: 7, y: 5, width: 28, height: 25))
            let title = NSTextField(labelWithString: "")
            title.frame = NSRect(x: 42, y: 8, width: 222, height: 19)
            title.lineBreakMode = .byTruncatingTail
            cell.pin.target = self
            cell.pin.action = #selector(pinRow(_:))
            cell.heading.font = .systemFont(ofSize: 11, weight: .semibold)
            cell.heading.textColor = .secondaryLabelColor
            cell.heading.frame = NSRect(x: 12, y: 4, width: 170, height: 16)
            cell.disclosure.frame = NSRect(x: 210, y: 1, width: 115, height: 22)
            cell.disclosure.isBordered = false
            cell.disclosure.font = .systemFont(ofSize: 11, weight: .medium)
            cell.disclosure.contentTintColor = .secondaryLabelColor
            cell.disclosure.target = self
            cell.disclosure.action = #selector(toggleFavorites)
            cell.addSubview(cell.heading)
            cell.addSubview(cell.disclosure)
            cell.pin.title = "贴图"
            cell.pin.font = .systemFont(ofSize: 11, weight: .medium)
            cell.pin.imagePosition = .imageLeft
            cell.pin.imageHugsTitle = true
            cell.pin.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .medium))
            cell.pin.setAccessibilityLabel("贴到桌面")
            cell.pin.wantsLayer = true
            cell.pin.layer?.cornerRadius = 6
            cell.pin.layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.09).cgColor
            cell.pin.isBordered = false
            cell.pin.contentTintColor = .labelColor
            cell.pin.toolTip = "贴到桌面 (⌘P)"
            cell.shortcut.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            cell.shortcut.textColor = .secondaryLabelColor
            cell.shortcut.alignment = .right
            cell.addSubview(icon)
            cell.addSubview(title)
            cell.addSubview(cell.pin)
            cell.addSubview(cell.shortcut)
            cell.imageView = icon
            cell.textField = title
        }
        let entry = rows[row]
        let header = hasHeading(row)
        cell.heading.isHidden = !header
        cell.heading.stringValue = search.stringValue.isEmpty ? (entry.favorite ? "收藏" : "最近复制") : "搜索结果"
        cell.disclosure.isHidden = !(header && entry.favorite && favoriteCount > 3 && search.stringValue.isEmpty)
        if !cell.disclosure.isHidden {
            cell.disclosure.title = expanded ? "收起" : "全部 \(favoriteCount) 条"
            cell.disclosure.image = NSImage(
                systemSymbolName: expanded ? "chevron.up" : "chevron.down", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .semibold))
            cell.disclosure.imagePosition = .imageTrailing
            cell.disclosure.imageHugsTitle = true
            cell.disclosure.toolTip = "展开或收起收藏 (⌘⇧F)"
        }
        let mid = heightFor(entry, header: header) / 2 + (header ? 12 : 0)
        cell.imageView?.frame =
            entry.type == .string
            ? NSRect(x: 11, y: mid - 9, width: 18, height: 18) : NSRect(x: 5, y: mid - 15, width: 32, height: 30)
        cell.textField?.frame = NSRect(x: 40, y: mid - 9, width: 234, height: 19)
        cell.shortcut.frame = NSRect(x: 286, y: mid - 8, width: 35, height: 17)
        cell.pin.frame = NSRect(x: 225, y: mid - 11, width: 56, height: 22)
        cell.setSelected(tableView.isRowSelected(row))
        cell.shortcut.stringValue = row < 9 ? "⌘\(row + 1)" : ""
        let title = entry.title.prefix(160).replacingOccurrences(of: "\n", with: " ")
        let prefix = entry.favorite && entry.type != .string ? "★ " : ""
        let query = search.stringValue
        if query.isEmpty {
            cell.textField?.stringValue = prefix + title
        } else {
            let label = NSMutableAttributedString(string: prefix + title)
            if let range = title.range(of: query, options: .caseInsensitive, locale: .current) {
                let match = NSRange(range, in: title)
                let start = match.location + prefix.utf16.count
                // 长标题把首个命中带到可见区域，原始记录保持不变。
                let position = title.distance(from: title.startIndex, to: range.lowerBound)
                let highlight =
                    NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
                    ? NSColor.findHighlightColor : NSColor.systemYellow.withAlphaComponent(0.68)
                label.addAttributes(
                    [.backgroundColor: highlight, .foregroundColor: NSColor.black],
                    range: NSRange(location: start, length: match.length))
                if position > 10 {
                    let cut = title.index(range.lowerBound, offsetBy: -6)
                    let removed = title[..<cut].utf16.count
                    label.replaceCharacters(in: NSRange(location: prefix.utf16.count, length: removed), with: "…")
                }
            } else if entry.type == .string {
                label.insert(
                    NSAttributedString(string: "正文匹配 · ", attributes: [.foregroundColor: NSColor.secondaryLabelColor]),
                    at: 0)
            }
            cell.textField?.attributedStringValue = label
        }
        if entry.type != .string { cell.imageView?.wantsLayer = true }
        cell.imageView?.layer?.cornerRadius = entry.type == .string ? 0 : 4
        cell.imageView?.layer?.masksToBounds = entry.type != .string
        cell.thumbnailRequest?.cancel()
        if let image = entry.thumbnail {
            cell.imageView?.contentTintColor = nil
            cell.imageView?.image = NSImage(cgImage: image, size: .zero)
        } else {
            if entry.type != .string {
                let request = Progress(totalUnitCount: 1)
                cell.thumbnailRequest = request
                cell.imageView?.image = NSImage(systemSymbolName: "photo", accessibilityDescription: "图片")
                cell.imageView?.contentTintColor = nil
                app.history.thumbnail(entry.id, ticket: request) { [weak cell] image in
                    cell?.imageView?.image = NSImage(cgImage: image, size: .zero)
                }
                return cell
            }
            let link = title.hasPrefix("https://") || title.hasPrefix("http://")
            let symbol = entry.favorite ? "star.fill" : (link ? "link" : "text.alignleft")
            cell.imageView?.contentTintColor = entry.favorite ? .systemOrange : .secondaryLabelColor
            cell.imageView?.image = NSImage(
                systemSymbolName: symbol, accessibilityDescription: entry.favorite ? "收藏" : (link ? "链接" : "文字"))
        }
        return cell
    }

    func controlTextDidChange(_ obj: Notification) {
        returnToList = false
        refresh(reset: true)
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        if !loading && previewing { updatePreview() }
    }

    fileprivate func isHeading(_ row: Int, offset: CGFloat) -> Bool {
        rows.indices.contains(row) && hasHeading(row) && offset < 24
    }
    fileprivate func itemMenu(at row: Int, offset: CGFloat) -> NSMenu? {
        guard rows.indices.contains(row), !isHeading(row, offset: offset) else { return nil }
        let entry = rows[row]
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = entry.id
        }
        add("复制", #selector(menuCopy))
        add("贴到桌面", #selector(menuPin))
        add("预览", #selector(menuPreview))
        menu.addItem(.separator())
        if entry.favorite {
            add("取消收藏", #selector(menuUnfavorite))
        } else {
            add("收藏", #selector(menuFavorite))
            add("删除", #selector(menuDelete))
        }
        return menu
    }
    private func targetEntry(_ item: NSMenuItem) -> Clip? {
        guard isVisible, let id = item.representedObject as? UUID, let entry = rows.first(where: { $0.id == id }),
            app.history.items.contains(where: { $0.id == id && $0.favorite == entry.favorite })
        else { return nil }
        return entry
    }
    @objc private func menuCopy(_ item: NSMenuItem) {
        guard let entry = targetEntry(item) else { return }
        dismiss()
        app.use(entry, asPin: false)
    }
    @objc private func menuPin(_ item: NSMenuItem) {
        guard let entry = targetEntry(item) else { return }
        dismiss()
        app.use(entry, asPin: true)
    }
    @objc private func menuPreview(_ item: NSMenuItem) {
        guard let entry = targetEntry(item), let i = rows.firstIndex(where: { $0.id == entry.id }) else { return }
        stopPreview()
        table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        table.scrollRowToVisible(i)
        updatePreview()
    }
    @objc private func menuFavorite(_ item: NSMenuItem) {
        if let entry = targetEntry(item), !entry.favorite { app.history.change(.favorite(entry.id, !entry.favorite)) }
    }
    @objc private func menuUnfavorite(_ item: NSMenuItem) {
        if let entry = targetEntry(item), entry.favorite { app.history.change(.favorite(entry.id, !entry.favorite)) }
    }
    @objc private func menuDelete(_ item: NSMenuItem) {
        if let entry = targetEntry(item), !entry.favorite { app.history.change(.delete(entry.id)) }
    }
    @objc private func pinRow(_ sender: NSButton) {
        let row = table.row(for: sender)
        guard rows.indices.contains(row) else { return }
        let entry = rows[row]
        dismiss()
        app.use(entry, asPin: true)
    }
    @objc func pin() {
        guard let entry = selected else { return }
        dismiss()
        app.use(entry, asPin: true)
    }
    @objc private func doubleClickRow() {
        guard rows.indices.contains(table.clickedRow), table.selectedRow == table.clickedRow else { return }
        copyItem()
    }
    @objc func copyItem() {
        guard let entry = selected else { return }
        finishSelection(entry)
    }
    @objc func look() {
        if previewing { stopPreview() } else { updatePreview() }
    }
    private func updatePreview() {
        if let preview, preview.clip.id == selected?.id { return }
        stopPreview()
        guard !loading, let selected else { return }
        let request = Progress(totalUnitCount: 1)
        previewRequest = request
        updateHint()
        app.history.load(selected, ticket: request) { [weak self] clip in
            guard let self, self.previewRequest === request else { return }
            self.previewRequest = nil
            guard let clip, self.selected?.id == clip.id else {
                self.updateHint()
                return
            }
            self.showPreview(clip)
        }
    }
    private func stopPreview() {
        resumePreview = false
        previewRequest?.cancel()
        previewRequest = nil
        preview?.close()
        updateHint()
    }
    static func previewPlacement(_ size: CGSize, beside frame: CGRect, inside slot: CGRect, area: CGRect) -> (
        frame: CGRect, inline: Bool
    ) {
        let right = frame.maxX + 8
        let left = frame.minX - size.width - 8
        if size.height <= area.height, right + size.width <= area.maxX || left >= area.minX {
            let x = right + size.width <= area.maxX ? right : left
            let y = max(area.minY, min(frame.midY - size.height / 2, area.maxY - size.height))
            return (CGRect(origin: CGPoint(x: x, y: y), size: size), false)
        }
        let ratio = min(1, slot.width / size.width, slot.height / size.height)
        let w = floor(size.width * ratio)
        let h = floor(size.height * ratio)
        return (CGRect(x: floor(slot.midX - w / 2), y: floor(slot.midY - h / 2), width: w, height: h), true)
    }
    #if PANEL_BENCH
        var previewArea: CGRect?
    #endif
    private func showPreview(_ clip: Clip) {
        let panel = FloatPanel(clip, preview: true)
        #if PANEL_BENCH
            let area = previewArea ?? (screen ?? pointerScreen).visibleFrame
        #else
            let area = (screen ?? pointerScreen).visibleFrame
        #endif
        let slot = convertToScreen(scroll.convert(scroll.bounds.insetBy(dx: 5, dy: 5), to: nil))
        let placement = Self.previewPlacement(panel.frame.size, beside: frame, inside: slot, area: area)
        if placement.inline {
            if firstResponder === table {
                returnToList = true
                makeFirstResponder(search)
            }
            scroll.isHidden = true
        }
        panel.setFrame(placement.frame, display: false)
        preview = panel
        panel.delegate = self
        addChildWindow(panel, ordered: .above)
        panel.show()
        updateHint()
    }

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown, (firstResponder as? NSTextView)?.hasMarkedText() != true else {
            super.sendEvent(event)
            return
        }
        let key = Int(event.keyCode)
        if key == kVK_ANSI_F, event.modifierFlags.intersection([.command, .control, .shift, .option]) == .command {
            focusSearch()
            return
        }
        if event.modifierFlags.contains(.command) {
            if key == kVK_ANSI_F, event.modifierFlags.contains(.shift), !event.isARepeat, favoriteCount > 3,
                search.stringValue.isEmpty
            {
                toggleFavorites()
                return
            }
            if event.modifierFlags.intersection([.shift, .control, .option]).isEmpty,
                let digit = Int(event.charactersIgnoringModifiers ?? ""), (1...9).contains(digit)
            {
                guard digit <= rows.count else { return }
                finishSelection(rows[digit - 1])
                return
            }
            switch key {
            case kVK_ANSI_Comma where event.modifierFlags.intersection([.shift, .option, .control]).isEmpty:
                if !event.isARepeat { app.showSettings() }
            case kVK_ANSI_W: if previewing { look() } else { dismiss() }
            case kVK_ANSI_P: pin()
            case kVK_ANSI_S, kVK_Delete:
                guard !event.isARepeat, let entry = selected else { return }
                if key == kVK_ANSI_S {
                    app.history.change(.favorite(entry.id, !entry.favorite))
                } else if !entry.favorite {
                    app.history.change(.delete(entry.id))
                }
            default: super.sendEvent(event)
            }
            return
        }
        switch key {
        case kVK_Escape: if previewing { look() } else { dismiss() }
        case kVK_Return, kVK_ANSI_KeypadEnter: copyItem()
        case kVK_Space where spacePreviews && event.modifierFlags.intersection([.shift, .control, .option]).isEmpty:
            if !event.isARepeat { look() }
        case kVK_DownArrow, kVK_UpArrow:
            guard !rows.isEmpty else { return }
            let down = key == kVK_DownArrow
            let i =
                table.selectedRow >= 0
                ? min(rows.count - 1, max(0, table.selectedRow + (down ? 1 : -1))) : (down ? 0 : rows.count - 1)
            if !scroll.isHidden { makeFirstResponder(table) }
            table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
            table.scrollRowToVisible(i)
        default:
            if firstResponder === table, let ch = event.characters?.first,
                (!ch.isNewline && !ch.isWhitespace
                    && ch.unicodeScalars.allSatisfy({
                        !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
                    })) || key == kVK_Delete
            {
                makeFirstResponder(search)
                search.currentEditor()?.selectedRange = NSRange(location: search.stringValue.utf16.count, length: 0)
            }
            super.sendEvent(event)
        }
    }
}
