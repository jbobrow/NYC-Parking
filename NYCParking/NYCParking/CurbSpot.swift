import MapKit
import SwiftUI

/// A block's curb line, measured in meters from its start (`fromStreet`).
struct CurbLine {
    private let points: [MKMapPoint]
    /// Meters from the start to each point.
    private let cumulative: [Double]
    let length: Double

    init(_ curve: [CLLocationCoordinate2D]) {
        points = curve.map(MKMapPoint.init)
        var run = [0.0]
        for (a, b) in zip(points, points.dropFirst()) { run.append(run.last! + a.distance(to: b)) }
        cumulative = run
        length = run.last!
    }

    /// The point of the curb nearest to `coordinate`: how far along it is,
    /// and how far away, both in meters.
    func nearest(to coordinate: CLLocationCoordinate2D) -> (along: Double, distance: Double) {
        let p = MKMapPoint(coordinate)
        guard let first = points.first else { return (0, .infinity) }
        var best = (along: 0.0, distance: first.distance(to: p))
        for i in points.indices.dropLast() {
            let a = points[i], b = points[i + 1]
            let dx = b.x - a.x, dy = b.y - a.y
            let length2 = dx * dx + dy * dy
            guard length2 > 0 else { continue }
            let t = min(max(((p.x - a.x) * dx + (p.y - a.y) * dy) / length2, 0), 1)
            let d = MKMapPoint(x: a.x + t * dx, y: a.y + t * dy).distance(to: p)
            if d < best.distance { best = (cumulative[i] + t * (cumulative[i + 1] - cumulative[i]), d) }
        }
        return best
    }

    /// The point `along` meters from the start, kept within the curb.
    func coordinate(at along: Double) -> CLLocationCoordinate2D {
        guard points.count >= 2 else { return points.first?.coordinate ?? CLLocationCoordinate2D() }
        let s = min(max(along, 0), length)
        var i = 1
        while i < points.count - 1 && cumulative[i] < s { i += 1 }
        let span = cumulative[i] - cumulative[i - 1]
        let t = span > 0 ? (s - cumulative[i - 1]) / span : 0
        let a = points[i - 1], b = points[i]
        return MKMapPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t).coordinate
    }
}

/// A rule on one stretch of a curb: a hydrant's 15 feet either side, or a
/// posted rule its signs put on part of the block (a school's no standing, a
/// bus stop, a corner).
struct CurbStretchRule: Hashable {
    enum Source: Hashable {
        case hydrant
        case posted(CurbRestriction)
    }

    let source: Source
    /// Meters along the curb from its start.
    let range: ClosedRange<Double>

    /// When a car here has to move. A hydrant's curb is no standing anytime.
    var windows: [CurbWindow] {
        switch source {
        case .hydrant:
            return [CurbWindow(kind: .noStanding, window: DayWindow(dayMask: DayWindow.everyDay, start: 0, end: 24 * 60))]
        case .posted(let rule):
            return rule.curbWindows
        }
    }

    var title: String {
        switch source {
        case .hydrant:          return "Fire hydrant"
        case .posted(let rule): return rule.title
        }
    }

    /// Without the "anytime", which `whenText` says.
    var shortTitle: String {
        title.hasSuffix(" anytime") ? String(title.dropLast(8)) : title
    }

    var icon: Image {
        guard case .posted(let rule) = source else { return Image("hydrant") }
        if rule.schoolDays { return Image(systemName: "graduationcap.fill") }
        switch rule.kind {
        case .loading: return Image(systemName: "box.truck.fill")
        case .limit:   return Image(systemName: "clock.fill")
        default:       return Image(systemName: "exclamationmark.octagon.fill")
        }
    }

    /// "No standing within 15 feet", "School days 7 AM–4 PM"; nil when the
    /// title says it all.
    var hoursText: String? {
        switch source {
        case .hydrant:          return "No standing within 15 feet"
        case .posted(let rule): return rule.hoursText
        }
    }

    /// What it means at `cal`'s moment: "until 4 PM", "from tomorrow 7 AM",
    /// "anytime".
    func whenText(in cal: CountdownCalendar) -> String {
        if case .posted(let rule) = source, rule.kind == .limit { return rule.hoursText ?? "" }
        guard let next = countdown(in: cal) else { return "not this week" }
        return next.whenText
    }

    func countdown(in cal: CountdownCalendar) -> MoveCountdown? { MoveCountdown.next(for: windows, in: cal) }
}

extension MoveCountdown {
    /// "until 4 PM", "anytime", "from 7 AM", "from tomorrow 7 AM", "from Wed 7 AM".
    var whenText: String {
        if isUnderway {
            return endMinutes.map { "until \(ParkingTime.format(minutes: $0 % (24 * 60)))" } ?? "anytime"
        }
        let time = ParkingTime.format(minutes: startMinutes)
        switch days {
        case 0:  return "from \(time)"
        case 1:  return "from tomorrow \(time)"
        default: return "from \(weekday.short.capitalized) \(time)"
        }
    }
}

/// One car's length of curb, and the rules there: the whole block's, and
/// those on just this stretch of it.
struct CurbSpot {
    struct Nearby: Hashable {
        let rule: CurbStretchRule
        /// Meters from the car to where it starts: positive toward the end of
        /// the curb (`toStreet`), negative toward its start.
        let gap: Double
    }

    let segment: ParkingSegment
    /// Meters along the curb from its start.
    let along: Double
    let length: Double
    let coordinate: CLLocationCoordinate2D
    /// Rules on the stretch the car stands on.
    let here: [CurbStretchRule]
    /// Rules that start just past the car, closest first: a location fix can
    /// be this far off, so they're worth a look at the signs.
    let nearby: [Nearby]
    /// Hydrants have loaded, so their absence means something.
    let knowsHydrants: Bool

    static let carHalfLength = 2.5
    /// About 40 feet.
    static let nearbyMeters = 12.0
    /// How far from a curb a location can be and still mean that curb: across
    /// a typical street, with some GPS error.
    static let maxDistance = 25.0
    static let maxAccuracy = 40.0

    init(segment: ParkingSegment, along: Double, hydrants: HydrantZones?) {
        let line = CurbLine(segment.curve)
        self.segment = segment
        self.length = line.length
        self.along = min(max(along, 0), line.length)
        coordinate = line.coordinate(at: along)
        knowsHydrants = hydrants != nil

        var here: [CurbStretchRule] = [], nearby: [Nearby] = []
        for rule in segment.stretchRules(length: line.length, hydrants: hydrants) {
            let gap = Self.gap(from: self.along, to: rule.range)
            if gap == 0 {
                here.append(rule)
            } else if abs(gap) <= Self.nearbyMeters {
                nearby.append(Nearby(rule: rule, gap: gap))
            }
        }
        self.here = here
        // One line for each rule, however many stretches it has: the closest.
        var seen = Set(here.map(\.source))
        self.nearby = nearby.sorted { abs($0.gap) < abs($1.gap) }.filter { seen.insert($0.rule.source).inserted }
    }

    /// The spot on `segment`'s curb beside `coordinate`, if it's close enough
    /// to mean that curb.
    init?(segment: ParkingSegment, near coordinate: CLLocationCoordinate2D, hydrants: HydrantZones?) {
        let nearest = CurbLine(segment.curve).nearest(to: coordinate)
        guard nearest.distance <= Self.maxDistance else { return nil }
        self.init(segment: segment, along: nearest.along, hydrants: hydrants)
    }

    /// Meters from a car at `along` to `range`: 0 when they overlap, negative
    /// when it's back toward the curb's start.
    static func gap(from along: Double, to range: ClosedRange<Double>) -> Double {
        if range.lowerBound > along + carHalfLength { return range.lowerBound - along - carHalfLength }
        if range.upperBound < along - carHalfLength { return range.upperBound - along + carHalfLength }
        return 0
    }

    /// Meters from the block's midpoint, as `ParkedCarRecord` keeps it.
    var offsetMeters: Double { along - length / 2 }

    /// Every time a car right here has to move or pay.
    var moveWindows: [CurbWindow] { segment.moveWindows + here.flatMap(\.windows) }

    /// "20 ft away, toward Myrtle Avenue"
    func whereText(_ nearby: Nearby) -> String {
        let toward = (nearby.gap > 0 ? segment.toStreet : segment.fromStreet).localizedCapitalized
        return "About \(Self.feet(abs(nearby.gap))) ft away" + (toward.isEmpty ? "" : ", toward \(toward)")
    }

    /// Meters in feet, to the nearest 10: no location is better than that.
    static func feet(_ meters: Double) -> Int { max(10, Int((meters * 3.28084 / 10).rounded()) * 10) }

    /// The curbs of the block nearest `coordinate`, and which of them the car
    /// is likely at: the clearly closer one, or else the one on the right of
    /// the way it was heading. Location alone can't always tell the sides of
    /// a street apart, so the other is there to switch to.
    static func sides(near coordinate: CLLocationCoordinate2D, drivenBlock: DriveMatch?, index: SegmentIndex,
                      hydrants: HydrantZones?) -> (spots: [CurbSpot], likely: Int)? {
        let box = 0.0005   // ≈ 50 m
        let close = index.segments(minLat: coordinate.latitude - box, maxLat: coordinate.latitude + box,
                                   minLon: coordinate.longitude - box, maxLon: coordinate.longitude + box)
            .map { (segment: $0, distance: CurbLine($0.curve).nearest(to: coordinate).distance) }
            .filter { $0.distance <= maxDistance }
            .sorted { $0.distance < $1.distance }
        guard let nearest = close.first else { return nil }
        // By a corner the cross street can be as close as the one driven.
        let driven = drivenBlock.flatMap { block in close.first { $0.segment.id.dropLast() == block.blockID } }
        let blockID = String((driven ?? nearest).segment.id.dropLast())
        let sides = close.filter { $0.segment.id.dropLast() == blockID }
        var likely = 0
        if sides.count > 1, sides[1].distance - sides[0].distance < 4,
           let right = sides.firstIndex(where: { $0.segment.id == drivenBlock?.right?.id }) {
            likely = right
        }
        let spots = sides.compactMap { CurbSpot(segment: $0.segment, near: coordinate, hydrants: hydrants) }
        return spots.count == sides.count ? (spots, likely) : nil
    }
}

extension ParkingSegment {
    /// Everything known to apply to only a stretch of this curb, and where.
    func stretchRules(length: Double, hydrants: HydrantZones?) -> [CurbStretchRule] {
        let posted = restrictions.filter { $0.partOfBlock && $0.kind != .notice }.flatMap { rule in
            rule.stretches.map {
                CurbStretchRule(source: .posted(rule), range: $0.lowerBound * length...$0.upperBound * length)
            }
        }
        return (hydrants?.stretches[id] ?? []).map { CurbStretchRule(source: .hydrant, range: $0) } + posted
    }

    /// "East side"
    var sideText: String {
        ["N": "North side", "S": "South side", "E": "East side", "W": "West side"][side.uppercased()]
            ?? (side.isEmpty ? "" : "\(side) side")
    }
}

/// A rule on the curb right beside the car as it creeps along looking for a
/// spot, or coming up.
struct CurbBeside: Equatable {
    let rule: CurbStretchRule
    /// Nil when it's right here.
    let feetAhead: Int?

    /// About 100 feet.
    private static let aheadMeters = 30.0

    /// - Parameter forward: driving the way the curb line runs.
    static func find(on segment: ParkingSegment, at coordinate: CLLocationCoordinate2D, forward: Bool,
                     hydrants: HydrantZones?, calendar: CountdownCalendar) -> CurbBeside? {
        let line = CurbLine(segment.curve)
        let along = line.nearest(to: coordinate).along
        let rules = segment.stretchRules(length: line.length, hydrants: hydrants)
            .map { (rule: $0, ahead: CurbSpot.gap(from: along, to: $0.range) * (forward ? 1 : -1)) }
        // Several here: the one in effect, then the soonest, then the strictest.
        let order = { (r: CurbStretchRule) -> (Int, Int, Int) in
            guard let c = r.countdown(in: calendar) else { return (2, 0, 0) }
            return (c.isUnderway ? 0 : 1, c.isUnderway ? 0 : c.days * 24 * 60 + c.startMinutes, -c.kind.strictness)
        }
        if let here = rules.filter({ $0.ahead == 0 }).min(by: { order($0.rule) < order($1.rule) }) {
            return CurbBeside(rule: here.rule, feetAhead: nil)
        }
        return rules.filter { $0.ahead > 0 && $0.ahead <= aheadMeters }.min { $0.ahead < $1.ahead }
            .map { CurbBeside(rule: $0.rule, feetAhead: CurbSpot.feet($0.ahead)) }
    }
}
