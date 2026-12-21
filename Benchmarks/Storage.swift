import CryptoKit
import Darwin
import Foundation
import SQLite3

// 独立进程，每次只打开本次实验新建的临时库。不加载 AppKit 或用户配置。
private let fm = FileManager.default
private let kib = 1024
private let mib = 1024 * kib
private let sizes = [(120, 256), (24, 8 * kib), (16, 32 * kib), (16, 128 * kib), (16, 512 * kib), (8, 4 * mib)]
    .flatMap { Array(repeating: $1, count: $0) }
// -1 表示 SQLite 增量 BLOB；其余值为允许直接绑定的最大字节数。
private let incremental = -1
private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private func milliseconds(_ block: () throws -> Void) rethrows -> Double {
    let begin = DispatchTime.now().uptimeNanoseconds
    try block()
    return Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000
}

private func memory() -> (current: Double, peak: Double) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
    let status = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    precondition(status == KERN_SUCCESS)
    return (Double(info.phys_footprint) / Double(mib), Double(info.ledger_phys_footprint_peak) / Double(mib))
}

private func fixture(_ index: Int, length: Int? = nil) -> Data {
    var bytes = Data(count: length ?? sizes[index])
    bytes.withUnsafeMutableBytes { raw in
        let words = raw.bindMemory(to: UInt64.self)
        var state = UInt64(index + 1)
        for i in words.indices {
            state ^= state << 13
            state ^= state >> 7
            state ^= state << 17
            words[i] = state
        }
    }
    return bytes
}

private func diskMiB(_ dir: URL) throws -> Double {
    let files = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
    return try files.reduce(0.0) { sum, url in
        var stat = Darwin.stat()
        guard lstat(url.path, &stat) == 0 else { throw POSIXError(.EIO) }
        return sum + Double(stat.st_blocks) * 512 / Double(mib)
    }
}

private final class Store {
    let dir: URL
    let limit: Int
    let dedup: Bool
    private let db: OpaquePointer
    private var statements: [String: OpaquePointer] = [:]

    init(_ dir: URL, limit: Int, dedup: Bool) {
        self.dir = dir
        self.limit = limit
        self.dedup = dedup
        var handle: OpaquePointer?
        precondition(sqlite3_open(dir.appendingPathComponent("history.sqlite").path, &handle) == SQLITE_OK)
        db = handle!
        exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA cache_size=-2048; PRAGMA mmap_size=0;")
        exec("PRAGMA foreign_keys=ON; PRAGMA wal_autocheckpoint=1000;")
    }

    deinit {
        for stmt in statements.values { sqlite3_finalize(stmt) }
        precondition(sqlite3_close(db) == SQLITE_OK)
    }

    func exec(_ sql: String) {
        precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }

    func create() {
        exec(
            """
            CREATE TABLE payload(id INTEGER PRIMARY KEY, digest BLOB, body BLOB);
            CREATE TABLE history(id INTEGER PRIMARY KEY, title TEXT NOT NULL, content INTEGER NOT NULL REFERENCES payload);
            """)
        if dedup { exec("CREATE INDEX by_digest ON payload(digest)") }
    }

    private func prepare(_ sql: String) -> OpaquePointer {
        if let stmt = statements[sql] { return stmt }
        var stmt: OpaquePointer?
        precondition(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, String(cString: sqlite3_errmsg(db)))
        statements[sql] = stmt!
        return stmt!
    }

    private func reset(_ stmt: OpaquePointer) {
        precondition(sqlite3_reset(stmt) == SQLITE_OK)
        precondition(sqlite3_clear_bindings(stmt) == SQLITE_OK)
    }

    private func bind(_ data: Data, to stmt: OpaquePointer, at position: Int32) {
        let rc = data.withUnsafeBytes { sqlite3_bind_blob(stmt, position, $0.baseAddress, Int32($0.count), transient) }
        precondition(rc == SQLITE_OK)
    }

    func count(_ table: String) -> Int {
        let stmt = prepare("SELECT count(*) FROM \(table)")
        defer { reset(stmt) }
        precondition(sqlite3_step(stmt) == SQLITE_ROW)
        return Int(sqlite3_column_int(stmt, 0))
    }

    private func withBlob(_ id: Int64, write: Bool, _ block: (OpaquePointer) -> Void) {
        var blob: OpaquePointer?
        precondition(sqlite3_blob_open(db, "main", "payload", "body", id, write ? 1 : 0, &blob) == SQLITE_OK)
        block(blob!)
        precondition(sqlite3_blob_close(blob) == SQLITE_OK)
    }

    private var columns: String { limit == incremental ? "p.id,length(p.body)" : "p.id,p.body" }

    private func body(_ stmt: OpaquePointer) throws -> Data {
        let id = sqlite3_column_int64(stmt, 0)
        if limit == incremental {
            var result = Data(count: Int(sqlite3_column_int(stmt, 1)))
            withBlob(id, write: false) { blob in
                result.withUnsafeMutableBytes { bytes in
                    precondition(sqlite3_blob_read(blob, bytes.baseAddress, Int32(bytes.count), 0) == SQLITE_OK)
                }
            }
            return result
        }
        if sqlite3_column_type(stmt, 1) == SQLITE_NULL {
            return try Data(contentsOf: dir.appendingPathComponent("\(id).bin"))
        }
        return Data(bytes: sqlite3_column_blob(stmt, 1)!, count: Int(sqlite3_column_bytes(stmt, 1)))
    }

    func read(_ row: Int) throws -> Data {
        let stmt = prepare("SELECT \(columns) FROM history h JOIN payload p ON h.content=p.id WHERE h.id=?")
        defer { reset(stmt) }
        precondition(sqlite3_bind_int64(stmt, 1, Int64(row)) == SQLITE_OK)
        precondition(sqlite3_step(stmt) == SQLITE_ROW)
        return try body(stmt)
    }

    private func existing(_ digest: Data, _ data: Data) throws -> Int64? {
        let stmt = prepare("SELECT \(columns) FROM payload p WHERE digest=?")
        defer { reset(stmt) }
        bind(digest, to: stmt, at: 1)
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            if sqlite3_column_type(stmt, 1) == SQLITE_NULL {
                let path = dir.appendingPathComponent("\(id).bin").path
                guard let file = fopen(path, "rb") else { throw POSIXError(.EIO) }
                defer { fclose(file) }
                let same = data.withUnsafeBytes { bytes in
                    withUnsafeTemporaryAllocation(byteCount: 64 * kib, alignment: 8) { buf in
                        for offset in stride(from: 0, to: bytes.count, by: buf.count) {
                            let n = min(buf.count, bytes.count - offset)
                            guard fread(buf.baseAddress, 1, n, file) == n,
                                memcmp(buf.baseAddress!, bytes.baseAddress! + offset, n) == 0
                            else { return false }
                        }
                        return fgetc(file) == EOF
                    }
                }
                guard ferror(file) == 0 else { throw POSIXError(.EIO) }
                if same { return id }
            } else if try body(stmt) == data {
                return id
            }
            rc = sqlite3_step(stmt)
        }
        precondition(rc == SQLITE_DONE)
        return nil
    }

    func insert(_ row: Int, _ data: Data, interrupt: Bool = false) throws {
        let digest = dedup ? Data(SHA256.hash(data: data)) : nil
        exec("BEGIN IMMEDIATE")
        let hit = try digest.flatMap { try existing($0, data) }
        let key = hit ?? Int64(row)
        if hit == nil {
            let stmt = prepare("INSERT INTO payload VALUES(?,?,?)")
            precondition(sqlite3_bind_int64(stmt, 1, key) == SQLITE_OK)
            if let digest { bind(digest, to: stmt, at: 2) }
            if limit == incremental {
                precondition(sqlite3_bind_zeroblob(stmt, 3, Int32(data.count)) == SQLITE_OK)
            } else if data.count <= limit {
                bind(data, to: stmt, at: 3)
            } else {
                let file = dir.appendingPathComponent("\(key).bin")
                try data.write(to: file, options: .atomic)
                let handle = try FileHandle(forWritingTo: file)
                try handle.synchronize()
                try handle.close()
                precondition(sqlite3_bind_null(stmt, 3) == SQLITE_OK)
            }
            precondition(sqlite3_step(stmt) == SQLITE_DONE)
            reset(stmt)
            if limit == incremental {
                withBlob(key, write: true) { blob in
                    data.withUnsafeBytes { bytes in
                        for offset in stride(from: 0, to: bytes.count, by: 64 * kib) {
                            let n = min(64 * kib, bytes.count - offset)
                            precondition(
                                sqlite3_blob_write(blob, bytes.baseAddress! + offset, Int32(n), Int32(offset))
                                    == SQLITE_OK)
                        }
                    }
                }
            }
        }
        let stmt = prepare("INSERT INTO history VALUES(?, '剪贴板记录 ' || ?, ?)")
        for (position, value) in [Int64(row), Int64(row), key].enumerated() {
            precondition(sqlite3_bind_int64(stmt, Int32(position + 1), value) == SQLITE_OK)
        }
        precondition(sqlite3_step(stmt) == SQLITE_DONE)
        reset(stmt)
        if interrupt { _exit(73) }
        exec("COMMIT")
    }

    // 中止实验重开后只有一个访问者，没有在途写入或窗口租用。
    func collectOrphans() throws -> Int {
        let stmt = prepare("SELECT id FROM payload WHERE body IS NULL")
        defer { reset(stmt) }
        var live = Set<String>()
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            live.insert("\(sqlite3_column_int64(stmt, 0)).bin")
            rc = sqlite3_step(stmt)
        }
        precondition(rc == SQLITE_DONE)
        var removed = 0
        for url in try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        where url.pathExtension == "bin" && !live.contains(url.lastPathComponent) {
            try fm.removeItem(at: url)
            removed += 1
        }
        return removed
    }

    func list() -> Int {
        let stmt = prepare("SELECT id,title,content FROM history ORDER BY id DESC LIMIT 200")
        defer { reset(stmt) }
        var n = 0
        var rc = sqlite3_step(stmt)
        while rc == SQLITE_ROW {
            precondition(sqlite3_column_text(stmt, 1) != nil)
            n += 1
            rc = sqlite3_step(stmt)
        }
        precondition(rc == SQLITE_DONE)
        return n
    }
}

private func p95(_ samples: [Double]) -> Double {
    samples.sorted()[Int(ceil(Double(samples.count) * 0.95)) - 1]
}

private func measure(_ dir: URL, limit: Int, dedup: Bool, repeated: Bool) throws {
    let store = Store(dir, limit: limit, dedup: dedup)
    store.create()
    let base = memory().current
    var writes = [Double]()
    var bigWrites = [Double]()
    var reads = [Double]()
    var bigReads = [Double]()
    var high = 0.0
    func index(_ row: Int) -> Int { repeated ? row - row % 2 : row }
    for i in sizes.indices {
        let id = i * 37 % sizes.count
        try autoreleasepool {
            let data = fixture(index(id))
            let ms = try milliseconds { try store.insert(id, data) }
            writes.append(ms)
            if data.count == 4 * mib { bigWrites.append(ms) }
        }
        if i % 10 == 9 { high = max(high, try diskMiB(dir)) }
    }
    let expected = repeated && dedup ? 100 : 200
    precondition(store.count("history") == 200 && store.count("payload") == expected)
    let writePeak = memory().peak
    store.exec("PRAGMA wal_checkpoint(TRUNCATE)")
    let disk = try diskMiB(dir)
    for i in sizes.indices {
        let row = i * 73 % sizes.count
        try autoreleasepool {
            var result = Data()
            let ms = try milliseconds { result = try store.read(row) }
            reads.append(ms)
            if result.count == 4 * mib { bigReads.append(ms) }
            let correct = fixture(index(row))
            precondition(result == correct)
        }
    }
    let metrics = [
        writes.reduce(0, +), p95(writes), bigWrites.max()!, p95(reads), bigReads.max()!, base, writePeak, memory().peak,
        disk, high,
    ]
    print(metrics.map { String(format: "%.3f", $0) }.joined(separator: ","))
}

private func reopen(_ dir: URL, limit: Int, dedup: Bool, repeated: Bool) throws {
    var store: Store!
    let first = milliseconds {
        store = Store(dir, limit: limit, dedup: dedup)
        precondition(store.list() == 200)
    }
    let lists = (0..<100).map { _ in milliseconds { precondition(store.list() == 200) } }
    let mem = memory().current
    var data = Data()
    let firstRead = try milliseconds { data = try store.read(199) }
    let correct = fixture(repeated ? 198 : 199)
    precondition(data == correct)
    print([first, p95(lists), mem, firstRead].map { String(format: "%.3f", $0) }.joined(separator: ","))
}

private func run() throws {
    let token = UUID().uuidString
    let dir = fm.temporaryDirectory.appendingPathComponent("clipic-bench-" + token)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: dir) }
    func child(_ phase: String, _ limit: Int, _ dedup: Bool, _ repeated: Bool) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = Bundle.main.executableURL!
        process.arguments = [phase, token, String(limit), String(dedup), String(repeated)]
        process.standardOutput = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        precondition(process.terminationStatus == (phase.hasPrefix("interrupt") ? 73 : 0))
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func clearTrial() throws {
        for file in try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) { try fm.removeItem(at: file) }
    }
    let layouts = [
        ("blob", Int.max), ("incremental", incremental), ("file", 0), ("mix16", 16 * kib), ("mix64", 64 * kib),
        ("mix256", 256 * kib),
    ]
    print(
        "round,layout,repeated,dedup,writeTotalMs,writeP95Ms,write4MaxMs,readP95Ms,read4MaxMs,baseMiB,writePeakMiB,peakMiB,checkpointMiB,sampledDiskMaxMiB,openListMs,listP95Ms,listMiB,first4Ms"
    )
    for round in 0..<3 {
        for repeated in [false, true] {
            for j in layouts.indices {
                let (name, limit) = layouts[(j + round * 2) % layouts.count]
                for dedup in (round == 1 ? [true, false] : [false, true]) {
                    let a = try child("measure", limit, dedup, repeated)
                    let b = try child("reopen", limit, dedup, repeated)
                    print("\(round+1),\(name),\(repeated),\(dedup),\(a),\(b)")
                    fflush(stdout)
                    try clearTrial()
                }
            }
        }
    }
    FileHandle.standardError.write(
        Data(
            "test,round,layout,baseMiB,writeMs,writePeakMiB,duplicateMs,duplicatePeakMiB,diskMiB,stableMiB,readPeakMiB\n"
                .utf8))
    for round in 0..<3 {
        let big = [("blob", Int.max), ("incremental", incremental), ("file", 0)]
        for j in big.indices {
            let (name, limit) = big[(round + j) % big.count]
            let row = try child("big", limit, true, false)
            FileHandle.standardError.write(Data("32MiB,\(round+1),\(name),\(row)\n".utf8))
            try clearTrial()
        }
    }
    for (name, limit) in layouts {
        for phase in ["interruptBefore", "interruptAfter"] {
            let before = phase == "interruptBefore"
            _ = try child(phase, limit, true, false)
            try autoreleasepool {
                let store = Store(dir, limit: limit, dedup: true)
                let expected = before ? 1 : 2
                precondition(store.count("history") == expected && store.count("payload") == expected)
                let removed = try store.collectOrphans()
                precondition(removed == (before && limit != incremental && limit < 4 * mib ? 1 : 0))
                let good = try store.read(198)
                precondition(good == fixture(198))
                if !before {
                    let committed = try store.read(199)
                    precondition(committed == fixture(199))
                }
                try store.insert(200, fixture(198))
                store.exec(
                    "DELETE FROM history WHERE id=198; DELETE FROM payload WHERE NOT EXISTS (SELECT 1 FROM history WHERE content=payload.id)"
                )
                let remaining = try store.read(200)
                precondition(remaining == good && store.count("payload") == expected)
                FileHandle.standardError.write(Data("通过 \(name) \(phase) 回收 \(removed) 个孤立文件，共享内容可读\n".utf8))
            }
            try clearTrial()
        }
    }
}

let args = CommandLine.arguments
if args.count == 1 {
    try run()
} else {
    precondition(args.count == 6)
    let token = UUID(uuidString: args[2])!.uuidString
    let dir = fm.temporaryDirectory.appendingPathComponent("clipic-bench-" + token)
    var info = Darwin.stat()
    precondition(lstat(dir.path, &info) == 0 && info.st_uid == geteuid() && info.st_mode == S_IFDIR | 0o700)
    let files = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
    if args[1] == "reopen" {
        for file in files {
            precondition(
                lstat(file.path, &info) == 0 && info.st_uid == geteuid() && info.st_mode & S_IFMT == S_IFREG
                    && info.st_nlink == 1)
        }
    } else {
        precondition(files.isEmpty)
    }
    let limit = Int(args[3])!
    let dedup = Bool(args[4])!
    let repeated = Bool(args[5])!
    switch args[1] {
    case "measure": try measure(dir, limit: limit, dedup: dedup, repeated: repeated)
    case "reopen": try reopen(dir, limit: limit, dedup: dedup, repeated: repeated)
    case "big":
        let store = Store(dir, limit: limit, dedup: true)
        store.create()
        let data = fixture(1, length: 32 * mib)
        let base = memory().current
        let write = try milliseconds { try store.insert(1, data) }
        let writePeak = memory().peak
        let duplicate = try milliseconds { try store.insert(2, data) }
        precondition(store.count("payload") == 1)
        let peak = memory().peak
        let disk = try diskMiB(dir)
        store.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        let stable = try diskMiB(dir)
        let copy = try store.read(2)
        precondition(copy == data)
        print(
            [base, write, writePeak, duplicate, peak, disk, stable, memory().peak].map { String(format: "%.3f", $0) }
                .joined(
                    separator: ","))
    case "interruptBefore", "interruptAfter":
        let store = Store(dir, limit: limit, dedup: true)
        store.create()
        try store.insert(198, fixture(198))
        try store.insert(199, fixture(199), interrupt: args[1] == "interruptBefore")
        _exit(73)
    default: fatalError("未知实验阶段")
    }
}
