import SwiftUI
import MapKit
import QuartzCore
import CoreMotion

// MARK: - Street matching

/// The block you're driving along and the parking rules on each side of you.
struct DriveMatch: Equatable {
    let blockID: String
    let street: String
    /// Cross streets in your direction of travel.
    let fromStreet: String
    let toStreet: String
    let left: ParkingSegment?
    let right: ParkingSegment?
    /// The block past the next intersection, shown as you approach it.
    let isUpcoming: Bool
    /// Going slowly enough to be looking for a spot: the rule on the curb
    /// right beside you, or coming up, on each side.
    var besideLeft: CurbBeside? = nil
    var besideRight: CurbBeside? = nil
}

/// Works out which block you're driving along and which of its block faces are
/// on your left and right.
///
/// Block faces come in pairs that share a centerline block: ids "<block>L" and
/// "<block>R", both stored running in the centerline's direction, with L on its
/// left. Driving with the centerline, L is on your left; driving against it, the
/// sides swap.
@MainActor
final class DriveMatcher {
    private struct Hit {
        let blockID: String
        let distance: Double
        /// Centerline direction at your position, degrees clockwise from north.
        let tangent: Double
        /// Meters from the centerline start, and the block's length.
        let along: Double
        let length: Double
    }

    private static let maxDistance = 32.0      // curb offset on a wide avenue plus GPS error
    private static let maxAngle = 35.0         // how far off the street's direction you can be heading
    private static let keepMargin = 8.0        // hysteresis: a new block must be clearly closer
    private static let previewDistance = 35.0  // start previewing the next block this far out

    private var current: (hit: Hit, forward: Bool)?

    /// The street's direction of travel at your position, for steadying the camera.
    var streetBearing: Double? {
        current.map { $0.forward ? $0.hit.tangent : normalize($0.hit.tangent + 180) }
    }

    func reset() { current = nil }

    /// - Parameters:
    ///   - course: direction of travel, or nil when stopped (keeps the current block).
    ///   - isSlow: looking for a spot, so stay on the block beside you to its end.
    func match(position: CLLocationCoordinate2D, course: Double?, speed: Double, isSlow: Bool,
               index: SegmentIndex) -> DriveMatch? {
        let hits = candidates(near: position, course: course, index: index)
        let kept = current.flatMap { cur in hits.first { $0.blockID == cur.hit.blockID } }

        if let course {
            if let best = hits.first {
                let pick = (kept.map { $0.distance <= best.distance + Self.keepMargin } ?? false) ? kept! : best
                current = (pick, cos((course - pick.tangent) * .pi / 180) > 0)
            } else {
                current = nil
            }
        } else if let kept, let cur = current {
            current = (kept, cur.forward)   // stopped: stay on the block, keep the direction
        } else if current != nil, kept == nil {
            current = nil
        }

        guard let (hit, forward) = current else { return nil }

        // Approaching the end of the block: preview the next one.
        let remaining = forward ? hit.length - hit.along : hit.along
        if let course, speed > 2, !isSlow, remaining < Self.previewDistance {
            let travel = forward ? hit.tangent : normalize(hit.tangent + 180)
            let ahead = offset(position, meters: remaining + 20, bearing: travel)
            if let next = candidates(near: ahead, course: travel, index: index)
                .first(where: { $0.blockID != hit.blockID }) {
                let nextForward = cos((course - next.tangent) * .pi / 180) > 0
                return makeMatch(next, forward: nextForward, upcoming: true, index: index)
            }
        }
        return makeMatch(hit, forward: forward, upcoming: false, index: index)
    }

    /// The match with what's right beside the car on each side.
    func addingBeside(to match: DriveMatch, position: CLLocationCoordinate2D, hydrants: HydrantZones?,
                      calendar: CountdownCalendar) -> DriveMatch {
        guard !match.isUpcoming, let current else { return match }
        let beside = { (segment: ParkingSegment?) in
            segment.flatMap { CurbBeside.find(on: $0, at: position, forward: current.forward,
                                              hydrants: hydrants, calendar: calendar) }
        }
        var match = match
        match.besideLeft = beside(match.left)
        match.besideRight = beside(match.right)
        return match
    }

    private func makeMatch(_ hit: Hit, forward: Bool, upcoming: Bool, index: SegmentIndex) -> DriveMatch {
        let l = index.segment(id: hit.blockID + "L"), r = index.segment(id: hit.blockID + "R")
        let ref = l ?? r
        return DriveMatch(blockID: hit.blockID,
                          street: ref?.street ?? "",
                          fromStreet: (forward ? ref?.fromStreet : ref?.toStreet) ?? "",
                          toStreet: (forward ? ref?.toStreet : ref?.fromStreet) ?? "",
                          left: forward ? l : r,
                          right: forward ? r : l,
                          isUpcoming: upcoming)
    }

    /// Nearby blocks running roughly along `course`, closest first.
    private func candidates(near p: CLLocationCoordinate2D, course: Double?,
                            index: SegmentIndex) -> [Hit] {
        let box = 0.0005   // ≈ 55 m
        let point = MKMapPoint(p)
        let mppm = MKMetersPerMapPointAtLatitude(p.latitude)
        var best: [String: Hit] = [:]
        for seg in index.segments(minLat: p.latitude - box, maxLat: p.latitude + box,
                                  minLon: p.longitude - box, maxLon: p.longitude + box) {
            guard let proj = project(point, onto: seg.curve, metersPerMapPoint: mppm),
                  proj.distance <= Self.maxDistance else { continue }
            if let course {
                var diff = abs(angleDelta(course, proj.tangent))
                if diff > 90 { diff = 180 - diff }   // either direction along the street
                guard diff <= Self.maxAngle else { continue }
            }
            let blockID = String(seg.id.dropLast())
            let hit = Hit(blockID: blockID, distance: proj.distance, tangent: proj.tangent,
                          along: proj.along, length: proj.length)
            if best[blockID].map({ hit.distance < $0.distance }) ?? true { best[blockID] = hit }
        }
        return best.values.sorted { $0.distance < $1.distance }
    }
}

/// Distance from a point to a polyline, where along it the nearest point is, and
/// the polyline's direction there. Works in local meters.
private func project(_ p: MKMapPoint, onto curve: [CLLocationCoordinate2D], metersPerMapPoint mppm: Double)
    -> (distance: Double, along: Double, length: Double, tangent: Double)? {
    guard curve.count >= 2 else { return nil }
    let pts = curve.map { MKMapPoint($0) }
    var best: (distance: Double, along: Double, tangent: Double)?
    var run = 0.0
    for (a, b) in zip(pts, pts.dropFirst()) {
        let dx = b.x - a.x, dy = b.y - a.y
        let len2 = dx * dx + dy * dy
        guard len2 > 0 else { continue }
        let len = len2.squareRoot()
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
        let d = hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy)) * mppm
        if best == nil || d < best!.distance {
            // Map points grow east (x) and south (y).
            let tangent = normalize(atan2(dx, -dy) * 180 / .pi)
            best = (d, (run + t * len) * mppm, tangent)
        }
        run += len
    }
    guard let best else { return nil }
    return (best.distance, best.along, run * mppm, best.tangent)
}

// MARK: - Camera and puck

/// Drives the 3D camera in drive mode. Moves every screen frame rather than every
/// GPS fix: between fixes it predicts where the car is from its speed and course,
/// and it smooths position, heading and zoom so the map glides instead of
/// jumping once a second. When you're on a known street, the camera's heading
/// locks to the street's direction, which removes GPS heading wobble.
@MainActor
final class DriveController {
    weak var mapView: MKMapView?
    var index: () -> SegmentIndex? = { nil }
    var hydrants: () -> HydrantZones? = { nil }
    var calendar: () -> CountdownCalendar = { CountdownCalendar(holidays: []) }
    var onMatch: (DriveMatch?) -> Void = { _ in }
    var onFollowChange: (Bool) -> Void = { _ in }
    var onSlowChange: () -> Void = { }

    /// Slow enough to be looking for a spot: the camera comes in closer, the
    /// anytime zones show, and the cards say what's right beside you.
    private(set) var isSlow = true
    private(set) var isActive = false
    private(set) var isFollowing = true

    private static let pitch = 60.0
    private static let positionTau = 0.35     // seconds; position smoothing
    private static let courseTau = 0.35
    private static let headingTau = 0.6
    private static let zoomTau = 1.5
    private static let blendDuration = 0.9
    private static let movingSpeed = 1.5      // m/s; below this, hold heading
    private static let staleFixAge = 3.0      // seconds
    /// Cruising for a spot, about 10 mph; not again until past 15, so it
    /// doesn't flicker at one speed.
    private static let slowBelow = 4.5, slowUntil = 6.7   // m/s
    /// Fixes worse than this can't say what's beside the car.
    private static let besideAccuracy = 20.0   // meters
    /// How far ahead of the car to aim the camera (as a fraction of camera
    /// distance), so the car sits in the lower third with the road ahead in view.
    private static let aheadFactor = 0.15

    private var link: CADisplayLink?
    private let puck = DrivePuckView()
    private let matcher = DriveMatcher()

    private struct Fix {
        let coordinate: CLLocationCoordinate2D
        let time: CFTimeInterval
        let speed: Double
        let course: Double?
        let accuracy: Double
    }
    private var fix: Fix?
    private var previousLocation: CLLocation?

    private var shown: MKMapPoint?
    private var heading = 0.0
    private var travelCourse: Double?
    private var distance = 420.0
    private var lastTick: CFTimeInterval = 0
    private var lastMatchTime: CFTimeInterval = 0
    private var lastMatch: DriveMatch?
    private var blend: (from: MKMapCamera, start: CFTimeInterval)?

    func start() {
        guard !isActive, let mapView else { return }
        isActive = true
        isFollowing = true
        isSlow = true
        heading = mapView.camera.heading
        mapView.addSubview(puck)
        puck.isHidden = true
        blend = (mapView.camera.copy() as! MKMapCamera, CACurrentMediaTime())
        let link = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        self.link = link
        lastTick = CACurrentMediaTime()
        onFollowChange(true)
    }

    func stop() {
        guard isActive else { return }
        isActive = false
        link?.invalidate()
        link = nil
        puck.removeFromSuperview()
        fix = nil
        previousLocation = nil
        shown = nil
        travelCourse = nil
        blend = nil
        matcher.reset()
        lastMatch = nil
        onMatch(nil)
    }

    /// The user moved the map: stop following until they re-center.
    func pause() {
        guard isActive, isFollowing else { return }
        isFollowing = false
        blend = nil
        onFollowChange(false)
    }

    func resume() {
        guard isActive, let mapView else { return }
        if !isFollowing {
            isFollowing = true
            blend = (mapView.camera.copy() as! MKMapCamera, CACurrentMediaTime())
            onFollowChange(true)
        }
    }

    func ingest(_ location: CLLocation) {
        guard isActive, location.horizontalAccuracy >= 0, location.horizontalAccuracy < 100 else { return }
        var speed = location.speed
        var course: Double? = location.course >= 0 ? location.course : nil
        // Some fixes (and simulated routes) lack speed or course: derive them.
        if speed < 0 || course == nil, let prev = previousLocation {
            let dt = location.timestamp.timeIntervalSince(prev.timestamp)
            let d = location.distance(from: prev)
            if dt > 0.2, d > 1 {
                if speed < 0 { speed = d / dt }
                if course == nil { course = bearing(from: prev.coordinate, to: location.coordinate) }
            }
        }
        previousLocation = location
        speed = max(speed, 0)

        // Timestamp the fix by when it was measured, not when it arrived.
        let age = min(max(Date().timeIntervalSince(location.timestamp), 0), 1)
        let newFix = Fix(coordinate: location.coordinate, time: CACurrentMediaTime() - age,
                         speed: speed, course: speed >= Self.movingSpeed ? course : nil,
                         accuracy: location.horizontalAccuracy)
        fix = newFix
        let slow = speed < (isSlow ? Self.slowUntil : Self.slowBelow)
        if slow != isSlow {
            isSlow = slow
            onSlowChange()
        }

        // First fix, or a jump no smoothing should hide: snap.
        let point = MKMapPoint(location.coordinate)
        if shown == nil || shown!.distance(to: point) > 150 {
            shown = point
            if let c = newFix.course { heading = c; travelCourse = c }
        }
    }

    fileprivate func tick() {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastTick, 1.0 / 240), 0.1)
        lastTick = now
        guard let mapView, var fix, var shown else { return }
        // No fix for a while (lost signal, or a replayed route ended): treat the
        // car as stopped rather than carrying the last speed forward.
        if now - fix.time > Self.staleFixAge {
            fix = Fix(coordinate: fix.coordinate, time: fix.time, speed: 0, course: nil, accuracy: fix.accuracy)
        }
        let mppm = MKMetersPerMapPointAtLatitude(fix.coordinate.latitude)

        // Where the car should be now: the last fix, carried forward along its
        // course. Leading by the smoothing time constant cancels the lag the
        // smoothing below would otherwise add.
        var target = MKMapPoint(fix.coordinate)
        if let course = fix.course {
            let t = min(now - fix.time, 1.5) + Self.positionTau
            target = offset(target, meters: fix.speed * t, bearing: course, metersPerMapPoint: mppm)
        }
        let a = 1 - exp(-dt / Self.positionTau)
        shown = MKMapPoint(x: shown.x + (target.x - shown.x) * a, y: shown.y + (target.y - shown.y) * a)
        self.shown = shown

        if let course = fix.course {
            travelCourse = travelCourse.map { smoothAngle($0, course, 1 - exp(-dt / Self.courseTau)) } ?? course
        } else if fix.speed < Self.movingSpeed {
            travelCourse = nil
        }

        if now - lastMatchTime > 0.2, let index = index() {
            lastMatchTime = now
            var match = matcher.match(position: shown.coordinate, course: travelCourse,
                                      speed: fix.speed, isSlow: isSlow, index: index)
            if isSlow, fix.accuracy <= Self.besideAccuracy, let block = match {
                match = matcher.addingBeside(to: block, position: shown.coordinate, hydrants: hydrants(),
                                             calendar: calendar())
            }
            if match != lastMatch {
                lastMatch = match
                onMatch(match)
            }
        }

        // Heading: lock to the street when we're clearly driving along it.
        var targetHeading = travelCourse ?? heading
        if let street = matcher.streetBearing, let course = travelCourse,
           abs(angleDelta(street, course)) < 20 {
            targetHeading = street
        }
        heading = smoothAngle(heading, targetHeading, 1 - exp(-dt / Self.headingTau))

        // Zoom out with speed so there's more road ahead at higher speeds.
        // Down at the speed of looking for a spot, come in to where the curb's
        // hydrants and short zones can be made out.
        let speedFactor = min(max((fix.speed - 3) / 12, 0), 1)
        let cruiseFactor = min(max((fix.speed - 2) / 4, 0), 1)
        let targetDistance = 230 + 150 * cruiseFactor + 320 * speedFactor
        distance += (targetDistance - distance) * (1 - exp(-dt / Self.zoomTau))

        if isFollowing {
            let center = offset(shown, meters: distance * Self.aheadFactor, bearing: heading,
                                metersPerMapPoint: mppm).coordinate
            var camera = MKMapCamera(lookingAtCenter: center, fromDistance: distance,
                                     pitch: Self.pitch, heading: heading)
            if let blend {
                let t = (now - blend.start) / Self.blendDuration
                if t >= 1 {
                    self.blend = nil
                } else {
                    camera = interpolate(blend.from, camera, easeInOut(t))
                }
            }
            mapView.camera = camera
        }

        let screen = mapView.convert(shown.coordinate, toPointTo: mapView)
        puck.isHidden = false
        puck.update(center: screen, rotation: heading - mapView.camera.heading,
                    tilt: mapView.camera.pitch)
    }
}

/// Breaks the retain cycle between CADisplayLink and its target.
private final class DisplayLinkProxy {
    weak var controller: DriveController?
    init(_ controller: DriveController) { self.controller = controller }
    @MainActor @objc func tick() { controller?.tick() }
}

/// The car marker in drive mode: a navigation arrow lying flat on the road,
/// tilted with the camera so it reads as part of the 3D scene.
final class DrivePuckView: UIView {
    private let disc = CALayer()

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        isUserInteractionEnabled = false

        disc.frame = bounds
        disc.shadowColor = UIColor.black.cgColor
        disc.shadowOpacity = 0.35
        disc.shadowRadius = 5
        disc.shadowOffset = CGSize(width: 0, height: 2)
        layer.addSublayer(disc)

        let circle = CAShapeLayer()
        circle.path = UIBezierPath(ovalIn: bounds.insetBy(dx: 5, dy: 5)).cgPath
        circle.fillColor = UIColor.systemBlue.cgColor
        circle.strokeColor = UIColor.white.cgColor
        circle.lineWidth = 3
        disc.addSublayer(circle)

        let arrow = CAShapeLayer()
        let path = UIBezierPath()
        let c = CGPoint(x: bounds.midX, y: bounds.midY)
        path.move(to: CGPoint(x: c.x, y: c.y - 10))
        path.addLine(to: CGPoint(x: c.x + 8, y: c.y + 9))
        path.addLine(to: CGPoint(x: c.x, y: c.y + 5))
        path.addLine(to: CGPoint(x: c.x - 8, y: c.y + 9))
        path.close()
        arrow.path = path.cgPath
        arrow.fillColor = UIColor.white.cgColor
        disc.addSublayer(arrow)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// - Parameters:
    ///   - rotation: heading relative to the map's heading, in degrees.
    ///   - tilt: camera pitch, in degrees.
    func update(center: CGPoint, rotation: Double, tilt: Double) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.center = center
        var t = CATransform3DIdentity
        t.m34 = -1 / 300
        t = CATransform3DRotate(t, CGFloat(tilt * 0.85 * .pi / 180), 1, 0, 0)
        t = CATransform3DRotate(t, CGFloat(rotation * .pi / 180), 0, 0, 1)
        disc.transform = t
        CATransaction.commit()
    }
}

// MARK: - Heads-up display

/// Drive mode's on-screen guidance: the street you're on, and a large card for
/// the parking rules on each side of you, led by what the map's view is
/// about. Built to be read at a glance.
struct DriveHUD: View {
    let match: DriveMatch?
    let holidays: [NamedHoliday]
    let mode: MapDisplayMode
    /// The stay day parking judges each side for.
    let trip: DayParkingTrip
    /// You're past where the data reaches: no rules isn't the same as free.
    var isOutsideCoverage = false

    var body: some View {
        TimelineView(.everyMinute) { _ in
            let calendar = CountdownCalendar(holidays: holidays)
            let tripCalendar = trip.calendar(holidays: holidays)
            VStack(spacing: 8) {
                header
                if match != nil || isOutsideCoverage {
                    HStack(alignment: .top, spacing: 8) {
                        SideCard(side: .left, segment: match?.left, mode: mode, calendar: calendar,
                                 trip: trip, tripCalendar: tripCalendar, isOutsideCoverage: isOutsideCoverage)
                        SideCard(side: .right, segment: match?.right, mode: mode, calendar: calendar,
                                 trip: trip, tripCalendar: tripCalendar, isOutsideCoverage: isOutsideCoverage)
                    }
                    .id(match?.blockID)
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    if match?.besideLeft != nil || match?.besideRight != nil {
                        HStack(alignment: .top, spacing: 8) {
                            BesideCard(beside: match?.besideLeft, isLeft: true, calendar: calendar)
                            BesideCard(beside: match?.besideRight, isLeft: false, calendar: calendar)
                        }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
            }
            .animation(.easeInOut(duration: 0.25), value: match?.blockID)
            .animation(.easeInOut(duration: 0.2), value: match?.besideLeft)
            .animation(.easeInOut(duration: 0.2), value: match?.besideRight)
        }
    }

    private var header: some View {
        VStack(spacing: 2) {
            if let match {
                if match.isUpcoming {
                    Text("NEXT BLOCK")
                        .font(.system(size: 11, weight: .heavy, design: .rounded))
                        .foregroundStyle(.secondary)
                }
                Text(StreetName.short(match.street))
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                let cross = [match.fromStreet, match.toStreet].filter { !$0.isEmpty }.map(StreetName.short)
                if !cross.isEmpty {
                    Text(cross.joined(separator: " → "))
                        .font(.system(size: 14, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                if mode == .dayParking {
                    Text(trip.start == nil ? "Parking \(trip.durationText) from now"
                                           : "Parking \(trip.durationText) from \(trip.startText)")
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                }
                if let holidayText {
                    // As the map's holiday banner has it.
                    Label {
                        Text(holidayText)
                    } icon: {
                        Image(systemName: "calendar.badge.checkmark")
                            .foregroundStyle(MoveUrgency(days: MoveUrgency.maxLevel).color)
                    }
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                }
            } else if isOutsideCoverage {
                Text("Parking rules cover the five boroughs")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            } else {
                Text("Finding your street…")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .padding(.horizontal, 16)
        .modifier(GlassRoundedBackground())
        .accessibilityElement(children: .combine)
    }
}

extension DriveHUD {
    /// Why the cards read as they do on a holiday: "New Year's Day · holiday
    /// rules today" on a major legal holiday, when meters and the signs that
    /// don't run all week are off; "Purim · no street cleaning today" on the
    /// others. For the day a planned stay starts, in the day parking view.
    fileprivate var holidayText: String? {
        let planned = mode == .dayParking ? trip.start : nil
        guard let holiday = holidays.holiday(on: planned ?? AppClock.now) else { return nil }
        let isToday = planned.map { Calendar.newYork.isDate($0, inSameDayAs: AppClock.now) } ?? true
        let what = holiday.metersSuspended ? "holiday rules" : "no street cleaning"
        return "\(holiday.name) · \(what)\(isToday ? " today" : "")"
    }
}

/// At the speed of looking for a spot: the hydrant or short zone right beside
/// you on one side ("HERE"), or how far ahead it is. The card above is about
/// the block; this is about the few feet of it you'd be parking on.
private struct BesideCard: View {
    let beside: CurbBeside?
    let isLeft: Bool
    let calendar: CountdownCalendar

    var body: some View {
        if let beside {
            let isHere = beside.feetAhead == nil
            let countdown = beside.rule.countdown(in: calendar)
            let color = countdown?.kind.isCommercialOnly == true ? MeterState.Kind.commercialOnly.color
                                                                 : MoveUrgency(days: countdown?.days).color
            let textColor = countdown?.kind.isCommercialOnly == true ? MeterState.Kind.commercialOnly.textColor
                                                                     : MoveUrgency(days: countdown?.days).textColor
            HStack(spacing: 8) {
                beside.rule.icon
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(isHere ? textColor : color)
                VStack(alignment: .leading, spacing: 1) {
                    Text(beside.feetAhead.map { "IN \($0) FT" } ?? "HERE")
                        .font(.system(size: 11, weight: .heavy, design: .rounded))
                        .opacity(0.75)
                    Text(beside.rule.shortTitle)
                        .font(.system(size: 16, weight: .heavy, design: .rounded))
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                    if let when {
                        Text(when)
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .opacity(0.85)
                    }
                }
                Spacer(minLength: 0)
            }
            .foregroundStyle(isHere ? textColor : .primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background {
                if isHere { RoundedRectangle(cornerRadius: 16, style: .continuous).fill(color) }
            }
            .modifier(GlassRoundedBackground(enabled: !isHere, cornerRadius: 16))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenText(beside))
        } else {
            Color.clear.frame(maxWidth: .infinity, maxHeight: 0)
        }
    }

    private func spokenText(_ beside: CurbBeside) -> String {
        let side = isLeft ? "Left" : "Right"
        let place = beside.feetAhead.map { "in \($0) feet" } ?? "right here"
        let detail = when.map { ", \($0)" } ?? ""
        return "\(side), \(place): \(beside.rule.shortTitle)\(detail)"
    }

    private var when: String? {
        guard let beside else { return nil }
        if case .hydrant = beside.rule.source { return "15 ft each side" }
        let text = beside.rule.whenText(in: calendar)
        return text.isEmpty ? nil : text.prefix(1).uppercased() + text.dropFirst()
    }
}

private struct SideCard: View {
    enum Side { case left, right }

    let side: Side
    let segment: ParkingSegment?
    let mode: MapDisplayMode
    let calendar: CountdownCalendar
    let trip: DayParkingTrip
    let tripCalendar: CountdownCalendar
    let isOutsideCoverage: Bool

    var body: some View {
        let c = content()

        VStack(alignment: side == .left ? .leading : .trailing, spacing: 2) {
            HStack(spacing: 4) {
                if side == .left { Image(systemName: "arrow.left") }
                Text(side == .left ? "LEFT" : "RIGHT")
                if side == .right { Image(systemName: "arrow.right") }
            }
            .font(.system(size: 11, weight: .heavy, design: .rounded))
            .opacity(0.75)

            if let days = c.days {
                DayPills(days: days)
            } else {
                Text(c.title)
                    .font(.system(size: 26, weight: .heavy, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            Text(c.detail)
                .font(.system(size: 15, weight: .semibold, design: .rounded))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let more = c.more {
                Text(more)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .opacity(0.85)
            }
        }
        .foregroundStyle(c.fill == nil ? .primary : c.textColor)
        .frame(maxWidth: .infinity, alignment: side == .left ? .leading : .trailing)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background {
            if let fill = c.fill {
                RoundedRectangle(cornerRadius: 18, style: .continuous).fill(fill)
            }
        }
        .modifier(GlassRoundedBackground(enabled: c.fill == nil))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(side == .left ? "Left" : "Right") side: \(c.title), \(c.detail)"
                            + (c.more.map { ", \($0)" } ?? ""))
    }

    private struct Content {
        let title: String
        let detail: String
        /// A second, smaller line: what comes after.
        var more: String? = nil
        let fill: Color?
        var textColor: Color = .white
        /// Cleaning days, drawn as day-colored pills in place of the title.
        var days: [ParkingDay]? = nil
    }

    private func content() -> Content {
        guard let segment else {
            // Outside NYC there's no data, which mustn't read as free to park.
            return isOutsideCoverage ? Content(title: "NO DATA", detail: "Outside NYC", fill: nil)
                                     : Content(title: "NO RULES", detail: "No posted rules", fill: nil)
        }
        switch mode {
        case .countdown:
            // A weekday sign that's off for the holiday: say so, or a card
            // reading free beside a No Parking sign looks like a mistake.
            var card = countdownContent(segment)
            if card.more == nil, let off = segment.moveWindows.suspendedByHoliday(in: calendar) {
                card.more = "Holiday · \(off.holidayOffText)"
            }
            return card
        case .dayParking: return dayParkingContent(segment)
        case .days:       return daysContent(segment)
        }
    }

    /// Free, paid, commercial or no parking for the planned stay, and why.
    private func dayParkingContent(_ segment: ParkingSegment) -> Content {
        guard let verdict = segment.dayParkingVerdict(minutes: trip.minutes, in: tripCalendar) else {
            return Content(title: "NO RULES", detail: "No posted rules", fill: nil)
        }
        let kind = verdict.kind
        let pill = DayParkingPill(meter: segment.meter, verdict: verdict)
        // The sign that's off for the holiday, ahead of what comes after.
        let holiday = segment.suspendedByHoliday(minutes: trip.minutes, in: tripCalendar)
            .map { "Holiday · \($0.holidayOffText)" }
        switch verdict {
        case .free(let until):
            return Content(title: "FREE", detail: "For \(trip.durationText)",
                           more: holiday ?? until.map { "Until \($0.text)" },
                           fill: kind.color, textColor: kind.textColor)
        case .paid:
            return Content(title: "PAID", detail: pill.title == "PAID" ? "Pay the meter" : pill.title,
                           more: holiday ?? pill.detail.map(Self.capitalized),
                           fill: kind.color, textColor: kind.textColor)
        case .noParking:
            return Content(title: pill.title, detail: verdict.sentence, fill: kind.color, textColor: kind.textColor)
        }
    }

    /// The cleaning days in their colors, then the hours and when it's next.
    private func daysContent(_ segment: ParkingSegment) -> Content {
        let days = segment.allDays
        guard !days.isEmpty else {
            return Content(title: "NO CLEANING", detail: "No street cleaning", fill: nil)
        }
        let cleaning = segment.moveWindows.filter { $0.kind == .cleaning }
        var hours: [String] = []
        for w in cleaning {
            let range = ParkingTime.formatRange(w.window.start, w.window.end)
            if !hours.contains(range) { hours.append(range) }
        }
        let next = MoveCountdown.next(for: cleaning, in: calendar)
        // A cleaning day that's a holiday: today's is off.
        let offToday = calendar.days.first?.isHoliday == true
            && MoveCountdown.next(for: cleaning, in: calendar.ignoringHolidays)?.days == 0
        let more = offToday ? "Holiday · none today" : next.map { c in
            c.isUnderway ? "Cleaning now" + (c.endMinutes.map { " until \(ParkingTime.format(minutes: $0 % (24 * 60)))" } ?? "")
                         : "Next " + (c.days == 0 ? "today" : c.days == 1 ? "tomorrow" : c.weekday.short.capitalized)
        }
        return Content(title: days.map(\.short).joined(separator: " "), detail: hours.joined(separator: ", "),
                       more: more, fill: nil, days: days)
    }

    /// Long-term parking: days until the move, with meters and commercial
    /// hours in their own colors.
    private func countdownContent(_ segment: ParkingSegment) -> Content {
        let countdown = MoveCountdown.next(for: segment.moveWindows, in: calendar)
        let cantPark = countdown.map { $0.isUnderway && $0.kind != .meter } ?? false

        // Metered curbs say what you can do right now: pay (blue) or park free
        // (green), with the next cleaning or no-standing time after it. Red is
        // kept for when you can't park at all.
        if let meter = segment.meter, !cantPark {
            let state = meter.profile.state(in: calendar)
            let pill = MeterPill(meter: meter, state: state)
            let next = MoveCountdown.next(for: segment.moveWindows.filter { $0.kind != .meter && $0.kind != .commercial },
                                          in: calendar)
            switch state {
            case .paid:
                return Content(title: pill.title, detail: pill.detail.map(Self.capitalized) ?? "Pay the meter",
                               more: next.map { Self.capitalized(Self.eventText($0)) },
                               fill: MeterState.Kind.paid.color)
            case .free(let resumes):
                // Soonest first: "Clean Thu 8:30 AM", then "Pay Thu 9 AM".
                var parts: [(order: Int, text: String)] = []
                if let next { parts.append((next.days * 1440 + next.startMinutes, Self.eventText(next))) }
                if let resumes { parts.append((resumes.days * 1440 + resumes.minutes, "pay \(resumes.text)")) }
                let lines = parts.sorted { $0.order < $1.order }.map { Self.capitalized($0.text) }
                return Content(title: "FREE", detail: lines.first ?? "Meters off", more: lines.dropFirst().first,
                               fill: MeterState.Kind.free.color)
            case .commercialOnly, .noParking:
                break   // shown below
            }
        }

        // Commercial-only and truck loading hours: the commercial color, as in
        // the Day parking view.
        if let c = countdown, c.isUnderway, c.kind.isCommercialOnly {
            let kind = MeterState.Kind.commercialOnly
            let until = c.endMinutes.map { " until \(ParkingTime.format(minutes: $0 % (24 * 60)))" } ?? " anytime"
            return Content(title: c.kind == .loading ? "LOADING" : "COMMERCIAL",
                           detail: (c.kind == .loading ? "Truck loading" : "Trucks only") + until,
                           fill: kind.color, textColor: kind.textColor)
        }

        let urgency = MoveUrgency(days: countdown?.days)
        let (title, detail) = texts(countdown, segment: segment)
        return Content(title: title, detail: detail, fill: urgency.color, textColor: urgency.textColor)
    }

    private func texts(_ c: MoveCountdown?, segment: ParkingSegment) -> (String, String) {
        guard let c else { return ("7+ DAYS", segment.hasCleaning ? "No cleaning this week" : "Nothing this week") }
        if c.isUnderway {
            let end = c.endMinutes.map { ParkingTime.format(minutes: $0 % (24 * 60)) }
            let until = end.map { " until \($0)" } ?? " anytime"
            switch c.kind {
            case .cleaning:   return ("NOW", end.map { "Until \($0)" } ?? "Cleaning now")
            case .noStanding: return ("NOW", "No standing" + until)
            case .noParking:  return ("NOW", "No parking" + until)
            case .noStopping: return ("NOW", "No stopping" + until)
            case .commercial: return ("NOW", "Trucks only" + until)
            case .loading:    return ("NOW", "Truck loading" + until)
            case .authorized: return ("NOW", "Authorized only" + until)
            case .timeLimit:  return ("NOW", "Time limit is up")
            case .meter:      return ("PAY", "Paid" + until)
            }
        }
        if c.kind == .cleaning {
            let day = c.weekday.short.capitalized
            return (MoveCountdown.shortText(c), "\(day) \(ParkingTime.formatRange(c.startMinutes, c.endMinutes))")
        }
        return (MoveCountdown.shortText(c), Self.capitalized(Self.eventText(c)))
    }

    /// "clean Thu 8:30 AM", "no standing 4 PM", "pay 9 AM"
    private static func eventText(_ c: MoveCountdown) -> String {
        let what: String
        switch c.kind {
        case .cleaning:   what = "clean"
        case .noStanding: what = "no standing"
        case .noParking:  what = "no parking"
        case .noStopping: what = "no stopping"
        case .commercial: what = "trucks only"
        case .loading:    what = "truck loading"
        case .authorized: what = "authorized only"
        case .timeLimit:  what = "time limit up"
        case .meter:      what = "pay"
        }
        let time = ParkingTime.format(minutes: c.startMinutes)
        return "\(what) \(c.days == 0 ? time : "\(c.weekday.short.capitalized) \(time)")"
    }

    private static func capitalized(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }
}

/// Cleaning days in their colors, sized for drive mode.
private struct DayPills: View {
    let days: [ParkingDay]

    var body: some View {
        // Smaller as there are more, so a whole week fits a card.
        let size: CGFloat = days.count <= 2 ? 20 : days.count <= 4 ? 17 : 13
        HStack(spacing: 0) {
            ForEach(days) { day in
                Text(days.count > 3 ? day.letter : day.short)
                    .font(.system(size: size, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .padding(.horizontal, size * 0.4)
                    .padding(.vertical, 3)
                    .background(day.color)
            }
        }
        .clipShape(Capsule())
    }
}

struct GlassRoundedBackground: ViewModifier {
    var enabled = true
    var cornerRadius: CGFloat = 18

    func body(content: Content) -> some View {
        if !enabled {
            content
        } else if #available(iOS 26, *) {
            content.glassEffect(in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            content.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }
}

/// Short, glanceable street names: "EAST 19 STREET" → "E 19th St".
enum StreetName {
    private static let words = [
        "Street": "St", "Avenue": "Ave", "Place": "Pl", "Boulevard": "Blvd", "Road": "Rd",
        "Parkway": "Pkwy", "Drive": "Dr", "Lane": "Ln", "Court": "Ct", "Terrace": "Ter",
        "Square": "Sq", "Expressway": "Expy", "Highway": "Hwy",
    ]
    private static let directions = ["East": "E", "West": "W", "North": "N", "South": "S"]

    static func short(_ name: String) -> String {
        var tokens = name.split(separator: " ").map { String($0).localizedCapitalized }
        if tokens.count > 1, let d = directions[tokens[0]] { tokens[0] = d }
        for i in tokens.indices {
            if let w = words[tokens[i]] { tokens[i] = w }
        }
        // "19 St" → "19th St"
        for i in tokens.indices.dropLast() where Int(tokens[i]) != nil && words.values.contains(tokens[i + 1]) {
            tokens[i] += ordinalSuffix(Int(tokens[i])!)
        }
        return tokens.joined(separator: " ")
    }

    private static func ordinalSuffix(_ n: Int) -> String {
        if (11...13).contains(n % 100) { return "th" }
        switch n % 10 {
        case 1: return "st"
        case 2: return "nd"
        case 3: return "rd"
        default: return "th"
        }
    }
}

// MARK: - Driving detection

/// Notices when you're driving, so the app can offer drive mode.
///
/// Uses the motion coprocessor's activity classification (which recognizes being
/// in a vehicle from its motion, even in slow traffic), confirmed by GPS showing
/// you've actually been moving recently, so sitting in a parked car doesn't count.
/// Without motion access, falls back to sustained driving speed.
@MainActor
final class DriveDetector: ObservableObject {
    @Published private(set) var isLikelyDriving = false
    /// A drive came to its end: you're walking, or have been stopped longer
    /// than any light. Until you drive again.
    @Published private(set) var hasParked = false
    /// Where the car was last: kept as you walk away from it.
    private(set) var carLocation: CLLocation?
    /// The last time you were clearly driving.
    private(set) var lastMovingAt: Date?

    private let activity = CMMotionActivityManager()
    private var isRunning = false
    /// Whether motion updates are actually on. Core Motion calls, even
    /// `stopActivityUpdates()`, can show the permission prompt, so only make them
    /// once access is granted.
    private var receivingActivity = false
    private var inVehicle = false
    private var isWalking = false
    /// Where the car first stopped, after last moving faster than a walk.
    private var stoppedAt: CLLocation?
    private var fastSince: Date?

    private static let movingSpeed = 4.0          // m/s (≈ 9 mph): clearly not walking
    private static let recentWindow = 180.0       // seconds: a long light doesn't end a drive
    private static let fallbackSpeed = 8.0        // m/s (≈ 18 mph), sustained, without motion data
    private static let fallbackDuration = 20.0    // seconds
    private static let creepingSpeed = 2.5        // m/s: faster than a walk
    private static let stoppedSpeed = 0.7         // m/s
    private static let maneuverMeters = 15.0      // backing into a spot after first stopping
    private static let walkingDelay = 5.0         // seconds stopped, when you're walking
    private static let parkedDelay = 150.0        // seconds stopped: longer than a light

    /// Only once allowed (asked during onboarding), so detection never triggers
    /// a permission prompt of its own.
    private var motionUsable: Bool {
        CMMotionActivityManager.isActivityAvailable()
            && CMMotionActivityManager.authorizationStatus() == .authorized
    }

    /// Shows the Motion & Fitness permission prompt; returns whether it was granted.
    func requestMotionAccess() async -> Bool {
        guard CMMotionActivityManager.isActivityAvailable() else { return false }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            let now = Date()
            activity.queryActivityStarting(from: now.addingTimeInterval(-60), to: now, to: .main) { _, _ in
                done.resume()
            }
        }
        let granted = CMMotionActivityManager.authorizationStatus() == .authorized
        if granted, isRunning {
            stop()
            start()
        }
        return granted
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        if motionUsable {
            receivingActivity = true
            activity.startActivityUpdates(to: .main) { [weak self] a in
                guard let self, let a else { return }
                self.inVehicle = a.automotive && a.confidence != .low
                self.isWalking = a.walking && !a.automotive && a.confidence != .low
                self.evaluate()
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        if receivingActivity {
            activity.stopActivityUpdates()
            receivingActivity = false
        }
        inVehicle = false
        isWalking = false
        isLikelyDriving = false
    }

    func ingest(_ location: CLLocation) {
        let now = Date()
        if location.speed >= Self.movingSpeed {
            lastMovingAt = now
            if hasParked { hasParked = false }
        }
        if location.speed >= Self.creepingSpeed {
            stoppedAt = nil
            carLocation = location
        } else if location.speed < Self.stoppedSpeed, !isWalking {
            // Follows the car into its spot, but not you down the street.
            if let stop = stoppedAt {
                if location.distance(from: stop) <= Self.maneuverMeters { carLocation = location }
            } else {
                stoppedAt = location
                carLocation = location
            }
        }
        if location.speed >= Self.fallbackSpeed {
            if fastSince == nil { fastSince = now }
        } else {
            fastSince = nil
        }
        evaluate()
    }

    /// Looks again as time passes: no new fixes come while the car stands still.
    func evaluate() {
        guard isRunning else { return }
        let now = Date()
        if !hasParked, let lastMovingAt {
            let stopped = now.timeIntervalSince(lastMovingAt)
            if stopped >= Self.parkedDelay || (isWalking && stopped >= Self.walkingDelay) { hasParked = true }
        }
        let driving: Bool
        if motionUsable {
            let recentlyMoving = lastMovingAt.map { now.timeIntervalSince($0) < Self.recentWindow } ?? false
            driving = inVehicle && recentlyMoving
        } else {
            driving = fastSince.map { now.timeIntervalSince($0) >= Self.fallbackDuration } ?? false
        }
        if driving != isLikelyDriving { isLikelyDriving = driving }
    }
}

/// "Driving? Switch to drive mode" — a banner rather than an alert, so it never
/// blocks the map while you're on the road, but loud enough to catch at a glance:
/// dark glass, a pulsing wheel, a haptic tap, and big targets for a mounted phone.
/// Drive mode is the default: the Drive mode button fills up as a countdown and
/// starts it when full, unless you tap "Not now".
struct DrivePrompt: View {
    /// How long until drive mode starts on its own.
    var countdown: Duration = .seconds(10)
    let onAccept: () -> Void
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = false
    @State private var pulsing = false
    @State private var progress: CGFloat = 0

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 14) {
                wheel
                VStack(alignment: .leading, spacing: 2) {
                    Text("Driving?")
                        .font(.system(size: 26, weight: .heavy, design: .rounded))
                    Text("See the rules on both sides of the street")
                        .font(.system(size: 15, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(2)
                        .minimumScaleFactor(0.8)
                }
                .foregroundStyle(.white)
                Spacer(minLength: 0)
            }

            HStack(spacing: 10) {
                Button(action: onDismiss) {
                    Text("Not now")
                        .font(.system(size: 17, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .background(.white.opacity(0.18), in: Capsule())
                }
                .frame(maxWidth: 120)
                Button(action: onAccept) { driveButtonLabel }
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 16)
        .modifier(GlassRoundedBackground(cornerRadius: 26))
        .environment(\.colorScheme, .dark)
        .sensoryFeedback(.warning, trigger: appeared)
        .accessibilityElement(children: .contain)
        .onAppear {
            appeared = true
            if !reduceMotion { pulsing = true }
            withAnimation(.linear(duration: seconds)) { progress = 1 }
            AccessibilityNotification.Announcement("Driving? Drive mode starts in \(Int(seconds)) seconds.").post()
        }
        .task {
            // Cancelled if the prompt goes away first ("Not now", or you stop driving).
            guard (try? await Task.sleep(for: countdown)) != nil else { return }
            onAccept()
        }
    }

    /// The steering wheel, with a ring pulsing out from it.
    private var wheel: some View {
        ZStack {
            Circle()
                .stroke(.white.opacity(pulsing ? 0 : 0.7), lineWidth: 3)
                .scaleEffect(pulsing ? 1.45 : 1)
                .animation(pulsing ? .easeOut(duration: 1.3).repeatForever(autoreverses: false) : .default,
                           value: pulsing)
            Circle().fill(.white)
            Image(systemName: "steeringwheel")
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(.black)
                .symbolEffect(.wiggle, options: .repeat(.periodic(delay: 1.5)), isActive: !reduceMotion)
        }
        .frame(width: 58, height: 58)
        .accessibilityHidden(true)
    }

    private var seconds: Double {
        Double(countdown.components.seconds) + Double(countdown.components.attoseconds) / 1e18
    }

    /// White fills the button from left to right as the countdown runs; the
    /// label flips from white to black where the fill has reached.
    private var driveButtonLabel: some View {
        let label = Label("Drive mode", systemImage: "steeringwheel")
            .font(.system(size: 19, weight: .heavy, design: .rounded))
            .frame(maxWidth: .infinity, minHeight: 54)
        return ZStack {
            label
                .foregroundStyle(.white)
                .background(.white.opacity(0.12))
            label
                .foregroundStyle(.black)
                .background(.white)
                .mask(alignment: .leading) {
                    GeometryReader { geo in
                        Rectangle().frame(width: geo.size.width * progress)
                    }
                }
        }
        .clipShape(Capsule())
        .overlay { Capsule().strokeBorder(.white, lineWidth: 2) }
    }
}

// MARK: - Geometry helpers

private func normalize(_ degrees: Double) -> Double {
    let d = degrees.truncatingRemainder(dividingBy: 360)
    return d < 0 ? d + 360 : d
}

/// Signed smallest difference a − b, in degrees (−180…180).
private func angleDelta(_ a: Double, _ b: Double) -> Double {
    var d = (a - b).truncatingRemainder(dividingBy: 360)
    if d > 180 { d -= 360 }
    if d < -180 { d += 360 }
    return d
}

private func smoothAngle(_ from: Double, _ to: Double, _ amount: Double) -> Double {
    normalize(from + angleDelta(to, from) * amount)
}

private func bearing(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
    let pa = MKMapPoint(a), pb = MKMapPoint(b)
    return normalize(atan2(pb.x - pa.x, -(pb.y - pa.y)) * 180 / .pi)
}

private func offset(_ p: MKMapPoint, meters: Double, bearing: Double, metersPerMapPoint mppm: Double) -> MKMapPoint {
    let r = bearing * .pi / 180
    let d = meters / mppm
    return MKMapPoint(x: p.x + sin(r) * d, y: p.y - cos(r) * d)
}

private func offset(_ c: CLLocationCoordinate2D, meters: Double, bearing: Double) -> CLLocationCoordinate2D {
    offset(MKMapPoint(c), meters: meters, bearing: bearing,
           metersPerMapPoint: MKMetersPerMapPointAtLatitude(c.latitude)).coordinate
}

private func easeInOut(_ t: Double) -> Double { t * t * (3 - 2 * t) }

private func interpolate(_ a: MKMapCamera, _ b: MKMapCamera, _ t: Double) -> MKMapCamera {
    let pa = MKMapPoint(a.centerCoordinate), pb = MKMapPoint(b.centerCoordinate)
    let center = MKMapPoint(x: pa.x + (pb.x - pa.x) * t, y: pa.y + (pb.y - pa.y) * t).coordinate
    // Zoom geometrically so the change feels even.
    let distance = exp(log(max(a.centerCoordinateDistance, 1)) * (1 - t) + log(max(b.centerCoordinateDistance, 1)) * t)
    return MKMapCamera(lookingAtCenter: center, fromDistance: distance,
                       pitch: a.pitch + (b.pitch - a.pitch) * t,
                       heading: smoothAngle(a.heading, b.heading, t))
}
