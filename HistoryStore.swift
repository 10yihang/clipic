import AppKit
import CryptoKit
import SQLite3

// 仅在历史串行队列使用。所有正文读完才返回，窗口和解码任务不借用文件路径。
final class HistoryStore {
    enum Failure: Error {
        case database(Int32, Int)
        case capacity, invalid, inUse, cancelled
    }
    private enum Value {
        case text(String)
        case number(Int)
        case bytes(Data)
        case null
    }
    private let directory: URL
    private let db: OpaquePointer
    private let lock: FileHandle
    private let capacity: Int
    private let fm = FileManager.default
    private var statements = [String: OpaquePointer]()
    private var pendingRemoval = Set<String>()
    var cleanupPending: Bool { !pendingRemoval.isEmpty }
    static let inlineLimit = 64 * 1024

    init(_ directory: URL, capacity: Int = 512 * 1024 * 1024) throws {
        self.directory = directory
        self.capacity = capacity
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
            chmod(directory.path, 0o700) == 0
        else { throw Failure.invalid }
        let fd = open(directory.appendingPathComponent("history.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.database(errno, #line) }
        lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.inUse }
        // Foundation 会把 /private/var 规范化回 /var，SQLite NOFOLLOW 需要实际路径。
        guard let root = realpath(directory.path, nil) else { throw Failure.invalid }
        defer { free(root) }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(String(cString: root) + "/history.sqlite", &handle, flags, nil) == SQLITE_OK,
            let handle
        else {
            let code = sqlite3_extended_errcode(handle)
            sqlite3_close(handle)
            throw Failure.database(code, #line)
        }
        db = handle
        try exec(
            "PRAGMA foreign_keys=ON; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA cache_size=-2048; PRAGMA mmap_size=0;"
        )
        switch try integer("PRAGMA user_version") {
        case 0:
            try exec(
                """
                BEGIN IMMEDIATE;
                CREATE TABLE content(id TEXT PRIMARY KEY NOT NULL, digest BLOB NOT NULL, size INTEGER NOT NULL CHECK(size BETWEEN 1 AND 33554432), body BLOB, thumb BLOB);
                CREATE INDEX by_digest ON content(digest,size);
                CREATE TABLE history(id TEXT PRIMARY KEY NOT NULL, content TEXT NOT NULL REFERENCES content(id), type TEXT NOT NULL,
                    title TEXT NOT NULL, seq INTEGER NOT NULL, favorite INTEGER NOT NULL DEFAULT 0, copies INTEGER NOT NULL DEFAULT 1,
                    updated INTEGER NOT NULL DEFAULT (unixepoch()), UNIQUE(content,type));
                CREATE INDEX by_order ON history(favorite DESC,seq DESC);
                PRAGMA user_version=1;
                COMMIT;
                """)
        case 1: break
        default: throw Failure.invalid
        }
        // 进程中止可能发生在文件发布后、提交前，或提交删除后、移除文件前。
        var live = Set<String>()
        try query("SELECT id FROM content WHERE body IS NULL") { live.insert(try self.text($0, 0)) }
        for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where url.pathExtension == "bin" {
            let key = url.deletingPathExtension().lastPathComponent
            if UUID(uuidString: key) != nil && !live.contains(key) { pendingRemoval.insert(key) }
        }
        cleanup()
    }

    private func cleanup() {
        for key in pendingRemoval {
            guard let url = try? file(key) else { continue }
            if unlink(url.path) == 0 || errno == ENOENT { pendingRemoval.remove(key) }
        }
    }

    deinit {
        for stmt in statements.values { sqlite3_finalize(stmt) }
        sqlite3_close(db)
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw Failure.database(sqlite3_extended_errcode(db), #line)
        }
    }

    private func query(_ sql: String, _ values: [Value] = [], row: (OpaquePointer) throws -> Void = { _ in }) throws {
        if statements[sql] == nil {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw Failure.database(sqlite3_extended_errcode(db), #line)
            }
            statements[sql] = statement
        }
        guard let stmt = statements[sql] else { throw Failure.database(sqlite3_extended_errcode(db), #line) }
        defer {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let i = Int32(offset + 1)
            let rc: Int32
            switch value {
            case .text(let s): rc = sqlite3_bind_text(stmt, i, s, Int32(s.utf8.count), copy)
            case .number(let n): rc = sqlite3_bind_int64(stmt, i, Int64(n))
            case .bytes(let b):
                rc = b.withUnsafeBytes { sqlite3_bind_blob(stmt, i, $0.baseAddress, Int32($0.count), copy) }
            case .null: rc = sqlite3_bind_null(stmt, i)
            }
            guard rc == SQLITE_OK else { throw Failure.database(sqlite3_extended_errcode(db), #line) }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: try row(stmt)
            case SQLITE_DONE: return
            default: throw Failure.database(sqlite3_extended_errcode(db), #line)
            }
        }
    }

    private func integer(_ sql: String, _ values: [Value] = []) throws -> Int {
        var result = 0
        try query(sql, values) { result = Int(sqlite3_column_int64($0, 0)) }
        return result
    }

    private func text(_ stmt: OpaquePointer, _ index: Int32) throws -> String {
        guard let p = sqlite3_column_text(stmt, index) else { throw Failure.invalid }
        return String(
            decoding: UnsafeBufferPointer(start: p, count: Int(sqlite3_column_bytes(stmt, index))), as: UTF8.self)
    }

    private func bytes(_ stmt: OpaquePointer, _ index: Int32) throws -> Data {
        guard let p = sqlite3_column_blob(stmt, index) else { throw Failure.invalid }
        return Data(bytes: p, count: Int(sqlite3_column_bytes(stmt, index)))
    }

    private func file(_ key: String) throws -> URL {
        guard UUID(uuidString: key) != nil else { throw Failure.invalid }
        return directory.appendingPathComponent(key + ".bin")
    }

    private func reader(_ key: String, _ size: Int) throws -> FileHandle {
        let fd = open(try file(key).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == size else {
            throw Failure.invalid
        }
        return handle
    }

    private func matches(_ key: String, _ data: Data) throws -> Bool {
        let handle = try reader(key, data.count)
        defer { try? handle.close() }
        return try data.withUnsafeBytes { raw in
            try withUnsafeTemporaryAllocation(byteCount: Self.inlineLimit, alignment: 8) { buf in
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.read(handle.fileDescriptor, buf.baseAddress, min(buf.count, raw.count - offset))
                    guard n > 0 else { throw Failure.invalid }
                    if memcmp(buf.baseAddress!, raw.baseAddress! + offset, n) != 0 { return false }
                    offset += n
                }
                return true
            }
        }
    }

    func list() throws -> [Clip] {
        var rows = [Clip]()
        try query("SELECT id,type,title,favorite,seq FROM history ORDER BY favorite DESC,seq DESC") { s in
            guard let id = UUID(uuidString: try text(s, 0)) else { throw Failure.invalid }
            rows.append(
                Clip(
                    id: id, type: .init(try text(s, 1)), data: Data(), title: try text(s, 2), thumbnail: nil,
                    favorite: sqlite3_column_int(s, 3) != 0, copyOrder: Int(sqlite3_column_int64(s, 4))))
        }
        return rows
    }

    func limitPageCache(_ limited: Bool) {
        // 仅改变页缓存软目标，不在压力通知中强制清理或做磁盘检查点。
        try? exec(limited ? "PRAGMA cache_size=-512" : "PRAGMA cache_size=-2048")
    }

    func thumbnail(_ id: UUID) throws -> CGImage? {
        var image: CGImage?
        try query(
            "SELECT thumb FROM content JOIN history h ON h.content=content.id WHERE h.id=? AND thumb IS NOT NULL",
            [.text(id.uuidString)]
        ) { s in
            image = try decodeThumbnail(s, 0)
        }
        return image
    }

    private func decodeThumbnail(_ s: OpaquePointer, _ column: Int32) throws -> CGImage? {
        guard sqlite3_column_type(s, column) != SQLITE_NULL,
            let source = CGImageSourceCreateWithData(try bytes(s, column) as CFData, nil),
            let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
            (1...96).contains(w), (1...96).contains(h)
        else { return nil }
        return Clip.downsample(source, pixels: 96)
    }

    func load(_ id: UUID) throws -> Clip {
        var clip: Clip?
        try query(
            "SELECT c.id,c.size,c.body,c.digest,h.type,c.thumb FROM content c JOIN history h ON h.content=c.id WHERE h.id=?",
            [.text(id.uuidString)]
        ) { s in
            let size = Int(sqlite3_column_int64(s, 1))
            let type = NSPasteboard.PasteboardType(try text(s, 4))
            guard (1...History.budget).contains(size), [.string, .png, .tiff].contains(type) else {
                throw Failure.invalid
            }
            let data: Data
            if sqlite3_column_type(s, 2) == SQLITE_NULL {
                let handle = try reader(text(s, 0), size)
                defer { try? handle.close() }
                // 大图读入独立匿名页，最后一个贴图引用释放时立即解除映射。
                // 不映射正文文件，删除或外部截断不会影响已贴出的内容。
                if size >= 1024 * 1024 {
                    guard let buffer = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
                        buffer != MAP_FAILED
                    else { throw Failure.invalid }
                    var body = Data(bytesNoCopy: buffer, count: size, deallocator: .unmap)
                    try body.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
                        var offset = 0
                        while offset < raw.count {
                            let n = Darwin.read(handle.fileDescriptor, raw.baseAddress! + offset, raw.count - offset)
                            if n == -1 && errno == EINTR { continue }
                            guard n > 0 else { throw Failure.invalid }
                            offset += n
                        }
                    }
                    data = body
                } else {
                    guard let body = try handle.read(upToCount: size) else { throw Failure.invalid }
                    data = body
                }
            } else {
                data = try bytes(s, 2)
            }
            guard data.count == size, try bytes(s, 3) == Data(SHA256.hash(data: data)) else { throw Failure.invalid }
            // 原图仍校验摘要、像素、方向和密度，已有缩略图不用从大图再解一次。
            clip = Clip.decode(.init(type: type, data: data), storedThumbnail: try? decodeThumbnail(s, 5))
        }
        guard var clip else { throw Failure.invalid }
        clip.id = id
        return clip
    }

    func search(_ rows: [Clip], _ term: String, cancelled: () -> Bool) throws -> [Clip] {
        try rows.filter { row in
            if cancelled() { throw Failure.cancelled }
            if row.title.localizedCaseInsensitiveContains(term) { return true }
            guard row.type == .string, row.title.utf8.count >= 160 else { return false }
            return (try? load(row.id).title.localizedCaseInsensitiveContains(term)) == true
        }
    }

    private func payload(_ clip: Clip, digest: Data, created: inout String?) throws -> String {
        var match: String?
        let args: [Value] = [.bytes(digest), .number(clip.data.count)]
        try query("SELECT id,body FROM content WHERE digest=? AND size=?", args) { s in
            let key = try text(s, 0)
            let same = try sqlite3_column_type(s, 1) == SQLITE_NULL ? matches(key, clip.data) : bytes(s, 1) == clip.data
            if same { match = key }
        }
        if let match { return match }
        let key = UUID().uuidString
        var body = Value.bytes(clip.data)
        if clip.data.count > Self.inlineLimit {
            let url = try file(key)
            try clip.data.write(to: url, options: .atomic)
            created = key
            let handle = try FileHandle(forWritingTo: url)
            try handle.synchronize()
            try handle.close()
            body = .null
        }
        var thumb = Value.null
        if let image = clip.thumbnail {
            let buffer = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(buffer, "public.png" as CFString, 1, nil) else {
                throw Failure.invalid
            }
            CGImageDestinationAddImage(dest, image, nil)
            guard CGImageDestinationFinalize(dest) else { throw Failure.invalid }
            thumb = .bytes(buffer as Data)
        }
        try query("INSERT INTO content VALUES(?,?,?,?,?)", [.text(key)] + args + [body, thumb])
        return key
    }

    enum Change {
        case insert(Clip, Int)
        case favorite(UUID, Bool)
        case delete(UUID)
        case clear(Bool)
    }

    func apply(_ change: Change, cancelled: () -> Bool = { false }) throws {
        guard !cancelled() else { throw Failure.cancelled }
        var digest: Data?
        if case .insert(let clip, _) = change {
            guard !clip.data.isEmpty, clip.data.count <= min(History.budget, capacity) else { throw Failure.capacity }
            digest = Data(SHA256.hash(data: clip.data))
        }
        guard !cancelled() else { throw Failure.cancelled }
        try exec("BEGIN IMMEDIATE")
        var created: String?
        var inserted: String?
        var retired = [String]()
        do {
            switch change {
            case .insert(let clip, let order):
                let key = try payload(clip, digest: digest!, created: &created)
                inserted = key
                let title = String(clip.title.unicodeScalars.prefix(160))
                try query(
                    """
                    INSERT INTO history(id,content,type,title,seq) VALUES(?,?,?,?,?)
                    ON CONFLICT(content,type) DO UPDATE SET seq=max(seq,excluded.seq), copies=copies+1, updated=unixepoch()
                    """,
                    [.text(UUID().uuidString), .text(key), .text(clip.type.rawValue), .text(title), .number(order)])
            case .favorite(let id, let enabled):
                try query(
                    """
                    UPDATE history SET favorite=?1,
                    seq=CASE WHEN favorite=1 THEN (SELECT max(seq)+1 FROM history) ELSE seq END WHERE id=?2 AND favorite<>?1
                    """, [.number(enabled ? 1 : 0), .text(id.uuidString)])
            case .delete(let id): try query("DELETE FROM history WHERE id=? AND favorite=0", [.text(id.uuidString)])
            case .clear(let all): try exec(all ? "DELETE FROM history" : "DELETE FROM history WHERE favorite=0")
            }
            try exec(
                "DELETE FROM history WHERE id IN (SELECT id FROM history WHERE favorite=0 ORDER BY seq DESC LIMIT -1 OFFSET 200)"
            )
            try prune(&retired)
            while try usage() > capacity {
                try exec("DELETE FROM history WHERE id=(SELECT id FROM history WHERE favorite=0 ORDER BY seq LIMIT 1)")
                guard sqlite3_changes(db) == 1 else { throw Failure.capacity }
                try prune(&retired)
            }
            if let inserted, try integer("SELECT count(*) FROM history WHERE content=?", [.text(inserted)]) == 0 {
                throw Failure.capacity
            }
            guard !cancelled() else { throw Failure.cancelled }
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            if let created, (try? integer("SELECT count(*) FROM content WHERE id=?", [.text(created)])) == 0 {
                pendingRemoval.insert(created)
                cleanup()
            }
            throw error
        }
        pendingRemoval.formUnion(retired)
        cleanup()
    }

    private func prune(_ retired: inout [String]) throws {
        try query(
            "DELETE FROM content WHERE NOT EXISTS(SELECT 1 FROM history WHERE history.content=content.id) RETURNING id,body IS NULL"
        ) { s in
            if sqlite3_column_int(s, 1) != 0 { retired.append(try text(s, 0)) }
        }
    }
    func usage() throws -> Int { try integer("SELECT coalesce(sum(size),0) FROM content") }
    func copies(_ id: UUID) throws -> Int {
        try integer("SELECT copies FROM history WHERE id=?", [.text(id.uuidString)])
    }
}
