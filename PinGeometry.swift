import CoreGraphics

/// 屏幕坐标，左下原点。frame 是完整内容，不含鼠标边带，也不受窗口裁剪影响。
struct PinGeometry {
    static let margin: CGFloat = 7
    private(set) var base: CGSize
    private(set) var scale: CGFloat = 1
    private(set) var frame: CGRect

    init(size: CGSize, center: CGPoint) {
        base = size
        frame = CGRect(
            x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
    }

    mutating func move(to origin: CGPoint, in area: CGRect) {
        let dx = min(frame.width, 36)
        let dy = min(frame.height, 36)
        frame.origin = CGPoint(
            x: min(area.maxX - dx, max(area.minX + dx - frame.width, origin.x)),
            y: min(area.maxY - dy, max(area.minY + dy - frame.height, origin.y)))
    }

    func viewport(in area: CGRect) -> CGRect {
        frame.insetBy(dx: -Self.margin, dy: -Self.margin).intersection(area).integral
    }

    mutating func zoom(to value: CGFloat, at anchor: CGPoint) {
        guard value.isFinite else { return }
        let next = min(10, max(0.05, value))
        let ratio = next / scale
        frame = CGRect(
            x: anchor.x + (frame.minX - anchor.x) * ratio,
            y: anchor.y + (frame.minY - anchor.y) * ratio,
            width: base.width * next, height: base.height * next)
        scale = next
    }

    mutating func rotate() {
        base = CGSize(width: base.height, height: base.width)
        frame = CGRect(
            x: frame.midX - frame.height / 2, y: frame.midY - frame.width / 2,
            width: frame.height, height: frame.width)
    }

    func edge(at point: CGPoint) -> CGPoint {
        guard frame.insetBy(dx: -Self.margin, dy: -Self.margin).integral.contains(point) else { return .zero }
        return CGPoint(
            x: point.x < frame.minX ? -1 : (point.x >= frame.maxX ? 1 : 0),
            y: point.y < frame.minY ? -1 : (point.y >= frame.maxY ? 1 : 0))
    }

    func dragged(edge: CGPoint, dx: CGFloat, dy: CGFloat) -> PinGeometry {
        var result = self
        let anchor = CGPoint(
            x: edge.x < 0 ? frame.maxX : frame.minX,
            y: edge.y > 0 ? frame.minY : frame.maxY)
        let x = dx * edge.x
        let y = dy * edge.y
        let delta =
            edge.x == 0
            ? y / base.height
            : edge.y == 0
                ? x / base.width
                : (x * base.width + y * base.height) / (base.width * base.width + base.height * base.height)
        result.zoom(to: scale + delta, at: anchor)
        return result
    }
}
