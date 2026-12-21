import AppKit
import IOSurface

// 合成短测：不使用系统剪贴板、不注册全局键。由真实主循环分阶段采样。
@MainActor
final class Benchmark {
    private let board = NSPasteboard.withUniqueName()
    private lazy var owner = Clipic(board: board)
    private let dwell: Duration = CommandLine.arguments.contains("--steady") ? .seconds(60) : .milliseconds(600)

    private func sample(_ stage: String) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
        let status = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        precondition(status == KERN_SUCCESS)
        var heap = malloc_statistics_t()
        malloc_zone_statistics(nil, &heap)
        let mib = 1048576.0
        let width = Int(owner.pins.first?.frame.width ?? 0)
        let logical = Int((owner.pins.first?.contentRectOnScreen.width ?? 0).rounded())
        print(
            stage,
            String(
                format: "footprint %.2f MiB，峰值 %.2f MiB，分配器在用 %.2f MiB，窗口宽 %d pt，内容宽 %d pt",
                Double(info.phys_footprint) / mib,
                Double(info.ledger_phys_footprint_peak) / mib, Double(heap.size_in_use) / mib, width, logical))
        fflush(stdout)
    }

    static func fixture() -> Data {
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1920, pixelsHigh: 1080, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = NSSize(width: 960, height: 540)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.systemTeal.setFill()
        NSRect(origin: .zero, size: bitmap.size).fill()
        NSColor.systemOrange.setFill()
        NSRect(x: 0, y: 270, width: 480, height: 270).fill()
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.representation(using: .png, properties: [:])!
    }

    private func showSample(_ data: Data) async throws {
        let image = Clip.decode(.init(type: .png, data: data))!
        precondition(image.logicalSize == CGSize(width: 960, height: 540))
        owner.pin(image)
        let panel = owner.pins[0]
        if CommandLine.arguments.contains("--interactive") {
            print("合成图测试：窗口 \(panel.windowNumber)，内容 \(panel.contentRectOnScreen)")
            fflush(stdout)
            try await Task.sleep(for: .seconds(60))
            owner.closePins()
            return
        }
        panel.ignoresMouseEvents = true
        try await settle(panel)
        sample("初始贴图")
        for _ in 0..<20 {
            panel.sendEvent(
                NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                    context: nil, characters: "+", charactersIgnoringModifiers: "+", isARepeat: false, keyCode: 24)!)
        }
        try await settle(panel)
        precondition(abs(panel.contentRectOnScreen.width - 2880) < 0.01)
        precondition(panel.frame.width <= pointerScreen.visibleFrame.width + 1)
        sample("20 次放大")
        owner.togglePins()
    }

    private func settle(_ panel: FloatPanel) async throws {
        let deadline = CACurrentMediaTime() + 3
        while !panel.ready && CACurrentMediaTime() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        precondition(panel.ready, "图像解码超时")
        panel.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(600))
    }

    func start() async throws {
        owner.setPaused(false)
        defer {
            owner.setPaused(true)
            board.releaseGlobally()
        }
        try await Task.sleep(for: dwell)
        sample("空历史")
        for i in 0..<200 {
            let text = "第 \(i) 条测试记录 hello world"
            owner.history.insert(Clip(type: .string, data: Data(text.utf8), title: text, thumbnail: nil))
        }
        var times = [Double]()
        for i in 0..<110 {
            let t = CACurrentMediaTime()
            let results = owner.history.results("第 \(i) 条")
            precondition(results.count == 1)
            if i >= 10 { times.append((CACurrentMediaTime() - t) * 1000) }
        }
        print(String(format: "200 条纯匹配 P95 %.3f ms", times.sorted()[94]))
        sample("200 条文本")
        let data = FileHandle.standardInput.readDataToEndOfFile()
        try await showSample(data)
        if CommandLine.arguments.contains("--interactive") { return }
        try await Task.sleep(for: dwell)
        sample("隐藏")
        owner.closePins()
        try await Task.sleep(for: dwell)
        sample("销毁")
        if !CommandLine.arguments.contains("--steady") {
            try await showSample(data)
            owner.closePins()
            try await Task.sleep(for: dwell)
            sample("预热轮销毁")
        }
    }
}

extension Benchmark {
    func storageUI() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("clipic-ui-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            owner.setPaused(true)
            owner.closePins()
            board.releaseGlobally()
            try? fm.removeItem(at: dir)
        }
        enum CheckFailure: Error { case timeout(UInt) }
        func until(_ condition: () -> Bool, line: UInt = #line) async throws {
            let deadline = CACurrentMediaTime() + 5
            while !condition() {
                if CACurrentMediaTime() >= deadline { throw CheckFailure.timeout(line) }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        func drain() async {
            await withCheckedContinuation { continuation in owner.history.drain { continuation.resume() } }
        }
        owner.history.failed = { fatalError($0) }
        let opened = await withCheckedContinuation { continuation in
            owner.history.open(dir) { continuation.resume(returning: $0) }
        }
        precondition(opened)
        owner.setPaused(false)
        board.clearContents()
        board.setString("暂停时的在途记录", forType: .string)
        owner.poll()
        owner.setPaused(true)
        try await until { !owner.busy }
        await drain()
        precondition(owner.history.items.isEmpty)
        owner.setPaused(false)
        let long = String(repeating: "多行文字\n", count: 9000) + "最后一行"
        board.clearContents()
        board.setString(long, forType: .string)
        owner.poll()
        try await until { self.owner.history.items.count == 1 }
        let entry = owner.history.items[0]
        precondition(entry.data.isEmpty && entry.title != long)
        owner.use(entry, asPin: false)
        board.clearContents()
        board.setString("较新的复制", forType: .string)
        await drain()
        precondition(board.string(forType: .string) == "较新的复制")
        owner.use(entry, asPin: false)
        try await until { self.board.string(forType: .string) == long }
        await drain()
        for i in 1...198 {
            let text = "短记录 \(i)"
            owner.history.insert(Clip.decode(.init(type: .string, data: Data(text.utf8)))!, order: i + 3)
            if i % 6 == 0 { await drain() }
        }
        await drain()
        try autoreleasepool {
            guard let data = try FileHandle.standardInput.readToEnd(), data.count > 65536 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            board.clearContents()
            board.setData(data, forType: .tiff)
        }
        owner.poll()
        try await until { self.owner.history.items.count == 200 }
        let image = owner.history.items[0]
        precondition(image.type == .tiff && image.data.isEmpty && image.thumbnail == nil)
        let version = board.changeCount
        try await Task.sleep(for: .milliseconds(300))
        sample("200条混合历史")
        let weakWindows = NSHashTable<NSWindow>.weakObjects()
        func released() async throws {
            // allObjects 会临时强持有窗口。每次观察都在下一次主循环前释放这批引用。
            try await Task.sleep(for: .milliseconds(300))
            do {
                try await until { autoreleasepool { weakWindows.allObjects.isEmpty } }
            } catch {
                for window in weakWindows.allObjects {
                    print(
                        "可见", window.isVisible, "当前事件", NSApp.currentEvent?.window === window, "主窗口",
                        NSApp.keyWindow === window, "应用持有", owner.pins.contains { $0 === window }, "父窗口",
                        window.parent != nil)
                }
                print(
                    "仍被持有的窗口",
                    weakWindows.allObjects.map { $0.identifier?.rawValue ?? String(describing: type(of: $0)) }.reduce(
                        into: [String: Int]()
                    ) {
                        $0[$1, default: 0] += 1
                    })
                throw error
            }
        }
        func cycle(_ i: Int) async throws {
            let panel: HistoryPanel
            if i % 10 == 0 {
                owner.toggle()
                panel = owner.panel!
            } else {
                panel = HistoryPanel(owner)
                panel.refresh(reset: true)
            }
            panel.identifier = .init("history-\(i)")
            weakWindows.add(panel)
            precondition(panel.selected?.id == image.id)
            if i % 10 == 0 {
                if i % 100 == 0 {
                    let editor = panel.search.currentEditor() as! NSTextView
                    editor.insertText("图片", replacementRange: NSRange(location: 0, length: 0))
                    try await until { panel.table.numberOfRows == 1 && panel.selected?.id == image.id }
                    precondition(panel.makeFirstResponder(panel.table))
                }
                panel.look()
                try await until { (panel.childWindows?.first as? FloatPanel)?.ready == true }
                weakWindows.add(panel.childWindows!.first!)
            }
            panel.dismiss()
            precondition(owner.panel == nil)
            if i % 200 == 0 { sample("关闭\(i)次，预览\(i/10)次") }
        }
        let rounds = CommandLine.arguments.contains("--long") ? 5 : 1
        let pinsOnly = CommandLine.arguments.contains("--pins-only")
        let repeats = rounds > 1 || pinsOnly ? 10 : 0
        for round in 1...rounds {
            if !pinsOnly { for i in 1...1000 { try await cycle(i) } }
            await drain()
            try await released()
            if !pinsOnly { sample("第\(round)轮窗口释放") }
            if repeats > 0 {
                for j in 1...repeats {
                    owner.use(image, asPin: true)
                    try await until { self.owner.pins.first?.ready == true }
                    owner.pins.first!.identifier = .init("pin-\(round)-\(j)")
                    weakWindows.add(owner.pins.first!)
                    owner.togglePins()
                    owner.togglePins()
                    try await until { self.owner.pins.first?.ready == true }
                    owner.pins.first!.identifier = .init("restored-\(round)-\(j)")
                    weakWindows.add(owner.pins.first!)
                    owner.closePins()
                }
                try await released()
                try await Task.sleep(for: .seconds(2))
                sample("第\(round)轮贴图回收")
            }
        }
        owner.use(image, asPin: true)
        try await until { self.owner.pins.first?.ready == true }
        sample("贴图就绪")
        weakWindows.add(owner.pins.first!)
        owner.togglePins()
        owner.history.change(.delete(image.id))
        await drain()
        precondition(owner.history.items.count == 199 && owner.hiddenPins.count == 1)
        sample("隐藏并删除历史")
        owner.togglePins()
        try await until { self.owner.pins.first?.ready == true }
        sample("恢复就绪")
        autoreleasepool {
            precondition(owner.pins.first?.clip.data == board.data(forType: .tiff) && version == board.changeCount)
        }
        weakWindows.add(owner.pins.first!)
        board.clearContents()
        owner.closePins()
        owner.history.change(.clear(true))
        await drain()
        precondition(owner.history.items.isEmpty)
        try await released()
        sample("关闭并清理")
        try await Task.sleep(for: .seconds(2))
        sample("释放后2秒")
        if CommandLine.arguments.contains("--steady") {
            try await Task.sleep(for: .seconds(58))
            sample("释放后60秒")
        }
        print(
            "通过：隔离持久化、暂停、延迟复制、\(pinsOnly ? 0 : rounds*900) 次仅构建面板、\(pinsOnly ? 0 : rounds*100) 次实际展示和预览、\(rounds*repeats) 轮贴图隐藏与恢复、删除后恢复贴图"
        )
    }
}

extension Benchmark {
    private enum LargeFailure: Error {
        case pressure(Int32)
        case pressureRead(Int32)
        case fixture, storage, timeout, surface, release
    }

    // 素材进程按长度分帧输出 PNG，避免把 8K 原始位图计入应用基线。
    static func largeFixtures() {
        let eight = CommandLine.arguments.contains("--8k")
        let w = eight ? 7680 : 3840
        let h = eight ? 4320 : 2160
        for index in 0..<(eight ? 5 : 20) {
            autoreleasepool {
                let bitmap = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8,
                    samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                    bytesPerRow: w * 3, bitsPerPixel: 24)!
                bitmap.size = NSSize(width: w / 2, height: h / 2)
                let pixels = bitmap.bitmapData!
                var seed = UInt64(index + 1)
                for y in 0..<h {
                    let line = pixels + y * w * 3
                    if y < 96 {
                        for i in 0..<(w * 3) {
                            seed ^= seed << 13
                            seed ^= seed >> 7
                            seed ^= seed << 17
                            line[i] = UInt8(truncatingIfNeeded: seed)
                        }
                    } else if y % 128 != 0 && y != 96 {
                        memcpy(line, line - w * 3, w * 3)
                    } else {
                        for x in 0..<w {
                            line[x * 3] = UInt8((x / 128 + index) % 4 * 18 + 32)
                            line[x * 3 + 1] = UInt8(y / 128 + 66)
                            line[x * 3 + 2] = UInt8(100 + index * 4)
                        }
                    }
                }
                let png = bitmap.representation(using: .png, properties: [:])!
                var length = UInt32(png.count).littleEndian
                FileHandle.standardOutput.write(Data(bytes: &length, count: 4))
                FileHandle.standardOutput.write(png)
            }
        }
    }

    func largeImages() async throws {
        let eight = CommandLine.arguments.contains("--8k")
        let count = eight ? 5 : 20
        let width = eight ? 7680 : 3840
        let rounds = CommandLine.arguments.contains("--long") ? 10 : 1
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("clipic-large-" + UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let generator = Process()
        defer {
            if generator.isRunning { generator.terminate() }
            owner.closePins()
            board.releaseGlobally()
            try? fm.removeItem(at: dir)
        }
        func pressure() throws -> Int32 {
            var level: Int32 = 0
            var size = MemoryLayout.size(ofValue: level)
            guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else {
                throw LargeFailure.pressureRead(errno)
            }
            guard level == 1 else { throw LargeFailure.pressure(level) }
            return level
        }
        var failed = false
        owner.history.failed = { _ in failed = true }
        func drain() async throws {
            await withCheckedContinuation { c in owner.history.drain { c.resume() } }
            if failed { throw LargeFailure.storage }
        }
        func until(_ condition: () -> Bool, line: UInt = #line) async throws {
            let deadline = CACurrentMediaTime() + 15
            while !condition() {
                guard CACurrentMediaTime() < deadline else {
                    print("超时行号", line)
                    throw LargeFailure.timeout
                }
                if failed { throw LargeFailure.storage }
                _ = try pressure()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let simulate = CommandLine.arguments.contains("--simulate-pressure")
        var startCount = 0
        var expectedCount = 0
        func record(_ stage: String, since: Double? = nil, thumbnailOnly: Bool = false, reduced: Bool = false)
            async throws
        {
            let duration = since.map { Int((CACurrentMediaTime() - $0) * 1000) } ?? 0
            try await Task.sleep(for: .milliseconds(120))
            var surfaces = Set<ObjectIdentifier>()
            var bytes = 0
            var width = 0
            for panel in owner.pins {
                if thumbnailOnly {
                    guard panel.displayedSurface == nil, panel.clip.thumbnail != nil, !panel.clip.data.isEmpty else {
                        throw LargeFailure.surface
                    }
                    continue
                }
                guard let surface = panel.displayedSurface, surface.width <= 4096 else { throw LargeFailure.surface }
                if surfaces.insert(ObjectIdentifier(surface)).inserted { bytes += surface.allocationSize }
                width = max(width, surface.width)
            }
            if !owner.pins.isEmpty {
                let decoded = FloatPanel.decodeCount - startCount
                let expected = thumbnailOnly ? 0 : expectedCount
                guard decoded == (reduced ? 0 : expected), surfaces.count == expected else {
                    print("解码次数", decoded, "表面", surfaces.count, "预期", expected)
                    throw LargeFailure.surface
                }
                print("解码次数", decoded)
                startCount = FloatPanel.decodeCount
            }
            print(
                "压力", try pressure(), "就绪ms", duration, "表面数", surfaces.count, "最大宽", width, "表面MiB",
                Double(bytes) / 1_048_576)
            sample(stage)
        }
        _ = try pressure()
        print("进程", getpid(), "图片宽度", width, "轮数", rounds)
        let opened = await withCheckedContinuation { c in owner.history.open(dir) { c.resume(returning: $0) } }
        guard opened else { throw LargeFailure.storage }
        let pipe = Pipe()
        generator.executableURL = Bundle.main.executableURL!
        generator.arguments = eight ? ["--large-fixtures", "--8k"] : ["--large-fixtures"]
        generator.standardOutput = pipe
        try generator.run()
        let input = pipe.fileHandleForReading
        var sizes = [Int]()
        for i in 0..<count {
            _ = try pressure()
            let clip = try await Task.detached { () throws -> Clip in
                let header = input.readData(ofLength: 4)
                guard header.count == 4 else { throw LargeFailure.fixture }
                let n = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian })
                guard n > 65536, n <= History.budget else { throw LargeFailure.fixture }
                let data = input.readData(ofLength: n)
                guard data.count == n, let clip = Clip.decode(.init(type: .png, data: data)),
                    clip.pixelSize?.width == CGFloat(width), clip.logicalSize?.width == CGFloat(width / 2)
                else { throw LargeFailure.fixture }
                return clip
            }.value
            sizes.append(clip.data.count)
            owner.history.insert(clip, order: i + 1)
            try await drain()
        }
        generator.waitUntilExit()
        guard generator.terminationStatus == 0, owner.history.items.count == count else { throw LargeFailure.fixture }
        let rows = owner.history.items
        print(
            "总载荷MiB", Double(sizes.reduce(0, +)) / 1_048_576, "最近五张MiB",
            Double(sizes.suffix(5).reduce(0, +)) / 1_048_576)
        try await record("写入后")
        let windows = NSHashTable<NSWindow>.weakObjects()
        func released() async throws {
            try await Task.sleep(for: .milliseconds(250))
            try await until { autoreleasepool { windows.allObjects.isEmpty } }
        }
        func previews() async throws {
            owner.toggle()
            guard let panel = owner.panel else { throw LargeFailure.release }
            defer { panel.dismiss() }
            windows.add(panel)
            for i in rows.indices {
                panel.table.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
                panel.table.scrollRowToVisible(i)
                if i == 0 { panel.look() }
                try await until {
                    guard let child = panel.childWindows?.first as? FloatPanel else { return false }
                    return child.ready && child.clip.id == rows[i].id
                }
                windows.add(panel.childWindows!.first!)
            }
        }
        func group(_ label: String, same: Bool) async throws {
            startCount = FloatPanel.decodeCount
            expectedCount = same ? 1 : 5
            let start = CACurrentMediaTime()
            var firstReady: Int?
            func observeFirst() {
                if firstReady == nil && owner.pins.contains(where: \.ready) {
                    firstReady = Int((CACurrentMediaTime() - start) * 1000)
                }
            }
            for i in 0..<5 {
                _ = try pressure()
                owner.use(rows[same ? 0 : i], asPin: true)
                try await until {
                    observeFirst()
                    return self.owner.pins.count == i + 1
                }
                let panel = owner.pins[i]
                guard panel.isVisible, panel.clip.thumbnail != nil else { throw LargeFailure.surface }
                if i == 0 || i == 4 {
                    print(label, "缩略图窗口数", i + 1, "累计ms", Int((CACurrentMediaTime() - start) * 1000))
                }
                panel.ignoresMouseEvents = true
                windows.add(panel)
            }
            try await until {
                observeFirst()
                return firstReady != nil
            }
            print(label, "首张高清ms", firstReady!)
            try await until { self.owner.pins.allSatisfy(\.ready) }
            guard owner.pins.map(\.clip.id) == (0..<5).map({ rows[same ? 0 : $0].id }),
                owner.pins.allSatisfy({ $0.isVisible && $0.displayedSurface?.width == min(width, 4096) })
            else { throw LargeFailure.surface }
            try await record(label + "初始", since: start)
            for tag in [33, 200] {
                let item = NSMenuItem()
                item.tag = tag
                let zoom = CACurrentMediaTime()
                for pin in owner.pins { pin.changeSize(item) }
                try await until { self.owner.pins.allSatisfy(\.ready) }
                let expected = tag == 33 ? width / 3 : min(width, 4096)
                guard owner.pins.allSatisfy({ abs(($0.displayedSurface?.width ?? 0) - expected) <= 1 }) else {
                    throw LargeFailure.surface
                }
                try await record(label + "缩放\(tag)", since: zoom, reduced: tag == 33)
            }
            let ids = owner.pins.map(\.clip.id)
            owner.togglePins()
            guard owner.hiddenPins.count == 5, owner.pins.isEmpty else { throw LargeFailure.release }
            try await released()
            try await record(label + "隐藏")
            let restore = CACurrentMediaTime()
            owner.togglePins()
            try await until { self.owner.pins.count == 5 && self.owner.pins.allSatisfy(\.ready) }
            guard owner.pins.map(\.clip.id) == ids,
                owner.pins.allSatisfy({ $0.isVisible && $0.displayedSurface?.width == min(width, 4096) })
            else { throw LargeFailure.storage }
            for pin in owner.pins { windows.add(pin) }
            try await record(label + "恢复", since: restore)
            if simulate {
                let frames = owner.pins.map(\.contentRectOnScreen)
                owner.respond(to: .warning)
                try await until { self.owner.pins.allSatisfy(\.ready) }
                guard owner.pins.allSatisfy({ $0.displayedSurface?.width == 1536 }) else { throw LargeFailure.surface }
                try await record(label + "模拟警告", reduced: true)
                owner.respond(to: .critical)
                try await record(label + "模拟临界", thumbnailOnly: true)
                owner.respond(to: .normal)
                try await until { self.owner.pins.allSatisfy(\.ready) }
                guard owner.pins.map(\.contentRectOnScreen) == frames, owner.pins.map(\.clip.id) == ids,
                    owner.pins.allSatisfy({ $0.displayedSurface?.width == min(width, 4096) })
                else { throw LargeFailure.surface }
                try await record(label + "模拟解除")
            }
            owner.closePins()
            guard owner.hiddenPins.isEmpty, owner.pins.isEmpty else { throw LargeFailure.release }
        }
        for round in 1...rounds {
            try await previews()
            try await released()
            try await record("轮\(round)预览后")
            for same in [true, false] {
                let label = "轮\(round)" + (same ? "同图" : "异图")
                try await group(label, same: same)
                try await released()
                try await record(label + "销毁")
            }
        }
        try await Task.sleep(for: dwell)
        guard owner.history.items.count == count, owner.history.items.allSatisfy({ $0.data.isEmpty }) else {
            throw LargeFailure.storage
        }
        try await record("保留历史静置")
        print("通过：大图预览、同图异图各五张、缩放、隐藏、恢复、销毁及窗口释放")
    }
}
