import SwiftUI

/// Asking to park where a drive just ended: the curb on each side of the
/// street there, and which one is picked.
struct ParkPrompt: Identifiable {
    struct Side {
        let spot: CurbSpot
        /// "Left · East", or "East side" when the way it was driven isn't known.
        let label: String
    }

    let id = UUID()
    let sides: [Side]
    var selected: Int

    var spot: CurbSpot { sides[selected].spot }
}

struct ParkingDetailSheet: View {
    let segment: ParkingSegment
    /// Where on this curb you are, when you're at it: parking puts the car
    /// there, under the rules of that very spot.
    var spot: CurbSpot? = nil
    /// Set when a drive just ended here: the sheet asks to park, on either side.
    var prompt: Binding<ParkPrompt>? = nil
    let holidays: [NamedHoliday]
    let sourceDates: DataSourceDates
    let cars: [Car]
    /// In the day parking view, the stay the map is colored for: the verdict
    /// is for it, rather than for right now.
    var dayParkingTrip: DayParkingTrip? = nil
    /// Parks a car here: nil for the only one (made on the first park). On
    /// curbs with commercial-only hours, whether the car is a commercial
    /// vehicle; nil elsewhere.
    let onPark: (_ carID: UUID?, _ isCommercialVehicle: Bool?) -> Void
    let onUnpark: (_ carID: UUID) -> Void
    /// Adds a car, naming the first too when this is the second; its ID.
    let onAddCar: (_ name: String, _ firstCarName: String) -> UUID

    @Environment(\.dismiss) private var dismiss
    @State private var showUnparkConfirm = false
    @State private var showMoveConfirm = false
    /// With several cars, which to park (or unpark) here.
    @State private var showCarPicker = false
    /// Naming a car being added, then parking it.
    @State private var showAddCar = false
    @State private var newCarName = ""
    @State private var firstCarName = ""
    /// What to do once a dialog has closed: show the next one, or park
    /// (see `vehicleAnswer`).
    @State private var afterDialog: (() -> Void)?
    /// The car being parked: nil for the only one.
    @State private var parkingCarID: UUID?
    /// Whether it's parked somewhere else now, and its name with several
    /// cars. Kept from when it was chosen: a car just added isn't in `cars`
    /// until the sheet next updates.
    @State private var parkingCarMoves = false
    @State private var parkingCarName: String?
    @State private var showVehicleQuestion = false
    /// The answer, acted on once the question has closed: it can show as a
    /// popover, which `dismiss()` would close instead of the sheet.
    @State private var vehicleAnswer: Bool?
    /// Something in effect right now that means the car can't be here.
    @State private var parkWarning: ParkWarning?

    private struct ParkWarning {
        let title: String
        var detail: String? = nil
        let isCommercialVehicle: Bool?
    }
    /// The sheet rests at two heights that fit its content: collapsed (header,
    /// verdict, toggle) and expanded (every posted rule), with the pay and park
    /// buttons and footnote pinned below either way.
    @State private var summaryHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0
    @State private var bottomHeight: CGFloat = 0
    /// The posted rules, hidden to start: the verdict is what matters at a glance.
    @State private var showsDetails = Self.startsWithDetails

    #if DEBUG
    private static var startsWithDetails: Bool {
        guard let scene = ScreenshotScene.current else { return false }
        return scene.showsDetails || UserDefaults.standard.bool(forKey: "showsDetails")
    }
    #else
    private static let startsWithDetails = false
    #endif

    private var collapsedDetent: PresentationDetent { .height(max(summaryHeight + bottomHeight, 200)) }
    private var expandedDetent: PresentationDetent { .height(max(fullHeight + bottomHeight, 200)) }

    var body: some View {
        VStack(spacing: 0) {
            // Anchored to the top and clipped: moving between the two heights
            // (Show / Hide, or a drag) reveals the rules above the park button,
            // which stays put.
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        // Drag handle
                        Capsule()
                            .fill(.quaternary)
                            .frame(width: 36, height: 5)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 10)
                            .padding(.bottom, 18)

                        // Street header
                        VStack(alignment: .leading, spacing: 5) {
                            if prompt != nil {
                                Text("Park here?")
                                    .font(.system(size: 28, weight: .heavy, design: .rounded))
                                    .padding(.bottom, 4)
                            }
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(segment.street.localizedCapitalized)
                                    .font(.system(size: 22, weight: .bold))

                                if isParked {
                                    // With several cars, which are here.
                                    HStack(spacing: 4) {
                                        Image(systemName: "car.fill")
                                        if hasSeveralCars {
                                            Text(carsHere.map(\.name).joined(separator: ", "))
                                                .lineLimit(1)
                                        }
                                    }
                                    .font(.system(size: 12, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.green, in: Capsule())
                                    .transition(.scale(scale: 0.5).combined(with: .opacity))
                                }
                            }
                            .animation(.spring(response: 0.4, dampingFraction: 0.6), value: isParked)

                            if !segment.fromStreet.isEmpty || !segment.toStreet.isEmpty {
                                Text(blockDescription)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }

                            if let prompt, prompt.wrappedValue.sides.count > 1 {
                                Picker("Side of the street", selection: prompt.selected) {
                                    ForEach(prompt.wrappedValue.sides.indices, id: \.self) { i in
                                        Text(prompt.wrappedValue.sides[i].label).tag(i)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .padding(.top, 10)
                            } else if !segment.side.isEmpty {
                                Text(segment.sideText)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .padding(.top, 1)
                            }
                        }
                        .padding(.horizontal, 20)

                        // What the rules mean right now, strictest first.
                        TimelineView(.everyMinute) { _ in
                            VerdictRow(segment: segment, spot: spot, holidays: holidays, trip: dayParkingTrip)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 16)

                        if let spot {
                            TimelineView(.everyMinute) { _ in
                                SpotSection(spot: spot, calendar: CountdownCalendar(holidays: holidays))
                            }
                            .padding(.horizontal, 20)
                            .padding(.top, 14)
                        }

                        detailsToggle
                            .padding(.horizontal, 20)
                            .padding(.top, 14)
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { summaryHeight = $0 }

                    // Always laid out, so the expanded height is known; clipped
                    // away while collapsed.
                    details
                        .opacity(showsDetails ? 1 : 0)
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fullHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.never)
            .scrollDisabled(!showsDetails)   // a drag while collapsed moves the sheet

            VStack(spacing: 0) {
                // Pinned with the park button, so paying never needs the rules open.
                if let meter = segment.meter {
                    PayWithParkNYCButton(zone: meter.zone)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 10)
                }

                Button {
                    if hasSeveralCars {
                        showCarPicker = true
                    } else if isParked {
                        showUnparkConfirm = true
                    } else {
                        beginPark(carID: nil, moves: onlyCarIsParkedElsewhere, name: nil, confirmingMove: true)
                    }
                } label: {
                    Label(buttonLabel, systemImage: buttonIcon)
                        .font(.system(size: 17, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(buttonColor, in: RoundedRectangle(cornerRadius: 14))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 10)

                if prompt != nil {
                    Button("Not Now") { dismiss() }
                        .font(.system(size: 17, weight: .semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .padding(.bottom, 6)
                }

                Text(footnote)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
            }
            .padding(.top, 24)
            // Never squeezed, even at the placeholder height before the sheet
            // has measured itself: a squeezed footnote would be measured short.
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { bottomHeight = $0 }
        }
        .presentationDetents([collapsedDetent, expandedDetent], selection: Binding(
            get: { showsDetails ? expandedDetent : collapsedDetent },
            set: { detent in withAnimation(.easeInOut(duration: 0.2)) { showsDetails = detent == expandedDetent } }))
        .alert("Unpark Car?", isPresented: $showUnparkConfirm) {
            Button("Unpark", role: .destructive) {
                if let car = carsHere.first { onUnpark(car.id) }
                dismiss()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("Are you sure you want to unpark your car?")
        }
        // The one car is parked elsewhere: move it, or this is another car.
        .alert("Move Car Here?", isPresented: $showMoveConfirm) {
            Button("Move Car") { afterDialog = continuePark }
            Button("Park Another Car") { afterDialog = startAddingCar }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This will move your parked car to \(segment.street.localizedCapitalized).")
        }
        .confirmationDialog("Which car?", isPresented: $showCarPicker, titleVisibility: .visible) {
            ForEach(carsElsewhere) { car in
                Button(car.parked.map { "\(car.name) · move from \($0.street.localizedCapitalized)" } ?? car.name) {
                    afterDialog = {
                        beginPark(carID: car.id, moves: car.parked != nil, name: car.name, confirmingMove: false)
                    }
                }
            }
            Button("Add a Car") { afterDialog = startAddingCar }
            ForEach(carsHere) { car in
                Button("Unpark \(car.name)", role: .destructive) {
                    onUnpark(car.id)
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) { }
        }
        .onChange(of: showCarPicker) { _, showing in runAfterDialog(showing) }
        .onChange(of: showMoveConfirm) { _, showing in runAfterDialog(showing) }
        // A second car names both, so they can be told apart from now on.
        .alert(hasSeveralCars ? "Add a Car" : "Name Your Cars", isPresented: $showAddCar) {
            if !hasSeveralCars, let first = cars.first {
                TextField(first.parked.map { "Car on \($0.street.localizedCapitalized)" } ?? first.name,
                          text: $firstCarName)
            }
            TextField(hasSeveralCars ? "Name" : "This car", text: $newCarName)
            Button("Park Here") {
                let id = onAddCar(newCarName, firstCarName)
                let name = newCarName.trimmingCharacters(in: .whitespaces)
                afterDialog = {
                    beginPark(carID: id, moves: false, name: name.isEmpty ? nil : name, confirmingMove: false)
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(hasSeveralCars ? "Name the car you're parking here."
                 : "So you can tell them apart. Pick which car each time you park.")
        }
        .onChange(of: showAddCar) { _, showing in runAfterDialog(showing) }
        .confirmationDialog("Is this a commercial vehicle?", isPresented: $showVehicleQuestion,
                            titleVisibility: .visible) {
            Button("Commercial vehicle") { vehicleAnswer = true }
            Button("Passenger car") { vehicleAnswer = false }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text(commercialMessage)
        }
        .onChange(of: showVehicleQuestion) { _, showing in
            guard !showing, let answer = vehicleAnswer else { return }
            vehicleAnswer = nil
            attemptPark(isCommercialVehicle: answer)
        }
        .alert(parkWarning?.title ?? "", isPresented: Binding(get: { parkWarning != nil },
                                                              set: { if !$0 { parkWarning = nil } }),
               presenting: parkWarning) { warning in
            Button("Park Anyway", role: .destructive) { park(isCommercialVehicle: warning.isCommercialVehicle) }
            Button("Cancel", role: .cancel) { }
        } message: { warning in
            Text((warning.detail.map { $0 + " " } ?? "")
                 + "Parking here now can get you a ticket or towed." + movesHereNote)
        }
    }

    /// The rules a car parked here is under: this spot's, or the block's.
    private var moveWindows: [CurbWindow] { spot?.moveWindows ?? segment.moveWindows }

    private var hasSeveralCars: Bool { cars.count > 1 }

    private var carsHere: [Car] { cars.filter { $0.parked?.segmentID == segment.id } }

    private var carsElsewhere: [Car] { cars.filter { $0.parked?.segmentID != segment.id } }

    private var isParked: Bool { !carsHere.isEmpty }

    /// With one car, whether it's parked on another block.
    private var onlyCarIsParkedElsewhere: Bool {
        guard !hasSeveralCars, let parked = cars.first?.parked else { return false }
        return parked.segmentID != segment.id
    }

    /// " Your parked car will move here." / " Civic will move here."
    private var movesHereNote: String {
        guard parkingCarMoves else { return "" }
        return parkingCarName.map { " \($0) will move here." } ?? " Your parked car will move here."
    }

    /// With several cars, every action starts by asking which car. With one
    /// parked elsewhere, still "Park Here": it then asks whether to move that
    /// car or park another.
    private var buttonLabel: String {
        if hasSeveralCars { return carsElsewhere.isEmpty ? "Unpark Car" : "Park Here" }
        return isParked ? "Unpark Car" : "Park Here"
    }

    private var buttonIcon: String {
        buttonLabel == "Unpark Car" ? "car" : "car.fill"
    }

    private var buttonColor: Color {
        buttonLabel == "Unpark Car" ? .green : .accentColor
    }

    private func startAddingCar() {
        newCarName = ""
        firstCarName = ""
        showAddCar = true
    }

    private func runAfterDialog(_ showing: Bool) {
        guard !showing, let next = afterDialog else { return }
        afterDialog = nil
        next()
    }

    /// Parks a car: nil for the only one. `confirmingMove` asks before moving
    /// the one car from where it's parked, offering to park another instead
    /// (a picked car already said where it's parked).
    private func beginPark(carID: UUID?, moves: Bool, name: String?, confirmingMove: Bool) {
        parkingCarID = carID
        parkingCarMoves = moves
        parkingCarName = name
        if confirmingMove && moves {
            showMoveConfirm = true
        } else {
            continuePark()
        }
    }

    /// Asks whether it's a commercial vehicle where that matters, then parks.
    private func continuePark() {
        if segment.meter?.profile.commercial != nil || loadingZone != nil {
            // Commercial hours mean pay for some cars, move for others; truck
            // loading hours, stay for some, move for others.
            showVehicleQuestion = true
        } else {
            attemptPark(isCommercialVehicle: nil)
        }
    }

    private func park(isCommercialVehicle: Bool? = nil) {
        onPark(parkingCarID, isCommercialVehicle)
        dismiss()
    }

    private var blockDescription: String {
        let from = segment.fromStreet.localizedCapitalized
        let to   = segment.toStreet.localizedCapitalized
        if from.isEmpty { return to }
        if to.isEmpty   { return from }
        return "\(from) → \(to)"
    }

    /// Parks, unless a rule in effect right now means this car can't be here,
    /// in which case it warns first.
    private func attemptPark(isCommercialVehicle: Bool?) {
        let windows = moveWindows.forVehicle(isCommercial: isCommercialVehicle)
        if spot?.here.contains(where: { $0.source == .hydrant }) == true {
            parkWarning = ParkWarning(title: "Fire hydrant", detail: "There's no standing within 15 feet of one, anytime.",
                                      isCommercialVehicle: isCommercialVehicle)
        } else if let rule = windows.restrictionInEffect(in: CountdownCalendar(holidays: holidays)) {
            parkWarning = ParkWarning(title: rule.inEffectText, isCommercialVehicle: isCommercialVehicle)
        } else {
            park(isCommercialVehicle: isCommercialVehicle)
        }
    }

    /// A truck loading zone covering the block, or this spot on it.
    private var loadingZone: CurbRestriction? {
        segment.restrictions.first { $0.kind == .loading && !$0.partOfBlock }
            ?? spot?.here.lazy.compactMap { rule in
                if case .posted(let r) = rule.source, r.kind == .loading { r } else { nil }
            }.first
    }

    /// "Only commercial vehicles can park here until 2 PM." / "…Mon–Fri 7 AM–2 PM.",
    /// or "Only trucks loading and unloading can stand here until 7 PM."
    private var commercialMessage: String {
        let cal = CountdownCalendar(holidays: holidays)
        if let profile = segment.meter?.profile, let tier = profile.commercial {
            let when: String
            if case .commercialOnly(let until) = profile.state(in: cal) {
                when = "until \(ParkingTime.format(minutes: until % (24 * 60)))"
            } else {
                when = tier.compactHours
            }
            return "Only commercial vehicles can park here \(when).\(movesHereNote)"
        }
        guard let zone = loadingZone else { return "" }
        let now = MoveCountdown.next(for: moveWindows.filter { $0.kind == .loading }, in: cal)
        let when = now.flatMap { c in
            c.isUnderway ? c.endMinutes.map { "until \(ParkingTime.format(minutes: $0 % (24 * 60)))" } : nil
        } ?? (zone.isAnytime ? "anytime" : zone.hoursText ?? "")
        return "Only trucks loading and unloading can stand here \(when).\(movesHereNote)"
    }

    /// "Street cleaning · No standing · Meter" · Show / Hide
    private var detailsToggle: some View {
        Button {
            withAnimation(.snappy(duration: 0.3)) { showsDetails.toggle() }
        } label: {
            HStack(spacing: 6) {
                Text(sections.map(sectionTitle).joined(separator: " · "))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(showsDetails ? "Hide" : "Show")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color.accentColor)
                    .rotationEffect(.degrees(showsDetails ? 180 : 0))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(showsDetails ? "Hide posted rules" : "Show posted rules")
    }

    /// Every posted rule: cleaning, no standing / stopping / parking, loading, and the meter.
    private var details: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(sections, id: \.self) { section in
                Divider().padding(.vertical, 16)
                switch section {
                case .cleaning:
                    VStack(alignment: .leading, spacing: 14) {
                        SectionTitle(text: "Street cleaning", systemImage: "nosign.app")
                        ForEach(segment.rules) { rule in
                            RuleRow(rule: rule)
                        }
                    }
                case .restrictions:
                    RestrictionsSection(segment: segment)
                case .meter:
                    if let meter = segment.meter {
                        MeterSection(meter: meter, holidays: holidays, moveWindows: segment.moveWindows)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
    }

    private enum Section: Hashable { case cleaning, restrictions, meter }

    private func sectionTitle(_ section: Section) -> String {
        switch section {
        case .cleaning:     return "Street cleaning"
        case .restrictions: return Set(segment.restrictions.map(\.title)).sorted().joined(separator: " · ")
        case .meter:        return "Meter"
        }
    }

    private var sections: [Section] {
        var out: [Section] = []
        if segment.hasCleaning { out.append(.cleaning) }
        if !segment.restrictions.isEmpty { out.append(.restrictions) }
        if segment.meter != nil { out.append(.meter) }
        return out
    }

    /// Posted signs win, and how fresh the data is.
    private var footnote: String {
        var sources: [String] = []
        if let signs = sourceDates.signs, segment.hasCleaning || !segment.restrictions.isEmpty {
            sources.append("Signs as of \(signs.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: .newYork)))")
        }
        if let meters = sourceDates.meters, segment.meter != nil {
            sources.append("Meters as of \(meters.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: .newYork)))")
        }
        let asOf = sources.isEmpty ? "" : "\n" + sources.joined(separator: " · ")
        return "Posted signs take precedence." + asOf
    }
}

/// "No standing until 7 PM", "Free until Thu 8:30 AM · then street cleaning";
/// for a planned stay, "Free for 2 hr", "No parking for 2 hr".
private struct VerdictRow: View {
    let segment: ParkingSegment
    /// Counts the rules at this very spot too.
    let spot: CurbSpot?
    let holidays: [NamedHoliday]
    let trip: DayParkingTrip?

    var body: some View {
        let tripCal = trip?.calendar(holidays: holidays)
        if let trip, let tripCal, let verdict = segment.dayParkingVerdict(minutes: trip.minutes, in: tripCal,
                                                                               windows: spot?.moveWindows) {
            let canPark = if case .noParking = verdict { false } else { true }
            row(color: verdict.kind.color, title: Self.title(verdict, trip),
                detail: (trip.start == nil ? "" : "From \(trip.startText) · ") + verdict.sentence,
                partOfBlock: canPark ? segment.partOfBlockRule(in: tripCal,
                                                               before: tripCal.minuteOfDay + trip.minutes,
                                                               unlocatedOnly: spot != nil) : nil,
                holiday: holidayNote(segment.suspendedByHoliday(minutes: trip.minutes, in: tripCal,
                                                                windows: spot?.moveWindows),
                                     on: trip.startDate))
        } else {
            nowRow
        }
    }

    private var moveWindows: [CurbWindow] { spot?.moveWindows ?? segment.moveWindows }

    private static func title(_ v: DayParkingVerdict, _ trip: DayParkingTrip) -> String {
        switch v.kind {
        case .free:           return "Free for \(trip.durationText)"
        case .paid:           return "Paid parking for \(trip.durationText)"
        case .commercialOnly:
            if case .noParking(.rule(.loading), _, _, _) = v { return "Truck loading only" }
            return "Commercial vehicles only"
        case .noParking:      return "No parking for \(trip.durationText)"
        }
    }

    /// "New Year's Day · No Parking is off": the rule a holiday sets aside,
    /// so a verdict of free beside a weekday sign doesn't look like a mistake.
    private func holidayNote(_ off: CurbWindow.Kind?, on date: Date) -> String? {
        guard let off else { return nil }
        let text = off.holidayOffText
        let what: String = text.prefix(1).uppercased() + text.dropFirst()
        let name = holidays.holiday(on: date)?.name ?? "Holiday"
        return "\(name) · \(what)"
    }

    /// `partOfBlock`: a rule on part of the block that the title doesn't count,
    /// in its own color so it isn't missed. `holiday`: what the holiday sets
    /// aside here.
    private func row(color: Color, title: String, detail: String?,
                     partOfBlock: (rule: CurbRestriction, when: MoveCountdown)? = nil,
                     holiday: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
                if let detail {
                    Text(detail)
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                if let holiday {
                    Label(holiday, systemImage: "calendar.badge.checkmark")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                if let partOfBlock {
                    Text(partOfBlockText(partOfBlock.rule, partOfBlock.when))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(partOfBlock.rule.kind == .loading ? MeterState.Kind.commercialOnly.color
                                                                           : MoveUrgency(days: 0).color)
                        .padding(.top, 2)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var nowRow: some View {
        let cal = CountdownCalendar(holidays: holidays)
        let countdown = MoveCountdown.next(for: moveWindows, in: cal)
        let (title, detail) = texts(countdown)
        let cantPark = countdown.map { $0.isUnderway && !$0.kind.isMeter } ?? false
        // Before "Free until …" runs out, or any time this week.
        let deadline = countdown.map { $0.days * 24 * 60 + $0.startMinutes } ?? 8 * 24 * 60
        return row(color: dotColor(countdown), title: title, detail: detail,
                   partOfBlock: cantPark ? nil : segment.partOfBlockRule(in: cal, before: deadline,
                                                                          unlocatedOnly: spot != nil),
                   holiday: holidayNote(moveWindows.suspendedByHoliday(in: cal), on: AppClock.now))
    }

    /// "Truck loading at the Greenwich Street end until 7 PM", "No standing on
    /// part of the block from Thu 7 AM".
    private func partOfBlockText(_ rule: CurbRestriction, _ c: MoveCountdown) -> String {
        let what = switch c.kind {
        case .loading:    "Truck loading"
        case .noStopping: "No stopping"
        case .noParking:  "No parking"
        case .authorized: rule.title
        default:          "No standing"
        }
        let when: String
        if c.isUnderway {
            when = c.endMinutes.map { "until \(ParkingTime.format(minutes: $0 % (24 * 60)))" } ?? "anytime"
        } else {
            let time = ParkingTime.format(minutes: c.startMinutes)
            let day = switch c.days {
            case 0:  ""
            case 1:  "tomorrow "
            default: "\(c.weekday.short.capitalized) "
            }
            when = "from \(day)\(time)"
        }
        return "\(what) \(segment.whereText(rule)) \(when)"
    }

    /// Meter colors while the meter or commercial hours apply, as in the Meters
    /// view, so red only ever means no one can park; the countdown's otherwise.
    private func dotColor(_ c: MoveCountdown?) -> Color {
        switch c {
        case let c? where c.isUnderway && c.kind == .meter:         return MeterState.Kind.paid.color
        case let c? where c.isUnderway && c.kind.isCommercialOnly: return MeterState.Kind.commercialOnly.color
        default: return MoveUrgency(days: c?.days).color
        }
    }

    private func texts(_ c: MoveCountdown?) -> (String, String?) {
        guard !moveWindows.isEmpty else {
            return (spot == nil ? "No rules for the whole block" : "No posted rules right here", nil)
        }
        guard let c else { return ("Free all week", nil) }
        if c.isUnderway {
            let until = c.endMinutes.map { " until \(ParkingTime.format(minutes: $0 % (24 * 60)))" } ?? " anytime"
            switch c.kind {
            case .cleaning:   return ("Street cleaning" + until, nil)
            case .noStanding:
                // A hydrant's curb isn't for that either.
                let isHydrant = spot?.here.contains { $0.source == .hydrant } ?? false
                return ("No standing" + until, isHydrant ? nil : "You can stop to drop off or pick up passengers.")
            case .noParking:  return ("No parking" + until, nil)
            case .noStopping: return ("No stopping" + until, nil)
            case .commercial: return ("Commercial vehicles only" + until, nil)
            case .loading:    return ("Truck loading only" + until, "You can stop to drop off or pick up passengers.")
            case .authorized:
                let rule = segment.restrictions.first { $0.kind == .authorized && !$0.partOfBlock }
                let title = rule?.title ?? spot?.here.first { $0.windows.first?.kind == .authorized }?.title
                return ((title ?? "Authorized vehicles only") + until, nil)
            case .timeLimit:  return ("Time limit is up", nil)
            case .meter:      return ("Paid parking" + until, nil)
            }
        }
        let time = ParkingTime.format(minutes: c.startMinutes)
        let when = switch c.days {
        case 0:  time
        case 1:  "tomorrow \(time)"
        default: "\(c.weekday.short.capitalized) \(time)"
        }
        let then = switch c.kind {
        case .cleaning:   "street cleaning"
        case .noStanding: "no standing"
        case .noParking:  "no parking"
        case .noStopping: "no stopping"
        case .commercial: "commercial vehicles only"
        case .loading:    "truck loading only"
        case .authorized: "authorized vehicles only"
        case .timeLimit:  "the time limit is up"
        case .meter:      "meters"
        }
        return ("Free until \(when)", "Then \(then)")
    }
}

/// What's right where you are: the hydrant or short zone this spot is in, and
/// any close enough that the location could be off by that much. The block's
/// own rules are the verdict's, above.
private struct SpotSection: View {
    let spot: CurbSpot
    let calendar: CountdownCalendar

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("At your location", systemImage: "location.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
            ForEach(spot.here, id: \.self) { rule in
                row(rule, where: "Right here", isHere: true)
            }
            ForEach(spot.nearby, id: \.self) { nearby in
                row(nearby.rule, where: spot.whereText(nearby), isHere: false)
            }
            if spot.here.isEmpty && spot.nearby.isEmpty {
                Text(spot.knowsHydrants ? "No hydrant or short zone within 40 feet that we know of."
                                        : "No short zone within 40 feet that we know of.")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            } else if spot.here.isEmpty {
                Text("Location can be off by this much. Check the signs.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
    }

    private func row(_ rule: CurbStretchRule, where place: String, isHere: Bool) -> some View {
        let countdown = rule.countdown(in: calendar)
        let color = countdown?.kind.isCommercialOnly == true ? MeterState.Kind.commercialOnly.color
                                                             : MoveUrgency(days: countdown?.days).color
        return HStack(alignment: .top, spacing: 10) {
            rule.icon
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(isHere ? .white : color)
                .frame(width: 32, height: 32)
                .background(isHere ? color : color.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(rule.title)
                    .font(.system(size: 15, weight: .semibold))
                if let hours = rule.hoursText {
                    Text(hours)
                        .font(.system(size: 14, weight: .medium))
                }
                Text(place)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Every posted rule but street cleaning: rush-hour, school and overnight
/// no-standing rules, anytime zones (bus stops, fire zones, hydrant and corner
/// zones), truck loading, Authorized Vehicles Only, time limits; then notices.
/// Rules with hours first, then the anytime zones, then notices.
private struct RestrictionsSection: View {
    let segment: ParkingSegment

    private var restrictions: [CurbRestriction] {
        let order = { (r: CurbRestriction) in r.kind == .notice ? 2 : r.isAnytime ? 1 : 0 }
        return segment.restrictions.enumerated()
            .sorted { (order($0.element), $0.offset) < (order($1.element), $1.offset) }
            .map(\.element)
    }

    var body: some View {
        let rules = restrictions
        let titles = Set(rules.map(\.title))
        let kinds = Set(rules.map(\.kind))
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: titles.count == 1 ? rules[0].title : "Posted rules",
                         systemImage: kinds == [.loading] ? "box.truck"
                             : kinds == [.limit] ? "clock"
                             : kinds == [.notice] ? "info.circle" : "exclamationmark.octagon")
            ForEach(rules, id: \.self) { r in
                VStack(alignment: .leading, spacing: 3) {
                    Text([titles.count > 1 ? r.title : nil, r.hoursText].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 15, weight: .medium))
                    if r.partOfBlock && r.kind != .notice {
                        Text(Self.capitalized(segment.whereText(r)))
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private static func capitalized(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }
}

private struct SectionTitle: View {
    let text: String
    let systemImage: String

    var body: some View {
        Label(text, systemImage: systemImage)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.secondary)
    }
}

/// A metered curb: what the meters mean right now, the posted limit, hours and
/// rate. Paying is the pinned `PayWithParkNYCButton`.
private struct MeterSection: View {
    let meter: MeterInfo
    let holidays: [NamedHoliday]
    /// The curb's rules, to skip a status the verdict above already gives.
    let moveWindows: [CurbWindow]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(text: "Meter", systemImage: "parkingsign")

            // One timeline for status and details, so a skipped status leaves no gap.
            TimelineView(.everyMinute) { _ in
                let cal = CountdownCalendar(holidays: holidays)
                let verdict = MoveCountdown.next(for: moveWindows, in: cal)
                VStack(alignment: .leading, spacing: 12) {
                    // Skip what the verdict above already says.
                    if !(verdict?.isUnderway == true && (verdict?.kind == .meter || verdict?.kind == .commercial)) {
                        status(in: cal)
                    }
                    if let paid = meter.profile.paid {
                        tierDetails(paid, heading: meter.profile.vehicles == .dual ? "All vehicles" : nil)
                    }
                    if let commercial = meter.profile.commercial {
                        tierDetails(commercial, heading: "Commercial vehicles only")
                    }
                }
            }
        }
    }

    /// "Paid now · until 7 PM", "Meters off today · Christmas Day · free until Mon 9 AM"
    private func status(in cal: CountdownCalendar) -> some View {
        let state = meter.profile.state(in: cal)
        let title: String
        var details: [String] = []
        switch state {
        case .paid:
            title = "Paid now"
            details.append(state.untilText ?? "")
        case .commercialOnly:
            title = "Commercial vehicles only"
            details.append(state.untilText ?? "")
        case .noParking:
            title = "No parking"
            details.append(state.untilText ?? "")
        case .free:
            let holiday = holidays.first { $0.metersSuspended && Calendar.newYork.isDate($0.date, inSameDayAs: AppClock.now) }
            // "Today" when they don't run at all today (Sunday, a holiday).
            let windows = (meter.profile.paid?.windows ?? []) + (meter.profile.commercial?.windows ?? [])
            let runsToday = cal.days.first.map { day in
                !day.metersOff && windows.contains { $0.covers(day.weekday) }
            } ?? false
            title = runsToday ? "Meters off now" : "Meters off today"
            if let holiday { details.append(holiday.name) }
            if let until = state.untilText { details.append("free \(until)") }
        }
        let detail = details.filter { !$0.isEmpty }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Circle()
                    .fill(state.kind.color)
                    .frame(width: 10, height: 10)
                Text(title)
                    .font(.system(size: 17, weight: .semibold))
            }
            if !detail.isEmpty {
                Text(detail.prefix(1).uppercased() + detail.dropFirst())
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .padding(.leading, 18)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func tierDetails(_ tier: MeterProfile.Tier, heading: String?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let heading {
                Text(heading)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            Text([tier.limit.map { "\($0) max" }, tier.compactHours].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 15, weight: .medium))
            if let rate = tier.rate {
                Text(rate)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
        }
    }

}

/// Hands off to ParkNYC to pay, with the curb's zone copied for pasting there.
private struct PayWithParkNYCButton: View {
    let zone: String

    @Environment(\.openURL) private var openURL
    @State private var copied = false

    var body: some View {
        Button(action: pay) {
            HStack {
                Label("Pay with ParkNYC", systemImage: "arrow.up.forward.app")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Text(copied ? "Zone copied" : "Zone \(zone)")
                    .font(.system(size: 14, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityHint("Copies zone \(zone) and opens ParkNYC")
    }

    /// There's no supported ParkNYC link that fills in a zone, so copy it for
    /// pasting there. Opening it leaves this sheet as it was.
    private func pay() {
        UIPasteboard.general.string = zone
        withAnimation { copied = true }
        openURL(ParkNYC.url)
    }
}

private struct RuleRow: View {
    let rule: ParkingRule

    var body: some View {
        HStack(spacing: 0) {
            // Day pills — try 3-letter names first; fall back to 1-2 letter abbreviations
            ViewThatFits(in: .horizontal) {
                dayPills(using: \.short)
                dayPills(using: \.letter)
            }

            Spacer(minLength: 8)

            // Time range
            Text("\(rule.startTime.lowercased()) – \(rule.endTime.lowercased())")
                .font(.system(size: 15, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary)
                .fixedSize()
        }
    }

    private func dayPills(using label: @escaping (ParkingDay) -> String) -> some View {
        HStack(spacing: 5) {
            ForEach(rule.days) { day in
                Text(label(day))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(day.color, in: Capsule())
                    .fixedSize()
            }
        }
        .fixedSize()
    }
}

