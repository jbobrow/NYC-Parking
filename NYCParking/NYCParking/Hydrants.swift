import MapKit

/// The curb that fire hydrants keep clear: no standing within 15 feet either
/// side of one (NYC Traffic Rules § 4-08(e)(2)). Each hydrant in `hydrants.bin`
/// (built by scripts/build_hydrants.py) goes to the curb of the nearest block
/// face, and its 30 feet are drawn up close with the other anytime zones.
/// The rules at one spot on the curb (`CurbSpot`) count them too; the whole
/// block's countdown and verdict don't.
final class HydrantZones: Sendable {
    /// One per hydrant on a block face we have: 30 feet of the block's curve,
    /// cut off at the ends of the block.
    let curves: [[CLLocationCoordinate2D]]
    /// The same 30 feet, by block face, in meters along its curve.
    let stretches: [String: [ClosedRange<Double>]]

    /// 15 feet.
    static let reachMeters = 4.572
    /// How far a hydrant can be from a block's curve (down the middle of the
    /// parking lane) and still be on its curb: the lane's half width, the curb,
    /// the hydrant's set back on the sidewalk and some survey error. Short of a
    /// narrow street's far curb, so a hydrant on a side we have no rules for
    /// isn't drawn across the street.
    static let maxOffsetMeters = 6.0

    init(curves: [[CLLocationCoordinate2D]], stretches: [String: [ClosedRange<Double>]]) {
        self.curves = curves
        self.stretches = stretches
    }

    /// The bundled hydrants on `index`'s block faces, or nil if the file is
    /// missing or none match.
    static func bundled(for index: SegmentIndex) -> HydrantZones? {
        guard let url = Bundle.main.url(forResource: "hydrants", withExtension: "bin"),
              let data = try? Data(contentsOf: url) else { return nil }
        let zones = HydrantZones(hydrants: decode(data), on: index.segments)
        return zones.curves.isEmpty ? nil : zones
    }

    /// Pairs of little-endian Int32: latitude, longitude, in millionths of a degree.
    static func decode(_ data: Data) -> [CLLocationCoordinate2D] {
        data.withUnsafeBytes { raw in
            (0..<raw.count / 8).map { i in
                func degrees(_ offset: Int) -> Double {
                    Double(Int32(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: Int32.self))) / 1e6
                }
                return CLLocationCoordinate2D(latitude: degrees(i * 8), longitude: degrees(i * 8 + 4))
            }
        }
    }

    convenience init(hydrants: [CLLocationCoordinate2D], on segments: [ParkingSegment]) {
        let grid = EdgeGrid(segments)
        var curves: [[CLLocationCoordinate2D]] = []
        var stretches: [String: [ClosedRange<Double>]] = [:]
        curves.reserveCapacity(hydrants.count)
        for hydrant in hydrants {
            if let zone = Self.zone(around: MKMapPoint(hydrant), grid: grid) {
                curves.append(zone.curve)
                stretches[segments[zone.segment].id, default: []].append(zone.range)
            }
        }
        self.init(curves: curves, stretches: stretches)
    }

    /// The hydrant's 30 feet of the nearest curb, if one is close enough.
    private static func zone(around p: MKMapPoint, grid: EdgeGrid)
        -> (segment: Int, range: ClosedRange<Double>, curve: [CLLocationCoordinate2D])? {
        let perMeter = MKMapPointsPerMeterAtLatitude(p.coordinate.latitude)
        // The nearest edge of any block's curve.
        var best: (distance: Double, segment: Int, edge: Int)?
        for e in grid.edges(near: p) {
            let pts = grid.points[Int(e.segment)]
            let d = distance(p, pts[Int(e.edge)], pts[Int(e.edge) + 1]).distance
            if d < best?.distance ?? .infinity { best = (d, Int(e.segment), Int(e.edge)) }
        }
        guard let best, best.distance <= maxOffsetMeters * perMeter else { return nil }

        // How far along the curve the hydrant stands; past an end of the block
        // it still keeps the curb within reach of it clear.
        let pts = grid.points[best.segment]
        var cumulative = [0.0]
        for (a, b) in zip(pts, pts.dropFirst()) { cumulative.append(cumulative.last! + a.distance(to: b)) }
        let total = cumulative.last!
        var (_, t) = distance(p, pts[best.edge], pts[best.edge + 1])
        if best.edge > 0 { t = max(t, 0) }
        if best.edge < pts.count - 2 { t = min(t, 1) }
        let edgeLength = cumulative[best.edge + 1] - cumulative[best.edge]
        let along = cumulative[best.edge] + t * edgeLength
        // In meters from here on, like `cumulative`.
        let lower = max(0, along - reachMeters), upper = min(total, along + reachMeters)
        // Less than a meter left on this block: nothing worth drawing.
        guard upper - lower >= 1 else { return nil }

        func point(at s: Double) -> MKMapPoint {
            var i = 1
            while i < cumulative.count - 1 && cumulative[i] < s { i += 1 }
            let span = cumulative[i] - cumulative[i - 1]
            let f = span > 0 ? (s - cumulative[i - 1]) / span : 0
            return MKMapPoint(x: pts[i - 1].x + (pts[i].x - pts[i - 1].x) * f,
                              y: pts[i - 1].y + (pts[i].y - pts[i - 1].y) * f)
        }
        var piece = [point(at: lower)]
        for i in 1..<(pts.count - 1) where cumulative[i] > lower && cumulative[i] < upper {
            piece.append(pts[i])
        }
        piece.append(point(at: upper))
        return (best.segment, lower...upper, piece.map(\.coordinate))
    }

    /// Distance from `p` to the edge from `a` to `b`, and where along the line
    /// through them it falls (0 at `a`, 1 at `b`, beyond them outside).
    private static func distance(_ p: MKMapPoint, _ a: MKMapPoint,
                                 _ b: MKMapPoint) -> (distance: Double, t: Double) {
        let dx = b.x - a.x, dy = b.y - a.y
        let length2 = dx * dx + dy * dy
        let t = length2 > 0 ? ((p.x - a.x) * dx + (p.y - a.y) * dy) / length2 : 0
        let c = min(max(t, 0), 1)
        return (hypot(p.x - (a.x + c * dx), p.y - (a.y + c * dy)), t)
    }

    /// Every edge of every block's curve, in a fine grid, each under every cell
    /// within `maxOffsetMeters` of it: one cell holds every edge a hydrant
    /// there could be on.
    private struct EdgeGrid {
        struct Edge { let segment: Int32; let edge: Int32 }
        let points: [[MKMapPoint]]
        private var cells: [Int64: [Edge]] = [:]
        private static let cellSize = 512.0   // map points, ≈ 58 m in NYC

        init(_ segments: [ParkingSegment]) {
            points = segments.map { $0.curve.map(MKMapPoint.init) }
            for (s, pts) in points.enumerated() where pts.count >= 2 {
                let pad = HydrantZones.maxOffsetMeters * MKMapPointsPerMeterAtLatitude(pts[0].coordinate.latitude)
                for e in 0..<(pts.count - 1) {
                    let a = pts[e], b = pts[e + 1]
                    for x in Self.cell(min(a.x, b.x) - pad)...Self.cell(max(a.x, b.x) + pad) {
                        for y in Self.cell(min(a.y, b.y) - pad)...Self.cell(max(a.y, b.y) + pad) {
                            cells[Self.key(x, y), default: []].append(Edge(segment: Int32(s), edge: Int32(e)))
                        }
                    }
                }
            }
        }

        func edges(near p: MKMapPoint) -> [Edge] { cells[Self.key(Self.cell(p.x), Self.cell(p.y))] ?? [] }

        private static func cell(_ v: Double) -> Int { Int((v / cellSize).rounded(.down)) }
        private static func key(_ x: Int, _ y: Int) -> Int64 { Int64(x) << 32 | Int64(UInt32(bitPattern: Int32(y))) }
    }
}
