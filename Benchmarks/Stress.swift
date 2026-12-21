import AppKit

@main
struct Stress {
    static let fm = FileManager.default
    static func text(_ title: String) -> Clip {
        Clip.decode(.init(type: .string, data: Data(title.utf8)))!
    }
    static func image(_ seed: Int) -> Clip {
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 3072, bitsPerPixel: 24)!
        var value = UInt64(seed + 1)
        for i in 0..<(1024 * 3072) {
            value ^= value << 13
            value ^= value >> 7
            value ^= value << 17
            bitmap.bitmapData![i] = UInt8(truncatingIfNeeded: value)
        }
        let data = bitmap.representation(using: .png, properties: [:])!
        precondition(data.count > HistoryStore.inlineLimit)
        return Clip.decode(.init(type: .png, data: data))!
    }
    static func verify(_ condition: @autoclosure () throws -> Bool, line: UInt = #line) throws {
        let valid = try condition()
        precondition(valid, "校验失败，行号 \(line)")
    }
    static func files(_ dir: URL) throws -> [URL] {
        try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "bin" }
    }
    static func sample(_ dir: URL, _ stage: String) throws {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
        let rc = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        precondition(rc == KERN_SUCCESS)
        let disk = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).reduce(0.0) { result, url in
            var st = stat()
            precondition(lstat(url.path, &st) == 0)
            return result + Double(st.st_blocks) * 512
        }
        let metrics = [Double(info.phys_footprint), Double(info.ledger_phys_footprint_peak), disk].map {
            String(format: "%.2f", $0 / 1_048_576)
        }
        print(stage, metrics.joined(separator: " "), try files(dir).count)
        fflush(stdout)
    }
    static func boundaries(_ dir: URL) throws {
        let store = try HistoryStore(dir, capacity: 100_000)
        do {
            _ = try HistoryStore(dir)
            fatalError("第二个写入者取得了目录锁")
        } catch HistoryStore.Failure.inUse {}
        let full = text(String(repeating: "文", count: 30000) + "尾部检索")
        try store.apply(.insert(full, 1))
        let id = try store.list()[0].id
        try store.apply(.favorite(id, true))
        try store.apply(.favorite(id, true))
        try verify(store.list()[0].favorite)
        try verify(store.search(store.list(), "尾部检索", cancelled: { false }).count == 1)
        try store.apply(.insert(text("保留"), 2))
        for n in [20000, 80000] {
            do {
                try store.apply(.insert(text(String(repeating: "a", count: n)), 3))
                fatalError("未拒绝超额写入")
            } catch HistoryStore.Failure.capacity {}
            try verify(store.list().count == 2 && files(dir).count == 1)
        }
        try store.apply(.favorite(id, false))
        let canceledOrder = try store.list()[0].copyOrder
        try store.apply(.favorite(id, false))
        try verify(!store.list()[0].favorite && store.list()[0].copyOrder == canceledOrder)
        try store.apply(.insert(text("保留"), 4))
        var calls = 0
        do {
            try store.apply(
                .insert(text(String(repeating: "b", count: 80000)), 4),
                cancelled: {
                    calls += 1
                    return calls == 3
                })
            fatalError()
        } catch HistoryStore.Failure.cancelled {}
        try verify(store.load(id).data == full.data && files(dir).count == 1)
        try store.apply(.insert(text(String(repeating: "b", count: 80000)), 5))
        try verify(store.list().count == 2 && files(dir).count == 1)
        let url = try files(dir)[0]
        try Data(repeating: 0, count: 80000).write(to: url)
        do {
            _ = try store.load(store.list()[0].id)
            fatalError()
        } catch HistoryStore.Failure.invalid {}
        try verify(store.search(store.list(), "保留", cancelled: { false }).count == 1)
        try fm.removeItem(at: url)
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        try store.apply(.clear(true))
        try verify(store.cleanupPending && fm.fileExists(atPath: url.path))
        try fm.removeItem(at: url)
        try store.apply(.clear(true))
        try verify(!store.cleanupPending)
        try verify(store.usage() == 0 && files(dir).isEmpty)
    }
    static func main() throws {
        let args = CommandLine.arguments
        let token = args.count == 3 ? UUID(uuidString: args[1])! : UUID()
        let dir = fm.temporaryDirectory.appendingPathComponent("clipic-stress-" + token.uuidString)
        if args.count == 3 {
            var info = stat()
            precondition(lstat(dir.path, &info) == 0 && info.st_mode == S_IFDIR | 0o700 && info.st_uid == geteuid())
            let store = try HistoryStore(dir)
            let rows = try store.list()
            try verify(
                rows.count == 33 && rows[0].favorite && rows.allSatisfy { $0.data.isEmpty } && files(dir).count == 32)
            switch args[2] {
            case "before":
                // 在外置文件已经发布、数据库尚未提交时停止整个写入进程。
                try store.apply(
                    .insert(text(String(repeating: "z", count: 70000)), 200000),
                    cancelled: {
                        if (try? files(dir).count) == 33 { _exit(73) }
                        return false
                    })
                fatalError("未到达提交前检查点")
            case "after":
                try store.apply(.insert(text("收藏"), 1))
                _exit(74)
            case "reopen":
                try verify(store.copies(rows[0].id) == 2)
                try sample(dir, "新进程重开列表")
            default: fatalError()
            }
            return
        }
        let count = ProcessInfo.processInfo.environment["STRESS_LONG"] == "1" ? 100000 : 10000
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        try autoreleasepool { try boundaries(dir) }
        print("阶段 当前MiB 峰值MiB 磁盘MiB 外置文件数")
        let start = Date()
        let favorite = try autoreleasepool { () -> UUID in
            let store = try HistoryStore(dir)
            try store.apply(.insert(text("收藏"), 1))
            let id = try store.list()[0].id
            try store.apply(.favorite(id, true))
            try sample(dir, "开始")
            for i in 1...count {
                try autoreleasepool {
                    let clip = i % 10 == 0 ? text(String(repeating: "x", count: 70000) + String(i)) : text("记录 \(i)")
                    try store.apply(.insert(clip, i + 1))
                    let list = try store.list()
                    precondition(
                        list.count == min(200, i) + 1 && list.first?.id == id && list[1].copyOrder == i + 1
                            && list.allSatisfy { $0.data.isEmpty })
                }
                if i % (count / 10) == 0 || i == 200 {
                    try verify(files(dir).count == 20)
                    try sample(dir, "写入\(i)")
                }
            }
            try verify(store.list().last?.title == "记录 \(count-199)")
            try store.apply(.favorite(id, false))
            try verify(store.list().count == 200 && store.list()[0].id == id)
            try store.apply(.favorite(id, true))
            try store.apply(.clear(false))
            try verify(store.list().count == 1 && files(dir).isEmpty)
            for i in 1...32 { try autoreleasepool { try store.apply(.insert(image(i), count + 1 + i)) } }
            try sample(dir, "32张图")
            return id
        }
        for (phase, status) in [("before", Int32(73)), ("after", 74), ("reopen", 0)] {
            let process = Process()
            process.executableURL = Bundle.main.executableURL!
            process.arguments = [token.uuidString, phase]
            try process.run()
            process.waitUntilExit()
            precondition(process.terminationReason == .exit && process.terminationStatus == status)
            try verify(files(dir).count == (phase == "before" ? 33 : 32))
        }
        try autoreleasepool {
            let store = try HistoryStore(dir)
            let rows = try store.list()
            try verify(
                rows.count == 33 && rows.first?.id == favorite && rows.first?.favorite == true
                    && rows[1].copyOrder == count + 33 && files(dir).count == 32)
            try sample(dir, "重开列表")
            for row in rows.dropFirst() {
                try autoreleasepool {
                    let loaded = try store.load(row.id)
                    let original = image(row.copyOrder - count - 1)
                    try verify(store.thumbnail(row.id) != nil && loaded.thumbnail?.width == 96)
                    try verify(
                        loaded.data == original.data && loaded.logicalSize == original.logicalSize
                            && loaded.pixelSize == original.pixelSize)
                }
            }
            let id = rows[1].id
            let clip = try store.load(id)
            let cached = try store.thumbnail(id)!
            let snapshot = Clip.Snapshot(type: clip.type, data: clip.data)
            try verify(Clip.decode(snapshot, storedThumbnail: cached)?.thumbnail === cached)
            try verify(Clip.decode(snapshot, storedThumbnail: nil)?.thumbnail?.width == 96)
            for i in 1...1000 {
                try autoreleasepool {
                    try store.apply(.insert(clip, count + 33 + i))
                    try verify(store.list().count == 33)
                }
                if i % 100 == 0 { try sample(dir, "重复\(i)") }
            }
            try verify(store.copies(id) == 1001 && files(dir).count == 32)
            try store.apply(.delete(id))
            try verify(files(dir).count == 31 && Clip.decode(.init(type: clip.type, data: clip.data)) != nil)
            try store.apply(.clear(true))
            try verify(store.list().isEmpty && files(dir).isEmpty && store.usage() == 0)
            try sample(dir, "清除")
        }
        print("通过，用时", Date().timeIntervalSince(start))
    }
}
