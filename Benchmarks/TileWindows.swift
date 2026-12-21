import AppKit
import IOSurface
import ScreenCaptureKit

private let layout = Layout(w: 7680, h: 4320, edge: 256)
private let worker = DispatchQueue(label: "tiles.window", qos: .userInitiated, autoreleaseFrequency: .workItem)
private enum TestError: Error { case failed(Int) }
private func require(_ ok: Bool, _ line: Int = #line) throws {
    if !ok { throw TestError.failed(line) }
}
private func background<T>(_ work: @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { c in
        worker.async { c.resume(with: Result { try work() }) }
    }
}
@MainActor private func until(_ condition: () -> Bool, line: Int = #line) async throws {
    let deadline = now() + 5000
    while !condition() {
        try require(now() < deadline, line)
        try await Task.sleep(for: .milliseconds(2))
    }
}
private func rounded(_ value: Double) -> String { String(format: "%.3f", value) }
private func p95(_ times: [Double]) -> String {
    times.isEmpty ? "-" : rounded(times.sorted()[Int(ceil(Double(times.count) * 0.95)) - 1])
}
private func sample(_ stage: String) {
    let m = memory()
    print(stage, "live", rounded(m.current), "peak", rounded(m.peak))
}
private func image(_ bytes: Data, _ r: Rect) throws -> CGImage {
    guard let provider = CGDataProvider(data: bytes as CFData),
        let image = CGImage(
            width: r.w, height: r.h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: r.w * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: flags), provider: provider, decode: nil,
            shouldInterpolate: true, intent: .defaultIntent)
    else { throw TestError.failed(#line) }
    return image
}

private func directSurface(_ source: Tiles, _ r: Rect) throws -> IOSurface {
    guard let profile = space.copyPropertyList(),
        let dest = IOSurface(properties: [.width: r.w, .height: r.h, .bytesPerElement: 4, .pixelFormat: 0x4247_5241]),
        dest.lock(options: [], seed: nil) == 0
    else { throw TestError.failed(#line) }
    defer { dest.unlock(options: [], seed: nil) }
    try source.render(
        r, into: UnsafeMutableRawBufferPointer(start: dest.baseAddress, count: dest.allocationSize),
        stride: dest.bytesPerRow)
    dest.setAttachment(profile, forKey: kIOSurfaceColorSpace as String)
    return dest
}
@MainActor private final class WindowTrial {
    let panel: FloatPanel
    let direct: Bool
    let useSurface: Bool
    weak var lastSurface: IOSurface?
    let detail = CALayer()
    var source: Tiles?
    var active = false
    var pending: (Int, Double)?
    var generation = 0
    var error: Error?
    var delays = [Double](), commits = [Double]()
    var region: Rect?
    var requested = 0
    var geometryTimes = [Double]()
    // 正确性进程将已完成解码的任务停在回写前，再由主线程改变窗口状态。
    var gate: DispatchSemaphore?
    var release: DispatchSemaphore?
    let decoded = DispatchSemaphore(value: 0)
    func holdResult() async throws {
        gate = DispatchSemaphore(value: 0)
        try move(150, 0, 0)
        try await until { self.decoded.wait(timeout: .now()) == .success }
    }
    init(_ clip: Clip, surface: Bool, direct: Bool) {
        self.direct = direct
        useSurface = surface
        panel = FloatPanel(clip)
        panel.level = .normal
        panel.collectionBehavior = [.transient, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.benchmarkPicture.superlayer!.insertSublayer(detail, above: panel.benchmarkPicture)
    }
    func reset() {
        generation += 1
        pending = nil
        region = nil
        detail.contents = nil
        panel.benchmarkPicture.isHidden = false
    }
    func hide() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        reset()
        source = nil
        panel.hide()
        CATransaction.commit()
    }
    func move(_ zoom: Int, _ dx: CGFloat, _ dy: CGFloat) throws {
        try checkPressure()
        let start = now()
        guard let screen = panel.screen else { throw TestError.failed(#line) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        reset()
        if abs(panel.geometry!.scale * 100 - CGFloat(zoom)) > 0.001 {
            panel.benchmarkZoom(CGFloat(zoom) / 100)
        }
        let f = panel.contentRectOnScreen
        let area = screen.visibleFrame
        panel.relocate(to: CGPoint(x: area.midX - f.width / 2 + dx, y: area.midY - f.height / 2 + dy), on: screen)
        CATransaction.commit()
        try require(abs(panel.geometry!.scale * 100 - CGFloat(zoom)) < 0.001)
        geometryTimes.append(now() - start)
        requested += 1
        if source == nil {
            record(start)
            return
        }
        pending = (generation, start)
        pump()
    }
    func record(_ start: Double) {
        let t = now()
        delays.append(t - start)
        commits.append(t)
    }
    func pump() {
        guard !active, let (token, start) = pending, let source else { return }
        pending = nil
        let f = panel.convertFromScreen(panel.contentRectOnScreen)
        let v = f.intersection(panel.contentView!.bounds)
        let sx = f.width / CGFloat(layout.w)
        let sy = f.height / CGFloat(layout.h)
        guard !v.isEmpty, panel.orientation.isIdentity else {
            error = TestError.failed(#line)
            return
        }
        // AppKit 左下原点，PNG 左上原点。保留一圈插值邻居。
        let x = max(0, Int(floor((v.minX - f.minX) / sx)) - 1)
        let y = max(0, Int(floor((f.maxY - v.maxY) / sy)) - 1)
        let endX = min(layout.w, Int(ceil((v.maxX - f.minX) / sx)) + 1)
        let endY = min(layout.h, Int(ceil((f.maxY - v.minY) / sy)) + 1)
        let r = Rect(x: x, y: y, w: endX - x, h: endY - y)
        let frame = CGRect(
            x: f.minX + CGFloat(x) * sx, y: f.maxY - CGFloat(endY) * sy, width: CGFloat(r.w) * sx,
            height: CGFloat(r.h) * sy)
        let barrier = gate
        let signal = decoded
        if let barrier { release = barrier }
        gate = nil
        active = true
        Task {
            defer {
                active = false
                pump()
            }
            do {
                let convert = useSurface
                let intoSurface = direct
                let result = try await background { () throws -> AnyObject in
                    let result: AnyObject
                    if intoSurface {
                        result = try directSurface(source, r)
                    } else {
                        let cg = try image(source.render(r), r)
                        if convert {
                            guard let surface = displaySurface(cg) else { throw TestError.failed(#line) }
                            result = surface
                        } else {
                            result = cg
                        }
                    }
                    if let barrier {
                        signal.signal()
                        try require(barrier.wait(timeout: .now() + 3) == .success)
                    }
                    return result
                }
                guard generation == token, panel.isVisible, self.source === source else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                detail.frame = frame
                detail.contents = result
                if useSurface { lastSurface = result as? IOSurface }
                panel.benchmarkPicture.isHidden = true
                CATransaction.commit()
                region = r
                record(start)
            } catch { self.error = error }
        }
    }
    func settle() async throws {
        try await until { !self.active && self.pending == nil }
        if let error { throw error }
    }
    func drive(_ pan: Bool) async throws {
        geometryTimes = []
        requested = 0
        delays = []
        commits = []
        let t = now()
        for i in 0..<60 {
            let wait = t + Double(i) * 1000 / 60 - now()
            if wait > 0 { try await Task.sleep(for: .milliseconds(wait)) }
            let step = min(i, 60 - i)
            try move(pan ? 200 : 200 + 6 * step, CGFloat(step * 33), CGFloat(step * 13))
        }
        try await settle()
        let gaps = zip(commits.dropFirst(), commits).map { $0 - $1 }
        try require(!commits.isEmpty && (source == nil || region != nil))
        print(
            pan ? "pan" : "zoom", "requests", requested, "commits", commits.count, "dropped", requested - commits.count,
            "elapsed", rounded(now() - t), "geometry95", p95(geometryTimes), "detail95",
            source == nil ? "-" : p95(delays), "gap95", p95(gaps), "maxGap", rounded(gaps.max() ?? 0))
    }
}

@MainActor private func verify(_ w: WindowTrial) async throws {
    let original = try opened(w.panel.clip.data, cache: true)
    let area = w.panel.screen!.visibleFrame
    for (z, a, b) in [(100, 1, 1), (100, -1, 1), (100, -1, -1), (100, 1, -1), (137, 0, 0), (200, 0, 0)] {
        try w.move(z, CGFloat(a) * (1920 - area.width / 2), CGFloat(b) * (1080 - area.height / 2))
        try await w.settle()
        guard let r = w.region, let part = original.cropping(to: r.frame), let contents = w.detail.contents else {
            throw TestError.failed(#line)
        }
        let reference = draw(part, width: r.w, height: r.h)
        if w.useSurface {
            guard let surface = contents as? IOSurface, surface.width == r.w, surface.height == r.h,
                surface.lock(options: .readOnly, seed: nil) == 0
            else { throw TestError.failed(#line) }
            defer { surface.unlock(options: .readOnly, seed: nil) }
            try reference.withUnsafeBytes { bytes in
                for row in 0..<r.h {
                    try require(
                        memcmp(
                            surface.baseAddress + row * surface.bytesPerRow, bytes.baseAddress! + row * r.w * 4, r.w * 4
                        ) == 0)
                }
            }
        } else {
            try require(CFGetTypeID(contents as CFTypeRef) == CGImage.typeID)
            try require(reference == draw(contents as! CGImage, width: r.w, height: r.h))
        }
        try require(w.panel.benchmarkPicture.isHidden && !w.panel.isKeyWindow)
        print("verified", z, r)
    }
    let before = w.commits.count
    try await w.holdResult()
    for i in 0..<24 { try w.move(i.isMultiple(of: 2) ? 137 : 300, CGFloat(i), 0) }
    w.release?.signal()
    try await w.settle()
    try require(w.region != nil && w.commits.count == before + 1)
    print("burst dropped", w.requested - w.commits.count)
}

@MainActor private func capture(_ w: WindowTrial, _ original: CGImage) async throws {
    guard CGPreflightScreenCaptureAccess() else {
        print("未取得指定窗口捕获权限")
        throw TestError.failed(#line)
    }
    let shareable = try await SCShareableContent.currentProcess
    guard let window = shareable.windows.first(where: { $0.windowID == CGWindowID(w.panel.windowNumber) }) else {
        throw TestError.failed(#line)
    }
    let filter = SCContentFilter(desktopIndependentWindow: window)
    let config = SCStreamConfiguration()
    config.width = Int(w.panel.frame.width * w.panel.backingScaleFactor)
    config.height = Int(w.panel.frame.height * w.panel.backingScaleFactor)
    config.showsCursor = false
    config.ignoreShadowsSingleWindow = true
    let stamp = CALayer()
    let bounds = w.panel.contentView!.bounds
    stamp.frame = CGRect(x: bounds.midX - 4, y: bounds.midY - 4, width: 8, height: 8)
    w.detail.superlayer!.addSublayer(stamp)
    defer { stamp.removeFromSuperlayer() }
    func shot(_ red: Bool) async throws -> Data {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stamp.backgroundColor = (red ? NSColor.red : NSColor.blue).cgColor
        CATransaction.commit()
        CATransaction.flush()
        try await Task.sleep(for: .milliseconds(100))
        let result = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try require(result.width == config.width && result.height == config.height)
        let data = draw(result, width: result.width, height: result.height)
        let center = ((result.height / 2) * result.width + result.width / 2) * 4
        try require(Int(data[center + (red ? 2 : 0)]) - Int(data[center + (red ? 0 : 2)]) > 100)
        return data
    }
    let area = w.panel.screen!.visibleFrame
    let dx = 1920 - area.width / 2
    let dy = 1080 - area.height / 2
    for (z, x, y) in [(100, dx, dy), (100, -dx, dy), (100, -dx, -dy), (100, dx, -dy), (137, 17, -11), (200, 17, -11)] {
        try w.move(z, x, y)
        try await w.settle()
        // 倍率提示定时消失会污染两次抓图的差值。仅在合成对照里隐藏按钮和提示。
        for control in w.panel.contentView!.subviews { control.isHidden = true }
        let f = w.panel.convertFromScreen(w.panel.contentRectOnScreen)
        func seams(_ length: Int, _ start: CGFloat, _ dimension: CGFloat, _ pixels: Int) -> [Bool] {
            let factor = w.panel.backingScaleFactor
            return (0..<length).map { i in
                let u = ((CGFloat(i) + 0.5) / factor - start) * CGFloat(pixels) / dimension
                let edge = (u / 256).rounded() * 256
                return edge > 0 && edge < CGFloat(pixels) && abs(u - edge) * dimension * factor / CGFloat(pixels) <= 2
            }
        }
        let columns = seams(config.width, f.minX, f.width, layout.w)
        let rows = seams(config.height, bounds.height - f.maxY, f.height, layout.h)
        let actual = try await shot(true)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        w.detail.frame = w.panel.convertFromScreen(w.panel.contentRectOnScreen)
        w.detail.contents = original
        CATransaction.commit()
        let reference = try await shot(false)
        var seamCount = 0
        var seamSum = 0
        var seamBad = 0
        var sum = 0
        var bad = 0
        var count = 0
        var low = 255
        var high = 0
        actual.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
            reference.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                for y in 0..<config.height {
                    for x in 0..<config.width {
                        if abs(x - config.width / 2) < 16 && abs(y - config.height / 2) < 16 { continue }
                        let i = (y * config.width + x) * 4
                        low = min(low, Int(a[i]))
                        high = max(high, Int(a[i]))
                        for j in i..<(i + 4) {
                            let d = abs(Int(a[j]) - Int(b[j]))
                            sum += d
                            count += 1
                            if d > 10 { bad += 1 }
                            if rows[y] || columns[x] {
                                seamCount += 1
                                seamSum += d
                                if d > 10 { seamBad += 1 }
                            }
                        }
                    }
                }
            }
        }
        let mean = Double(sum) / Double(count)
        print("window", z, "mean", rounded(mean), "bad", bad, "channels", count, "range", low, high)
        let seamMean = Double(seamSum) / Double(seamCount)
        print("seams", z, "mean", rounded(seamMean), "bad", seamBad, "channels", seamCount)
        try require(seamCount > 0 && seamMean < 1 && seamBad * 100 < seamCount)
        try require(high - low > 100 && mean < 1 && bad * 100 < count)
    }
}

@MainActor private func runWindows(_ variant: String, _ dir: URL, _ weakPanels: NSHashTable<FloatPanel>) async throws {
    let mode = variant.split(separator: "-").first.map(String.init)!
    let direct = variant.hasSuffix("direct") || variant.hasSuffix("pages")
    let surface = direct || variant.hasSuffix("surface")
    var settings = layout
    settings.mapped = variant.hasSuffix("pages")
    let packLayout = settings
    var windows = [WindowTrial]()
    defer {
        for w in windows {
            w.hide()
            if mode != "verify" || !w.panel.clip.data.isEmpty { w.panel.close() }
        }
    }
    for n in 0..<(mode == "multi" ? 5 : 1) {
        try checkPressure()
        let path = dir.appendingPathComponent("\(n).png")
        let clip = try await background { () throws -> Clip in
            let data = try Data(contentsOf: path)
            guard let clip = Clip.decode(.init(type: .png, data: data)),
                clip.logicalSize == CGSize(width: 3840, height: 2160)
            else { throw TestError.failed(#line) }
            return clip
        }
        let w = WindowTrial(clip, surface: surface, direct: direct)
        windows.append(w)
        weakPanels.add(w.panel)
        let t = now()
        w.panel.show()
        let thumb = now() - t
        try await until { w.panel.ready }
        try require(w.panel.displayedSurface?.width == 4096 && !w.panel.isKeyWindow && w.panel.ignoresMouseEvents)
        print(
            "thumb", rounded(thumb), "base", rounded(now() - t), "window", w.panel.frame.size, "scale",
            w.panel.backingScaleFactor)
        if mode != "base" {
            let start = now()
            w.source = try await background {
                let file = dir.appendingPathComponent(UUID().uuidString + ".pack")
                defer { try? FileManager.default.removeItem(at: file) }
                try packLayout.build(file, png: clip.data, strips: true)
                return try Tiles(packLayout, file)
            }
            print("pack", rounded(now() - start))
        }
        try w.move(200, CGFloat(n * 31), 0)
        try await w.settle()
        print("initial", rounded(w.delays[0]))
    }
    sample("shown")
    let w = windows[0]
    if mode == "verify" {
        try await verify(w)
    } else if mode == "capture" {
        try await capture(w, opened(w.panel.clip.data, cache: true))
    } else if mode == "multi" {
        for i in 0..<60 {
            for (n, win) in windows.enumerated() { try win.move(200, CGFloat(i * 13 + n * 31), CGFloat(i * 7)) }
            try await Task.sleep(for: .milliseconds(16))
        }
        for win in windows {
            try await win.settle()
            try require(win.region != nil)
        }
        print(
            "multi commits", windows.map { $0.commits.count - 1 }, "sumOfCacheHighs",
            windows.reduce(0) { $0 + ($1.source?.high ?? 0) })
    } else {
        try await w.drive(true)
        try await w.drive(false)
    }
    sample("moved")
    for win in windows {
        let count = win.commits.count
        if mode == "verify" { try await win.holdResult() } else { try win.move(150, 0, 0) }
        win.hide()
        if mode == "verify" {
            win.panel.close()
            win.release?.signal()
        }
        try await win.settle()
        try require(
            win.detail.contents == nil && win.panel.displayedSurface == nil
                && (mode == "base" || win.commits.count == count))
    }
    try await Task.sleep(for: .milliseconds(250))
    sample("hidden")
    print("held surfaces", windows.filter { $0.lastSurface != nil }.count)
}

@MainActor func startTileWindows() {
    let args = CommandLine.arguments
    guard args.count == 3,
        [
            "fixture", "verify", "capture", "base", "tiles", "multi", "surface", "multi-surface", "verify-surface",
            "capture-surface", "direct", "pages", "verify-pages", "capture-pages", "multi-pages", "long-pages",
            "long-surface",
        ].contains(args[1]),
        args[2].range(of: #"^\.build/windows\.[A-Za-z0-9]{6}$"#, options: .regularExpression) != nil
    else { exit(2) }
    let dir = URL(fileURLWithPath: args[2], isDirectory: true)
    var st = stat()
    guard lstat(dir.path, &st) == 0, st.st_uid == geteuid(), st.st_mode == S_IFDIR | 0o700 else { exit(2) }
    alarm(args[1].hasPrefix("long-") ? 180 : 40)
    NSApp.setActivationPolicy(.prohibited)
    Task { @MainActor in
        do {
            print("mode", args[1])
            if args[1] == "fixture" {
                for i in 0..<5 {
                    try checkPressure()
                    let path = dir.appendingPathComponent("\(i).png")
                    try require(!FileManager.default.fileExists(atPath: path.path))
                    try autoreleasepool { try fixture(path, layout.w, layout.h, detailed: false, seed: UInt64(i + 1)) }
                }
            } else {
                let repeatRun = args[1].hasPrefix("long-")
                for _ in 0..<(repeatRun ? 10 : 1) {
                    let panels = NSHashTable<FloatPanel>.weakObjects()
                    sample("startup")
                    try await runWindows(args[1], dir, panels)
                    try await Task.sleep(for: .milliseconds(300))
                    sample("beforeEvent")
                    // 穿透窗口没有后续鼠标事件，AppKit 的 currentEvent 可能一直引用已关闭窗口。
                    // 向本测试进程投递无窗口事件，观察下一次事件循环后的释放情况。
                    if let event = NSEvent.otherEvent(
                        with: .applicationDefined, location: .zero, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, subtype: 0,
                        data1: 0, data2: 0)
                    {
                        NSApp.postEvent(event, atStart: false)
                    }
                    if args[1].hasPrefix("capture") {
                        print("capture retained", panels.allObjects.count)
                        exit(0)
                    }
                    try await until { autoreleasepool { panels.allObjects.isEmpty } }
                    try await Task.sleep(for: .milliseconds(500))
                    sample("closed")
                }
                try await Task.sleep(for: .milliseconds(repeatRun ? 59500 : 1500))
                sample("idle")
            }
            exit(0)
        } catch {
            print("实验中止", error)
            exit(1)
        }
    }
    NSApp.run()
}
