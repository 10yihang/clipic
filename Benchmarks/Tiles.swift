import Compression
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO

// 独立的源像素实验。无窗口、无剪贴板、无用户路径输入。坐标以图像左上角为原点。
private let fm = FileManager.default
private let mib = 1048576.0
let space = CGColorSpace(name: CGColorSpace.sRGB)!
let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
private let sizes = ["4k": (3840, 2160), "8k": (7680, 4320), "detail": (7680, 4320), "odd": (9103, 5101)]
private let edges = [256, 512, 1024]
private enum Failure: Error { case pressure, invalid, mismatch, child }

func memory() -> (current: Double, peak: Double) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
    let result = withUnsafeMutablePointer(to: &info) { p in
        p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    precondition(result == KERN_SUCCESS)
    return (Double(info.phys_footprint) / mib, Double(info.ledger_phys_footprint_peak) / mib)
}
func checkPressure() throws {
    var level: Int32 = 0
    var length = MemoryLayout.size(ofValue: level)
    guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &length, nil, 0) == 0, level == 1 else {
        throw Failure.pressure
    }
}
func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e6 }
private func csv(_ values: [Double]) -> String { values.map { String(format: "%.3f", $0) }.joined(separator: ",") }
private func disk(_ url: URL) throws -> Double {
    var st = stat()
    guard lstat(url.path, &st) == 0 else { throw Failure.invalid }
    return Double(st.st_blocks) * 512 / mib
}

struct Rect {
    let x, y, w, h: Int
    var frame: CGRect { CGRect(x: x, y: y, width: w, height: h) }
}
private func trajectory(_ w: Int, _ h: Int, _ zoom: Int) -> [Rect] {
    let width = 3024 / zoom
    let height = (1898 + zoom - 1) / zoom
    let right = w - width
    let bottom = h - height
    // 24 次短移，四次跳转；故意不对齐图块，最后覆盖四角。
    let dx = min(89, right / 12)
    let dy = min(41, bottom / 12)
    let pan = (0...24).map { i -> Rect in
        let t = min(i, 24 - i)
        return Rect(x: (right - 12 * dx) / 2 + t * dx, y: (bottom - 12 * dy) / 2 + t * dy, w: width, h: height)
    }
    return pan + [(right, bottom), (0, bottom), (right, 0), (0, 0)].map { Rect(x: $0, y: $1, w: width, h: height) }
}
func fixture(_ url: URL, _ w: Int, _ h: Int, detailed: Bool, seed initial: UInt64 = 12345) throws {
    let ctx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: flags)!
    let pixels = ctx.data!.assumingMemoryBound(to: UInt32.self)
    var seed = initial
    for y in 0..<h {
        for x in 0..<w {
            let line = x % 113 == 0 || y % 71 == 0
            let bar = y % 37 < 9 && x % 53 < 34
            var color: UInt32 = line ? 0xff17_9ebe : (bar ? 0xff12_2030 : 0xffe1_e7e9)
            if y < 96 || (detailed && y % 6 == 0) {
                seed ^= seed << 13
                seed ^= seed >> 7
                seed ^= seed << 17
                color = 0xff00_0000 | UInt32(truncatingIfNeeded: seed)
            } else if x % 389 < 7 {
                color = 0x8060_0010
            }
            pixels[y * w + x] = color
        }
    }
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil),
        let image = ctx.makeImage()
    else { throw Failure.invalid }
    CGImageDestinationAddImage(
        dest, image, [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { throw Failure.invalid }
}
private func buffer(_ size: Int, mapped: Bool) -> Data {
    if mapped {
        guard let base = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), base != MAP_FAILED
        else {
            perror("mmap")
            exit(1)
        }
        return Data(bytesNoCopy: base, count: size, deallocator: .unmap)
    }
    return Data(count: size)
}
func draw(_ image: CGImage, width: Int, height: Int, mapped: Bool = false) -> Data {
    var output = buffer(width * height * 4, mapped: mapped)
    output.withUnsafeMutableBytes { raw in
        let ctx = CGContext(
            data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: space, bitmapInfo: flags)!
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return output
}
func opened(_ data: Data, cache: Bool) throws -> CGImage {
    let options = [kCGImageSourceShouldCache: cache] as CFDictionary
    guard let source = CGImageSourceCreateWithData(data as CFData, options),
        let image = CGImageSourceCreateImageAtIndex(source, 0, options)
    else { throw Failure.invalid }
    return image
}
private func copy(
    _ from: UnsafeRawPointer, stride: Int, x: Int, y: Int, into: UnsafeMutableRawPointer, destStride: Int, w: Int,
    h: Int
) {
    for row in 0..<h { memcpy(into + row * destStride, from + (y + row) * stride + x * 4, w * 4) }
}

// 一个临时文件，开头是每个独立 LZ4 块的偏移量表。仅由本轮测试创建和使用。
struct Layout {
    let w, h, edge: Int
    var mapped = false
    var cols: Int { (w + edge - 1) / edge }
    var count: Int { cols * ((h + edge - 1) / edge) }
    var header: Int { (count + 1) * 8 }
    func bounds(_ i: Int) -> Rect {
        let x = i % cols * edge
        let y = i / cols * edge
        return Rect(x: x, y: y, w: min(w - x, edge), h: min(h - y, edge))
    }
    func build(_ file: URL, png: Data, strips: Bool) throws {
        let source = try opened(png, cache: strips)
        let rows = strips ? 1 : count / cols
        try Data(count: header).write(to: file, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        var offsets = [UInt64(header)]
        // 分条构建时让 ImageIO 复用解码结果，不再生成整张 BGRA 副本。
        for first in stride(from: 0, to: count, by: rows * cols) {
            try checkPressure()
            try autoreleasepool {
                let top = bounds(first).y
                let height = min(h - top, rows * edge)
                guard let part = source.cropping(to: CGRect(x: 0, y: top, width: w, height: height)) else {
                    throw Failure.invalid
                }
                let pixels = draw(part, width: w, height: height, mapped: mapped)
                try pixels.withUnsafeBytes { raw in
                    for i in first..<min(count, first + rows * cols) {
                        try autoreleasepool {
                            let r = bounds(i)
                            let n = r.w * r.h * 4
                            var block = Data(count: n)
                            var encoded = Data(count: n + n / 8 + 1024)
                            let length = encoded.withUnsafeMutableBytes { (dest: UnsafeMutableRawBufferPointer) in
                                block.withUnsafeMutableBytes { (src: UnsafeMutableRawBufferPointer) in
                                    copy(
                                        raw.baseAddress!, stride: w * 4, x: r.x, y: r.y - top, into: src.baseAddress!,
                                        destStride: r.w * 4, w: r.w, h: r.h)
                                    return compression_encode_buffer(
                                        dest.baseAddress!.assumingMemoryBound(to: UInt8.self), dest.count,
                                        src.baseAddress!.assumingMemoryBound(to: UInt8.self), n, nil, COMPRESSION_LZ4)
                                }
                            }
                            guard length > 0 else { throw Failure.invalid }
                            try handle.write(contentsOf: encoded.prefix(length))
                            offsets.append(offsets.last! + UInt64(length))
                        }
                    }
                }
            }
        }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: offsets.withUnsafeBytes { Data($0) })
        try handle.synchronize()
    }
}
final class Tiles {
    let layout: Layout, handle: FileHandle, offsets: [UInt64]
    private var cache = [Int: Data]()
    private(set) var decoded = 0, high = 0
    init(_ layout: Layout, _ url: URL) throws {
        self.layout = layout
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw Failure.invalid }
        handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size >= layout.header else {
            throw Failure.invalid
        }
        let size = UInt64(st.st_size)
        guard let bytes = try handle.read(upToCount: layout.header), bytes.count == layout.header else {
            throw Failure.invalid
        }
        offsets = bytes.withUnsafeBytes { raw in
            (0...layout.count).map { raw.loadUnaligned(fromByteOffset: $0 * 8, as: UInt64.self) }
        }
        guard offsets.first == UInt64(layout.header), offsets.last == size else { throw Failure.invalid }
    }
    private func tile(_ i: Int, _ r: Rect) throws -> Data {
        if let hit = cache[i] { return hit }
        let n = r.w * r.h * 4
        let start = offsets[i]
        let end = offsets[i + 1]
        guard start < end, end - start <= n + n / 8 + 1024 else { throw Failure.invalid }
        try handle.seek(toOffset: start)
        guard let data = try handle.read(upToCount: Int(end - start)), data.count == end - start else {
            throw Failure.invalid
        }
        var block = buffer(n, mapped: layout.mapped)
        let length = block.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                compression_decode_buffer(
                    out.baseAddress!.assumingMemoryBound(to: UInt8.self), n,
                    input.baseAddress!.assumingMemoryBound(to: UInt8.self), input.count, nil, COMPRESSION_LZ4)
            }
        }
        guard length == n else { throw Failure.invalid }
        decoded += 1
        cache[i] = block
        return block
    }
    func render(_ v: Rect) throws -> Data {
        var output = Data(count: v.w * v.h * 4)
        try output.withUnsafeMutableBytes { raw in try render(v, into: raw, stride: v.w * 4) }
        return output
    }
    func render(_ v: Rect, into raw: UnsafeMutableRawBufferPointer, stride: Int) throws {
        guard v.x >= 0, v.y >= 0, v.w > 0, v.h > 0, v.w <= layout.w - v.x, v.h <= layout.h - v.y,
            stride >= v.w * 4, raw.count / stride >= v.h
        else { throw Failure.invalid }
        let edge = layout.edge
        var keys = [Int]()
        for y in v.y / edge...(v.y + v.h - 1) / edge {
            for x in v.x / edge...(v.x + v.w - 1) / edge { keys.append(y * layout.cols + x) }
        }
        let visible = Set(keys)
        cache = cache.filter { visible.contains($0.key) }
        for i in keys {
            let r = layout.bounds(i)
            let x = max(r.x, v.x)
            let y = max(r.y, v.y)
            let block = try tile(i, r)
            block.withUnsafeBytes { src in
                copy(
                    src.baseAddress!, stride: r.w * 4, x: x - r.x, y: y - r.y,
                    into: raw.baseAddress! + (y - v.y) * stride + (x - v.x) * 4, destStride: stride,
                    w: min(r.x + r.w, v.x + v.w) - x, h: min(r.y + r.h, v.y + v.h) - y)
            }
        }
        high = max(high, cache.values.reduce(0) { $0 + $1.count })
    }
}

private func trial(_ dir: URL, _ name: String, _ mode: String, _ edge: Int, _ zoom: Int) throws {
    try checkPressure()
    guard let (w, h) = sizes[name], edges.contains(edge), [1, 2, 4].contains(zoom) else { throw Failure.invalid }
    let url = dir.appendingPathComponent(name + ".png")
    let pack = dir.appendingPathComponent("\(name)-\(edge).pack")
    if mode == "fixture" {
        guard !fm.fileExists(atPath: url.path) else { throw Failure.invalid }
        try fixture(url, w, h, detailed: name == "detail")
        return
    }
    var st = stat()
    guard lstat(url.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size <= 32 * 1024 * 1024 else {
        throw Failure.invalid
    }
    let png = try Data(contentsOf: url)
    guard png.count <= 32 * 1024 * 1024 else { throw Failure.invalid }
    let layout = Layout(w: w, h: h, edge: edge)
    let base = memory().current
    let start = now()
    if mode == "build" || mode == "strips" {
        try layout.build(pack, png: png, strips: mode == "strips")
        let elapsed = now() - start
        let buildPeak = memory().peak
        let digest = SHA256.hash(data: try Data(contentsOf: pack)).map { String(format: "%02x", $0) }.joined()
        print(digest + "," + csv([Double(png.count) / mib, try disk(pack), elapsed, base, buildPeak]))
        return
    }
    let viewports = trajectory(w, h, zoom)
    var full: Data?
    var image: CGImage?
    var tiles: Tiles?
    switch mode {
    case "full": full = try autoreleasepool { try draw(opened(png, cache: false), width: w, height: h) }
    case "crop", "cached": image = try opened(png, cache: mode == "cached")
    case "tiles": tiles = try Tiles(layout, pack)
    default: throw Failure.invalid
    }
    var digest = SHA256()
    var times = [Double]()
    var misses = [Int]()
    for (i, v) in viewports.enumerated() {
        try checkPressure()
        try autoreleasepool {
            let before = tiles?.decoded ?? 0
            let begin = i == 0 ? start : now()
            let output: Data
            if let full {
                var region = Data(count: v.w * v.h * 4)
                region.withUnsafeMutableBytes { dst in
                    full.withUnsafeBytes { src in
                        copy(
                            src.baseAddress!, stride: w * 4, x: v.x, y: v.y, into: dst.baseAddress!,
                            destStride: v.w * 4, w: v.w, h: v.h)
                    }
                }
                output = region
            } else if let image, let part = image.cropping(to: v.frame) {
                output = draw(part, width: v.w, height: v.h)
            } else if let tiles {
                output = try tiles.render(v)
            } else {
                throw Failure.invalid
            }
            times.append(now() - begin)
            misses.append((tiles?.decoded ?? 0) - before)
            digest.update(data: output)
        }
    }
    let pan = times[1...24].sorted()
    let jumps = times.suffix(4)
    let peak = memory().peak
    let live = withExtendedLifetime((full, image, tiles, png)) { memory().current }
    let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
    print(
        hash + ","
            + csv([
                times[0], (pan[11] + pan[12]) / 2, pan[22], jumps.reduce(0, +) / 4, base, live, peak,
                Double(tiles?.high ?? 0) / mib, Double(misses[0]), Double(misses[1...24].reduce(0, +)) / 24,
            ]))
}

private func run() throws {
    let token = UUID().uuidString
    let dir = fm.temporaryDirectory.appendingPathComponent("clipic-tiles-" + token)
    try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: dir) }
    func child(_ name: String, _ mode: String, _ edge: Int = 512, _ zoom: Int = 2) throws -> String {
        let task = Process()
        let pipe = Pipe()
        task.executableURL = Bundle.main.executableURL!
        task.arguments = [token, name, mode, String(edge), String(zoom)]
        task.standardOutput = pipe
        try task.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationReason == .exit, task.terminationStatus == 0 else { throw Failure.child }
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let quick = CommandLine.arguments.contains("--quick")
    let names = quick ? ["8k"] : ["4k", "8k", "detail", "odd"]
    print(
        "round,source,zoom,mode,tile,firstMs,panMedianMs,panP95Ms,jumpMeanMs,baseMiB,liveMiB,peakMiB,maxTilesMiB,firstTiles,panNewTiles"
    )
    FileHandle.standardError.write(Data("round,source,method,tile,pngMiB,diskMiB,buildMs,baseMiB,buildPeakMiB\n".utf8))
    for name in names {
        _ = try child(name, "fixture")
        for round in 1...(quick ? 1 : 3) {
            for i in edges.indices {
                let edge = edges[(i + round - 1) % edges.count]
                var digest: Substring?
                for method in ["build", "strips"] {
                    let parts = try child(name, method, edge).split(separator: ",", maxSplits: 1)
                    guard parts.count == 2 else { throw Failure.invalid }
                    if let digest, digest != parts[0] { throw Failure.mismatch }
                    digest = parts[0]
                    FileHandle.standardError.write(Data("\(round),\(name),\(method),\(edge),\(parts[1])\n".utf8))
                    if method == "build" { try fm.removeItem(at: dir.appendingPathComponent("\(name)-\(edge).pack")) }
                }
            }
            for zoom in quick ? [2] : [1, 2, 4] {
                let cases = [("full", 512), ("crop", 512), ("cached", 512)] + edges.map { ("tiles", $0) }
                var reference: Substring?
                for i in cases.indices {
                    let (mode, edge) = cases[i == 0 ? 0 : 1 + (i + round - 2) % (cases.count - 1)]
                    let result = try child(name, mode, edge, zoom).split(separator: ",", maxSplits: 1)
                    guard result.count == 2 else { throw Failure.invalid }
                    if reference == nil { reference = result[0] }
                    guard reference == result[0] else {
                        print("像素不一致", name, mode, edge, zoom)
                        throw Failure.mismatch
                    }
                    print("\(round),\(name),\(zoom),\(mode),\(mode=="tiles" ? edge : 0),\(result[1])")
                    fflush(stdout)
                }
            }
            for edge in edges { try fm.removeItem(at: dir.appendingPathComponent("\(name)-\(edge).pack")) }
        }
    }
}
#if !TILE_WINDOWS
    @main
    private enum TileCLI {
        static func main() {
            let args = CommandLine.arguments
            do {
                if args.count == 1 || args.dropFirst().elementsEqual(["--quick"]) {
                    try run()
                } else {
                    guard args.count == 6, let token = UUID(uuidString: args[1]), let edge = Int(args[4]),
                        let zoom = Int(args[5])
                    else { throw Failure.invalid }
                    let dir = fm.temporaryDirectory.appendingPathComponent("clipic-tiles-" + token.uuidString)
                    var st = stat()
                    guard lstat(dir.path, &st) == 0, st.st_uid == geteuid(), st.st_mode == S_IFDIR | 0o700 else {
                        throw Failure.invalid
                    }
                    try trial(dir, args[2], args[3], edge, zoom)
                }
            } catch {
                FileHandle.standardError.write(Data("实验中止：\(error)\n".utf8))
                exit(1)
            }
        }
    }
#endif
