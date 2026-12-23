import SwiftUI
import MapKit

struct ContentView: View {
    @StateObject private var dataService           = ParkingDataService()
    @StateObject private var locationManager       = LocationManager()
    @StateObject private var notificationService   = NotificationService()
    @StateObject private var holidayService        = ASPHolidayService()
    @StateObject private var driveDetector         = DriveDetector()
    @ObservedObject private var notificationRouter = NotificationRouter.shared
    @ObservedObject private var garage = Garage.shared

    @State private var mapController = MapController()
    @State private var selectedSegment: ParkingSegment?
    @State private var labelsVisible = false
    @State private var mapHeading: Double = 0
    @State private var hasSnappedToUserLocation = false
    @State private var isFollowingUser = false
    @State private var isDrivingMode = false
    @State private var driveMatch: DriveMatch?
    @State private var isDriveFollowing = true
    @State private var showDrivePrompt = false
    /// When this drive started, and whether it showed the rules for a street:
    /// a real drive counts as a good moment for the review prompt.
    @State private var driveStartedAt: Date?
    @State private var driveShowedStreet = false
    /// A drive just ended by a curb: "Park here?"
    @State private var parkPrompt: ParkPrompt?
    /// When that was last asked, so it's once for each time the car stops.
    @State private var parkAskedAt: Date?
    /// The map's center is where the data reaches.
    @State private var isMapOnNYC = true
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @State private var showOnboarding = false
    /// The last version whose What's New was shown, or skipped because
    /// onboarding came first.
    @AppStorage("lastWhatsNewVersion") private var lastWhatsNewVersion = ""
    @State private var whatsNew: WhatsNew?
    @State private var showAbout = false
    /// "How it works" on the About page: shown once that sheet has closed.
    @State private var showOnboardingAfterAbout = false
    /// "Not now" (or ignoring the prompt) stops it asking again until then.
    @State private var drivePromptSnoozedUntil = Date.distantPast
    /// The parked car whose sheet is showing.
    @State private var shownCar: CarSheetItem?
    /// Every car, when more than one is parked.
    @State private var showCarsSheet = false
    /// A car picked from that list, whose sheet shows once the list has closed.
    @State private var carPickedFromList: UUID?
    /// The parked car the map is centered on, if any.
    @State private var centeredCarID: UUID?
    @State private var showHolidaySheet = false
    /// Street cleaning on a parked car's block, soon or under way: asked
    /// once whether to set the repark alarm.
    @State private var doubleParkOffer: DoubleParkOffer?
    @AppStorage(DoubleParking.leadMinutesKey) private var reparkLeadMinutes = DoubleParking.defaultLeadMinutes
    /// The car just parked from a block's sheet: once that sheet has closed,
    /// a moment to maybe ask for a review.
    @State private var justParkedCarID: UUID?
    /// Which view the map shows; remembered across launches.
    @AppStorage(MapDisplayMode.storageKey) private var displayMode: MapDisplayMode = .countdown
    /// Day parking's stay: when it starts (nil: now, so a fresh launch plans
    /// for now) and how long, which is remembered.
    @State private var dayParkingStart: Date?
    @AppStorage(DayParkingTrip.minutesKey) private var dayParkingMinutes = DayParkingTrip.defaultMinutes
    @State private var showDayParkingStart = false
    /// Always on in the app; screenshot scenes can turn it off for a cleaner map.
    @State private var showsHolidayBanner = true
    @Environment(\.scenePhase) private var scenePhase

    private var screenCornerRadius: CGFloat {
        (UIScreen.main.value(forKey: "_displayCornerRadius") as? CGFloat) ?? 44
    }

    /// The window's top safe-area inset (the root view ignores the safe area).
    /// Read once in `onAppear` and stored: reading UIKit insets while SwiftUI is
    /// evaluating the body creates an AttributeGraph cycle that stalls updates.
    @State private var windowSafeAreaTop: CGFloat = 59

    private static func currentWindowSafeAreaTop() -> CGFloat? {
        (UIApplication.shared.connectedScenes.first as? UIWindowScene)?
            .keyWindow?.safeAreaInsets.top
    }

    var body: some View {
        ZStack {
            Color.black
            ParkingMapView(
                controller: mapController,
                index: dataService.index,
                hydrants: dataService.hydrants,
                parkedCars: garage.parkedCars,
                showsCarNames: garage.hasSeveralCars,
                isDrivingMode: isDrivingMode,
                displayMode: displayMode,
                countdown: dataService.countdown,
                dayParking: dataService.dayParking,
                driveLocation: isDrivingMode ? locationManager.location : nil,
                driveCalendar: { [holidays = holidayService.holidays] in CountdownCalendar(holidays: holidays) },
                onDriveMatch: { match in
                    driveMatch = match
                    if match != nil { driveShowedStreet = true }
                },
                onDriveFollowChange: { isDriveFollowing = $0 },
                onCameraChange: { camera in
                    if camera.heading != mapHeading { mapHeading = camera.heading }
                },
                onCameraSettled: { camera in
                    let mapCenter = CLLocation(latitude: camera.center.latitude,
                                               longitude: camera.center.longitude)
                    isMapOnNYC = dataService.index?.covers(camera.center) ?? true
                    if isFollowingUser, !isDrivingMode, let userLoc = locationManager.location,
                       mapCenter.distance(from: userLoc) > 80 {
                        isFollowingUser = false
                    }
                    centeredCarID = garage.parkedCars.first { car in
                        guard let coord = car.parked?.carCoordinate else { return false }
                        return mapCenter.distance(from: CLLocation(latitude: coord.latitude,
                                                                   longitude: coord.longitude)) < 80
                    }?.id
                },
                onLabelsVisibleChange: { labelsVisible = $0 },
                onSelectSegment: { selectedSegment = $0 },
                onCarTap: { shownCar = CarSheetItem(id: $0) },
                onCarMoved: moveCar
            )
            .ignoresSafeArea()
            .clipShape(RoundedRectangle(cornerRadius: screenCornerRadius, style: .continuous))
        .overlay(alignment: .top) {
            Group {
                if isDrivingMode {
                    DriveHUD(match: driveMatch, holidays: holidayService.holidays,
                             mode: displayMode, trip: dayParkingTrip.wrappedValue,
                             isOutsideCoverage: isOutsideCoverage)
                        .padding(.horizontal, 12)
                        .padding(.top, windowSafeAreaTop + 6)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                } else {
                    VStack(spacing: 8) {
                        if isOutsideCoverage && !isStagingScreenshot {
                            CoverageBanner(onShowNYC: isMapOnNYC ? nil : {
                                mapController.setRegion(MapController.cityRegion)
                            })
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                        TopBanners(cars: garage.parkedCars,
                               showsNames: garage.hasSeveralCars,
                               holidays: holidayService.holidays,
                               showsHolidayBanner: showsHolidayBanner,
                               reparkLeadMinutes: reparkLeadMinutes,
                               onMoveTap: { shownCar = CarSheetItem(id: $0) },
                               onHolidayTap: { showHolidaySheet = true })
                        if showDrivePrompt {
                            DrivePrompt(onAccept: {
                                showDrivePrompt = false
                                toggleDriving()
                            }, onDismiss: snoozeDrivePrompt)
                            .transition(.asymmetric(
                                insertion: .move(edge: .top).combined(with: .scale(scale: 0.85, anchor: .top))
                                    .combined(with: .opacity),
                                removal: .opacity.combined(with: .move(edge: .top))))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, windowSafeAreaTop + 10)
                    .transition(.opacity)
                    .animation(.spring(duration: 0.45, bounce: 0.35), value: showDrivePrompt)
                    .animation(.easeInOut(duration: 0.3), value: isOutsideCoverage)
                }
            }
            .animation(.easeInOut(duration: 0.3), value: isDrivingMode)
        }
        .overlay(alignment: .top) {
            Rectangle()
                .fill(.ultraThinMaterial)
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 0.50),
                            .init(color: .clear, location: 1)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .frame(height: 50)
                .frame(maxWidth: .infinity)
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomLeading) {
            Group {
                if isDrivingMode {
                    EmptyView()
                } else if displayMode == .countdown {
                    countdownLegend
                } else if displayMode == .dayParking {
                    DayParkingCard(trip: dayParkingTrip) { showDayParkingStart = true }
                        .glassRoundedRect()
                } else if !labelsVisible {
                    dotLegend
                }
            }
            .padding(16)
            .padding(.bottom, 24)
            .transition(.opacity.combined(with: .scale(scale: 0.95, anchor: .bottomLeading)))
        }
        .animation(.easeInOut(duration: 0.2), value: labelsVisible)
        .animation(.easeInOut(duration: 0.2), value: displayMode)
        .overlay(alignment: .bottomTrailing) {
            VStack(spacing: 10) {
                if abs(mapHeading) > 1 && !isDrivingMode {
                    Button {
                        if let cam = mapController.camera {
                            mapController.setCamera(center: cam.centerCoordinate, heading: 0)
                        }
                    } label: {
                        compassNeedle
                            .rotationEffect(.degrees(-mapHeading))
                    }
                    .buttonStyle(GlassCircleButtonStyle())
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                }

                Button {
                    centerOnUser()
                } label: {
                    Image(systemName: (isDrivingMode ? isDriveFollowing : isFollowingUser)
                                      ? "location.fill" : "location")
                        .font(.system(size: 17))
                }
                .buttonStyle(GlassCircleButtonStyle())
                .accessibilityLabel("Center on my location")

                let parkedCars = garage.parkedCars
                if let parked = parkedCars.first, let record = parked.parked {
                    Button {
                        // More than one parked: which car?
                        if parkedCars.count > 1 {
                            showCarsSheet = true
                        } else if centeredCarID == parked.id {
                            shownCar = CarSheetItem(id: parked.id)
                        } else {
                            centeredCarID = parked.id
                            mapController.setRegion(center: record.carCoordinate, meters: 600)
                        }
                    } label: {
                        Image(systemName: parkedCars.count > 1 ? "car.2.fill"
                                          : centeredCarID != nil ? "car.fill" : "car")
                            .font(.system(size: 17))
                    }
                    .buttonStyle(GlassCircleButtonStyle())
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    .accessibilityLabel(parkedCars.count > 1 ? "My cars" : "My car")
                }

                Menu {
                    // While driving, ending drive mode is the main action: set apart in red,
                    // nearest the button (menus opening upward list their first item last).
                    if isDrivingMode {
                        Section {
                            Button("End drive mode", systemImage: "xmark.circle.fill", role: .destructive) {
                                toggleDriving()
                            }
                        }
                    }

                    Picker("Map view", selection: $displayMode) {
                        Label("Long-term parking", systemImage: "hourglass")
                            .tag(MapDisplayMode.countdown)
                        Label("Day parking", systemImage: "clock")
                            .tag(MapDisplayMode.dayParking)
                        Label("Cleaning days", systemImage: "nosign.app")
                            .tag(MapDisplayMode.days)
                    }
                    .pickerStyle(.inline)

                    if !isDrivingMode {
                        Button("Drive mode", systemImage: "steeringwheel") {
                            toggleDriving()
                        }
                    }

                    Button("Holiday calendar", systemImage: "calendar") {
                        showHolidaySheet = true
                    }

                    if garage.hasSeveralCars {
                        Button("My cars", systemImage: "car.2") {
                            showCarsSheet = true
                        }
                    }

                    Button("About this app", systemImage: "info.circle") {
                        showAbout = true
                    }
                } label: {
                    // Shows the steering wheel while driving so drive mode stays visible.
                    Image(systemName: isDrivingMode ? "steeringwheel" : "square.3.layers.3d")
                        .font(.system(size: 17))
                        .foregroundStyle(glassIconColor)
                        .frame(width: 52, height: 52)
                        .contentShape(Circle())
                        .modifier(GlassCircleModifier(isPressed: false))
                }
                .accessibilityLabel("Map options")
            }
            .padding(16)
            .padding(.bottom, 24)
            .animation(.easeInOut(duration: 0.25), value: abs(mapHeading) > 1)
            .animation(.easeInOut(duration: 0.25), value: garage.parkedCars.count)
            .animation(.easeInOut(duration: 0.25), value: centeredCarID)
        }
        .sheet(isPresented: $showAbout, onDismiss: {
            if showOnboardingAfterAbout {
                showOnboardingAfterAbout = false
                showOnboarding = true
            }
        }) {
            AboutView(app: .nycParking) {
                AboutRow(title: "How it works", systemImage: "questionmark.circle") {
                    showOnboardingAfterAbout = true
                    showAbout = false
                }
            }
            .presentationDetents([.large])
            .presentationCornerRadius(22)
            .presentationBackground(.regularMaterial)
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showDayParkingStart) {
            DayParkingStartSheet(trip: dayParkingTrip)
                .presentationDetents([.height(360)])
                .presentationCornerRadius(22)
                .presentationBackground(.regularMaterial)
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showHolidaySheet) {
            HolidaySheet(holidays: holidayService.holidays)
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(22)
                .presentationBackground(.regularMaterial)
                .presentationDragIndicator(.hidden)
        }
        .sheet(item: $selectedSegment, onDismiss: requestReviewAfterParking) { segment in
            detailSheet(for: segment, spot: spot(on: segment))
        }
        .sheet(item: $parkPrompt, onDismiss: requestReviewAfterParking) { prompt in
            // Its side can change while it's up.
            let current = parkPrompt ?? prompt
            detailSheet(for: current.spot.segment, spot: current.spot,
                        prompt: Binding(get: { parkPrompt ?? prompt },
                                        set: { if parkPrompt != nil { parkPrompt = $0 } }))
        }
        .onChange(of: selectedSegment != nil) { _, choosing in locationManager.isPrecise = choosing }
        .onAppear {
            if let top = Self.currentWindowSafeAreaTop() { windowSafeAreaTop = top }
            // 1.5's Meters view, and its "day parking" countdown colors, are
            // the Day parking view now.
            let defaults = UserDefaults.standard
            if defaults.string(forKey: MapDisplayMode.storageKey) == "meters"
                || defaults.string(forKey: "countdownScale") == "dayParking" {
                displayMode = .dayParking
            }
            defaults.removeObject(forKey: "countdownScale")
            if hasCompletedOnboarding || isStagingScreenshot {
                locationManager.requestPermission()
                if !isStagingScreenshot { showWhatsNewIfNeeded() }
            } else {
                // Onboarding asks for permissions in context.
                showOnboarding = true
            }
            showParkedCarFromNotification()
        }
        .onChange(of: notificationRouter.showsParkedCar) { showParkedCarFromNotification() }
        .onChange(of: garage.parkedCars.map(\.id)) { _, ids in
            if let id = centeredCarID, !ids.contains(id) { centeredCarID = nil }
        }
        .sheet(item: $shownCar) { item in
            if let car = garage[item.id], let record = car.parked {
                ParkedCarSheet(
                    car: car,
                    record: record,
                    showsName: garage.hasSeveralCars,
                    nextMove: record.nextMove(after: AppClock.now, holidays: holidayService.holidays),
                    holidays: holidayService.holidays,
                    onDirections: { openDirectionsToCar(car.id) },
                    onUnpark: { unpark(car.id) }
                )
                .presentationCornerRadius(22)
                .presentationBackground(.regularMaterial)
                .presentationDragIndicator(.hidden)
            }
        }
        .sheet(isPresented: $showCarsSheet, onDismiss: {
            if let id = carPickedFromList {
                carPickedFromList = nil
                shownCar = CarSheetItem(id: id)
            }
        }) {
            CarsSheet(garage: garage,
                      holidays: holidayService.holidays,
                      onSelect: { id in
                          if let record = garage[id]?.parked {
                              centeredCarID = id
                              mapController.setRegion(center: record.carCoordinate, meters: 600)
                              carPickedFromList = id
                          }
                      },
                      onDirections: openDirectionsToCar,
                      onRemove: { id in
                          notificationService.cancelPendingNotifications(for: id)
                          garage.remove(id)
                          rescheduleAllNotifications()
                      },
                      onRenamed: rescheduleAllNotifications)
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(22)
                .presentationBackground(.regularMaterial)
        }
        .onChange(of: locationManager.location) { _, newLocation in
            guard let loc = newLocation else { return }
            driveDetector.ingest(loc)
            follow(loc)
        }
        // A fix can come before the data that says whether it's in NYC.
        .onChange(of: dataService.index != nil) {
            if let loc = locationManager.location { follow(loc) }
        }
        // With location off, show the city, as from outside it. Turning it
        // back on still goes to the first fix.
        .onChange(of: locationManager.authorizationStatus) { _, status in
            if (status == .denied || status == .restricted) && !hasSnappedToUserLocation {
                mapController.setRegion(MapController.cityRegion)
            }
        }
        .task(id: mapRefreshID) {
            // Countdowns shift at midnight and as restrictions end, so a few
            // minutes' staleness is fine; meters flip on the hour, and a day
            // parking stay starting now slides along with the clock, so check
            // each minute. Unchanged results don't redraw the map.
            guard displayMode != .days, scenePhase == .active else { return }
            while !Task.isCancelled {
                let holidays = holidayService.holidays
                switch displayMode {
                case .countdown:
                    dataService.refreshCountdown(calendar: CountdownCalendar(holidays: holidays))
                case .dayParking:
                    // A picked start that's come and gone means now.
                    if let start = dayParkingStart, start <= AppClock.now { dayParkingStart = nil }
                    let trip = dayParkingTrip.wrappedValue
                    dataService.refreshDayParking(minutes: trip.minutes, calendar: trip.calendar(holidays: holidays))
                case .days:
                    break
                }
                try? await Task.sleep(for: .seconds(displayMode == .countdown ? 300 : 60))
            }
        }
        #if DEBUG
        .task { await applyScreenshotScene() }
        #endif
        .task(id: doubleParkCheckID) {
            while !Task.isCancelled {
                offerDoubleParkReminderIfNeeded()
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .alert(doubleParkOffer.map(doubleParkOfferTitle) ?? "",
               isPresented: Binding(get: { doubleParkOffer != nil }, set: { if !$0 { doubleParkOffer = nil } }),
               presenting: doubleParkOffer) { offer in
            Button(NotificationService.reparkUsesAlarm ? "Set Alarm" : "Remind Me") {
                guard let street = garage[offer.carID]?.parked?.street else { return }
                Task { @MainActor in
                    if await NotificationService.scheduleRepark(for: offer.carID, cleaningEnds: offer.end,
                                                                leadMinutes: reparkLeadMinutes, street: street) {
                        ReviewPrompter.shared.recordSignificantEvent()
                    }
                }
            }
            Button("Not Now", role: .cancel) { }
        } message: { offer in
            Text(doubleParkOfferMessage(offer))
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            phase == .active && !showOnboarding ? driveDetector.start() : driveDetector.stop()
            if phase == .active {
                Task { await NotificationService.restoreReparkAlarmsIfNeeded() }
                holidayService.refreshIfStale()
            }
        }
        .fullScreenCover(isPresented: $showOnboarding) {
            OnboardingView(locationManager: locationManager, driveDetector: driveDetector,
                           index: dataService.index, holidays: holidayService.holidays) {
                hasCompletedOnboarding = true
                // A new install learns it all from onboarding.
                lastWhatsNewVersion = WhatsNew.currentVersion ?? ""
                showOnboarding = false
                // The map needs location; ask now if it was skipped.
                if locationManager.authorizationStatus == .notDetermined {
                    locationManager.requestPermission()
                }
                if scenePhase == .active { driveDetector.start() }
            }
        }
        .fullScreenCover(item: $whatsNew) { whatsNew in
            WhatsNewView(whatsNew: whatsNew) { self.whatsNew = nil }
        }
        // Still in drive mode when the car's parked: ask from there.
        .onChange(of: driveDetector.hasParked) { _, parked in
            if parked, isDrivingMode { askToPark(endedByHand: false) }
        }
        .task(id: isDrivingMode) {
            // Fixes can stop coming once the car does.
            while isDrivingMode, !Task.isCancelled {
                driveDetector.evaluate()
                try? await Task.sleep(for: .seconds(5))
            }
        }
        .onChange(of: driveDetector.isLikelyDriving) { _, driving in
            if driving { ReviewPrompter.shared.cancelPendingRequest() }
            if driving, !isDrivingMode, !isOutsideCoverage, Date() >= drivePromptSnoozedUntil {
                showDrivePrompt = true
            } else if !driving {
                showDrivePrompt = false
            }
        }
        .onChange(of: isDrivingMode) { _, driving in
            if driving {
                showDrivePrompt = false
                ReviewPrompter.shared.cancelPendingRequest()
                locationManager.startNavigationMode()
                driveStartedAt = Date()
                driveShowedStreet = false
            } else {
                locationManager.stopNavigationMode()
                // You turned it off, so don't offer it again (and start it on its
                // own) while you're still on the road.
                drivePromptSnoozedUntil = Date().addingTimeInterval(30 * 60)
                // Only once it showed you a street, and not a quick on-and-off.
                if driveShowedStreet, let start = driveStartedAt, Date().timeIntervalSince(start) >= 60 {
                    ReviewPrompter.shared.recordSignificantEvent()
                }
                driveStartedAt = nil
                driveShowedStreet = false
            }
        }
        } // ZStack
        .ignoresSafeArea()
    }

    #if DEBUG
    /// Stages an App Store screenshot scene (see `ScreenshotScene`).
    private func applyScreenshotScene() async {
        guard let scene = ScreenshotScene.current else { return }
        hasSnappedToUserLocation = true   // keep the first location fix from moving the camera
        isFollowingUser = false
        displayMode = scene.mode
        showsHolidayBanner = scene.showsHolidayBanner
        try? await Task.sleep(for: .milliseconds(300))
        mapController.setRegion(MKCoordinateRegion(center: scene.center,
                                                   latitudinalMeters: scene.spanMeters.lat,
                                                   longitudinalMeters: scene.spanMeters.lon),
                                animated: false)
        mapController.setCamera(center: scene.center, heading: scene.heading, animated: false)

        while dataService.index == nil { try? await Task.sleep(for: .milliseconds(100)) }
        let segments = dataService.index?.segments ?? []
        let parked = { (id: String?) in
            id.flatMap { id in segments.first { $0.id == id } }
                .map { ParkedCarRecord(segment: $0, offsetMeters: scene.parkedOffsetMeters) }
        }
        garage.cars = scene.cars?.map { Car(name: $0.name, parked: parked($0.segmentID)) }
            ?? [Car(name: Car.defaultName, parked: parked(scene.parkedSegmentID))]
        try? await Task.sleep(for: .milliseconds(500))
        selectedSegment = scene.selectedSegmentID.flatMap { id in segments.first { $0.id == id } }
        showHolidaySheet = scene.showsHolidays
        if scene.startsDriving && !isDrivingMode { toggleDriving() }
        // `-showsDrivePrompt YES` at launch, for any scene.
        if UserDefaults.standard.bool(forKey: "showsDrivePrompt") && !isDrivingMode { showDrivePrompt = true }
    }
    #endif

    // MARK: - Location & drive mode

    /// Centers on the user and follows them (keeping course-up in drive mode).
    private func centerOnUser() {
        if isDrivingMode {
            mapController.recenterDrive()
            return
        }
        guard let loc = locationManager.location else {
            isFollowingUser = true
            mapController.followUser()
            return
        }
        // Outside NYC it goes there once, without following onto an empty map.
        isFollowingUser = dataService.index?.covers(loc.coordinate) ?? true
        mapController.setRegion(center: loc.coordinate, meters: 300)
    }

    /// The first fix in NYC moves the map there, and then it follows. Outside
    /// the area the data covers, the map pulls back to show the city, and
    /// following stops on driving out of it. Waits for the data to know which.
    private func follow(_ loc: CLLocation) {
        guard let index = dataService.index else { return }
        let isCovered = index.covers(loc.coordinate)
        if !hasSnappedToUserLocation {
            hasSnappedToUserLocation = true
            guard isCovered else {
                mapController.setRegion(MapController.cityRegion)
                return
            }
            isFollowingUser = true
            mapController.setRegion(center: loc.coordinate, meters: 600)
        } else if isFollowingUser && !isDrivingMode && selectedSegment == nil && parkPrompt == nil {
            // Normal follow: re-center, keep current zoom and heading.
            // (Drive mode's camera follows the car itself, every frame.)
            if isCovered {
                mapController.setCenter(loc.coordinate)
            } else {
                isFollowingUser = false
            }
        }
    }

    /// You're somewhere the parking data doesn't reach.
    private var isOutsideCoverage: Bool {
        guard let index = dataService.index, let loc = locationManager.location else { return false }
        return !index.covers(loc.coordinate)
    }

    /// Drive mode: a 3D camera that follows the car, with the parking rules for
    /// each side of the street you're on.
    /// Turned off by hand, it asks whether you're parking there.
    private func toggleDriving(asksToPark: Bool = true) {
        if isDrivingMode {
            // Before drive mode's match is gone: it knows the street.
            let asking = asksToPark && askToPark(endedByHand: true)
            isDrivingMode = false
            driveMatch = nil
            if asking, let spot = parkPrompt?.spot {
                // Close in, with the spot above the sheet.
                mapController.endDrive(center: MapController.above(spot.coordinate, distance: 350), distance: 350)
            } else {
                mapController.endDrive(center: locationManager.location?.coordinate)
            }
        } else {
            isDrivingMode = true
            isFollowingUser = true
            isDriveFollowing = true
        }
    }

    /// By a curb at the end of a drive: asks whether to park there, saying what
    /// applies at that very spot. On its own, once for each stop after driving.
    /// Turning drive mode off always asks, even after a "Not Now" at the same
    /// stop, but not while the car's still going, as when a passenger does it.
    @discardableResult
    private func askToPark(endedByHand: Bool) -> Bool {
        guard let index = dataService.index, let current = locationManager.location,
              // Rolling to a stop counts as stopped when you say the drive's over. An old fix's
              // speed says nothing about now (no signal, or none needed since it stopped).
              current.speed < (endedByHand ? 4 : 2.5) || Date().timeIntervalSince(current.timestamp) > 5,
              let started = driveStartedAt else { return false }
        let moved = driveDetector.lastMovingAt.flatMap { $0 > started ? $0 : nil }
        guard endedByHand || moved.map({ moved in parkAskedAt.map { $0 < moved } ?? true }) ?? false,
              parkPrompt == nil, selectedSegment == nil, shownCar == nil, !showCarsSheet, !showHolidaySheet,
              !showAbout, !showDayParkingStart, !showOnboarding, whatsNew == nil, doubleParkOffer == nil
        else { return false }
        // Where the car stopped, if you've walked off since; not where it was
        // before the app spent a while in the background.
        let stopped = driveDetector.carLocation.flatMap { $0.distance(from: current) < 150 ? $0 : nil } ?? current
        guard (0...CurbSpot.maxAccuracy).contains(stopped.horizontalAccuracy),
              let found = CurbSpot.sides(near: stopped.coordinate, drivenBlock: driveMatch, index: index,
                                         hydrants: dataService.hydrants) else { return false }
        // Drive mode turned on and off beside your parked car: it's parked already.
        if moved == nil, garage.parkedCars.contains(where: { car in
            found.spots.contains { $0.segment.id == car.parked?.segmentID
                && abs($0.offsetMeters - (car.parked?.offsetMeters ?? 0)) < 15 }
        }) { return false }
        let sides = found.spots.map { spot -> ParkPrompt.Side in
            let side = spot.segment.sideText
            let hand = spot.segment.id == driveMatch?.left?.id ? "Left"
                : spot.segment.id == driveMatch?.right?.id ? "Right" : nil
            return .init(spot: spot, label: hand.map { side.isEmpty ? $0 : "\($0) · \(side)" } ?? side)
        }
        // Laid out as they are through the windshield.
        let likelyID = found.spots[found.likely].segment.id
        let ordered = sides.sorted { a, _ in a.spot.segment.id == driveMatch?.left?.id }
        parkAskedAt = Date()
        parkPrompt = ParkPrompt(sides: ordered,
                                selected: ordered.firstIndex { $0.spot.segment.id == likelyID } ?? 0)
        return true
    }

    /// Shows what's new, once, to someone who updated to a version that has
    /// something to show. Marked as seen as soon as it's up, so it never
    /// comes back, however it's closed.
    private func showWhatsNewIfNeeded() {
        guard let current = WhatsNew.current, current.version != lastWhatsNewVersion else { return }
        lastWhatsNewVersion = current.version
        whatsNew = current
    }

    private var isStagingScreenshot: Bool {
        #if DEBUG
        return ScreenshotScene.isActive
        #else
        return false
        #endif
    }

    private func snoozeDrivePrompt() {
        showDrivePrompt = false
        drivePromptSnoozedUntil = Date().addingTimeInterval(30 * 60)
    }

    /// Restarts the map refresh loop whenever its inputs change.
    private var mapRefreshID: String {
        let trip = displayMode == .dayParking
            ? "|\(dayParkingStart?.timeIntervalSince1970 ?? 0)|\(dayParkingMinutes)" : ""
        return "\(displayMode.rawValue)|\(dataService.index != nil)|\(holidayService.holidays.count)|\(scenePhase == .active)"
            + trip
    }

    private var dayParkingTrip: Binding<DayParkingTrip> {
        Binding(get: { DayParkingTrip(start: dayParkingStart, minutes: dayParkingMinutes) },
                set: { dayParkingStart = $0.start; dayParkingMinutes = $0.minutes })
    }

    // MARK: - Double parking

    /// Restarts the check when the app comes forward or a car moves.
    private var doubleParkCheckID: String {
        let spots = garage.parkedCars.map { "\($0.id)@\($0.parked?.segmentID ?? "")" }.joined(separator: ",")
        return "\(scenePhase == .active)|\(spots)|\(holidayService.holidays.count)"
    }

    /// From half an hour before street cleaning on a parked car's block until
    /// it ends, asks once whether to set the repark alarm, unless it's set
    /// already. Waits for any sheet to close.
    private func offerDoubleParkReminderIfNeeded() {
        guard scenePhase == .active, !isStagingScreenshot, !showOnboarding, whatsNew == nil,
              selectedSegment == nil, parkPrompt == nil, shownCar == nil, !showCarsSheet, !showHolidaySheet, !showAbout,
              doubleParkOffer == nil else { return }
        let now = AppClock.now
        for car in garage.parkedCars {
            guard let cleaning = car.parked?.cleaning(around: now, holidays: holidayService.holidays),
                  DoubleParking.isOffered(for: cleaning, at: now),
                  DoubleParking.reminderDate(cleaningEnds: cleaning.end, leadMinutes: reparkLeadMinutes) > Date(),
                  !DoubleParking.isReminderSet(car.reparkCleaningEnds, forCleaningEnding: cleaning.end),
                  !DoubleParking.isReminderSet(car.reparkOfferedCleaningEnds, forCleaningEnding: cleaning.end)
            else { continue }
            garage.update(car.id) { $0.reparkOfferedCleaningEnds = cleaning.end.timeIntervalSince1970 }
            ReviewPrompter.shared.cancelPendingRequest()
            doubleParkOffer = DoubleParkOffer(carID: car.id, start: cleaning.start, end: cleaning.end)
            return
        }
    }

    /// "Street cleaning at 8:30 AM", or "…until 10:00 AM" once it's started.
    private func doubleParkOfferTitle(_ offer: DoubleParkOffer) -> String {
        AppClock.now < offer.start
            ? "Street cleaning at \(offer.start.formatted(.newYorkTime))"
            : "Street cleaning until \(offer.end.formatted(.newYorkTime))"
    }

    /// "Double-parked on 81 Street? …", or "Civic double-parked on…" with several cars.
    private func doubleParkOfferMessage(_ offer: DoubleParkOffer) -> String {
        let at = DoubleParking.reminderDate(cleaningEnds: offer.end, leadMinutes: reparkLeadMinutes)
        let street = garage[offer.carID]?.parked?.street.localizedCapitalized ?? "your street"
        let what = NotificationService.reparkUsesAlarm ? "An alarm can ring" : "You can be reminded"
        let who = garage.label(for: offer.carID).map { "\($0) double-parked" } ?? "Double-parked"
        return "\(who) on \(street)? \(what) at \(at.formatted(.newYorkTime)), "
            + "\(reparkLeadMinutes) minutes before cleaning ends, so you can move back to the curb."
    }

    // MARK: - Move car banner

    /// Tapping a notification about a parked car opens its sheet: the one
    /// it's about, or the only one parked.
    private func showParkedCarFromNotification() {
        guard notificationRouter.showsParkedCar else { return }
        notificationRouter.showsParkedCar = false
        let tapped = notificationRouter.tappedCarID.flatMap { garage[$0] }
        let parked = garage.parkedCars
        if let car = tapped?.parked != nil ? tapped : parked.count == 1 ? parked.first : nil {
            shownCar = CarSheetItem(id: car.id)
        } else if !parked.isEmpty {
            showCarsSheet = true
        }
    }

    // MARK: - Parking

    /// A block's sheet: its rules, and those right where you are on it.
    private func detailSheet(for segment: ParkingSegment, spot: CurbSpot?,
                             prompt: Binding<ParkPrompt>? = nil) -> some View {
        ParkingDetailSheet(
            segment: segment,
            spot: spot,
            prompt: prompt,
            holidays: holidayService.holidays,
            sourceDates: dataService.sourceDates,
            cars: garage.cars,
            dayParkingTrip: displayMode == .dayParking ? dayParkingTrip.wrappedValue : nil,
            onPark: { carID, isCommercialVehicle in
                park(carID: carID, at: segment, spot: spot, isCommercialVehicle: isCommercialVehicle)
                // Parked from drive mode: the drive is over.
                if isDrivingMode { toggleDriving(asksToPark: false) }
            },
            onUnpark: unpark,
            onAddCar: { name, firstCarName in
                // The second car names the first too, and its reminders now say which.
                if garage.cars.count == 1, let first = garage.cars.first {
                    garage.rename(first.id, to: firstCarName)
                }
                let id = garage.add(named: name).id
                rescheduleAllNotifications()
                return id
            }
        )
        .presentationCornerRadius(22)
        .presentationBackground(.regularMaterial)
        .presentationDragIndicator(.hidden)
    }

    /// Where on `segment`'s curb you are, if you're at it, from a good recent fix.
    private func spot(on segment: ParkingSegment) -> CurbSpot? {
        guard let loc = locationManager.location, (0...CurbSpot.maxAccuracy).contains(loc.horizontalAccuracy),
              Date().timeIntervalSince(loc.timestamp) < 60 else { return nil }
        return CurbSpot(segment: segment, near: loc.coordinate, hydrants: dataService.hydrants)
    }

    /// A car dragged along its block: it's under the rules of its new spot,
    /// and its reminders follow.
    private func moveCar(_ id: UUID, to offset: Double) {
        guard let record = garage[id]?.parked else { return }
        guard let segment = dataService.index?.segment(id: record.segmentID) else {
            garage.update(id) { $0.parked?.offsetMeters = offset }
            return
        }
        let along = CurbLine(segment.curve).nearest(to: record.coordinate(atOffset: offset)).along
        let spot = CurbSpot(segment: segment, along: along, hydrants: dataService.hydrants)
        garage.update(id) {
            $0.parked = ParkedCarRecord(segment: segment, offsetMeters: spot.offsetMeters, moveWindows: spot.moveWindows,
                                        isCommercialVehicle: record.isCommercialVehicle, parkedAt: record.parkedAt)
        }
        scheduleNotifications(for: id)
    }

    /// Parks a car at `segment`: nil for the only car, made on the first park.
    /// At `spot`, when you're there; otherwise somewhere clear on the block,
    /// to be dragged into place.
    private func park(carID: UUID?, at segment: ParkingSegment, spot: CurbSpot?, isCommercialVehicle: Bool?) {
        let id = carID ?? garage.cars.first?.id ?? garage.add(named: Car.defaultName).id
        // A new spot: the old one's reminders, and any repark alarm, are done.
        notificationService.cancelPendingNotifications(for: id)
        // Beside any other car parked on this block, rather than on top of it.
        let taken = garage.parkedCars.filter { $0.id != id && $0.parked?.segmentID == segment.id }
            .compactMap { $0.parked?.offsetMeters }
        let free = [20.0, -20, 40, -40, 60, -60]
            .filter { o in abs(o) <= segment.halfBlockLengthMeters && !taken.contains { abs($0 - o) < 10 } }
        let clear = free.first {
            CurbSpot(segment: segment, along: segment.halfBlockLengthMeters + $0, hydrants: dataService.hydrants).here.isEmpty
        }
        let record = ParkedCarRecord(segment: segment, offsetMeters: spot?.offsetMeters ?? clear ?? free.first ?? 20,
                                     moveWindows: spot?.moveWindows, isCommercialVehicle: isCommercialVehicle)
        garage.update(id) {
            $0.parked = record
            $0.reparkOfferedCleaningEnds = nil
        }
        scheduleNotifications(for: id)
        ReviewPrompter.shared.recordSignificantEvent()
        justParkedCarID = id
    }

    /// Back on the map after parking: if the car's legally parked, with no
    /// rule in effect and no cleaning about to start, and you're not driving,
    /// maybe ask for a review.
    private func requestReviewAfterParking() {
        guard let id = justParkedCarID else { return }
        justParkedCarID = nil
        guard !isStagingScreenshot, !isDrivingMode, !showDrivePrompt, !driveDetector.isLikelyDriving,
              let record = garage[id]?.parked else { return }
        let now = AppClock.now, holidays = holidayService.holidays
        guard record.restrictionInEffect(at: now, holidays: holidays) == nil else { return }
        if let cleaning = record.cleaning(around: now, holidays: holidays),
           DoubleParking.isOffered(for: cleaning, at: now) { return }
        ReviewPrompter.shared.requestReviewIfAppropriate()
    }

    private func unpark(_ id: UUID) {
        notificationService.cancelPendingNotifications(for: id)
        withAnimation(.easeInOut(duration: 0.3)) {
            garage.update(id) { $0.parked = nil }
        }
    }

    /// The parked car's move-by reminders and cleaning notice.
    private func scheduleNotifications(for id: UUID) {
        guard let record = garage[id]?.parked else { return }
        let now = AppClock.now, holidays = holidayService.holidays
        let deadline = record.nextMove(after: now, holidays: holidays)
        let cleaning = record.cleaning(around: now, holidays: holidays)
        guard deadline != nil || cleaning != nil else {
            // Moved out of the only rule it was under.
            notificationService.cancelMoveNotifications(for: id)
            return
        }
        Task {
            await notificationService.scheduleNotifications(for: id, deadline: deadline, cleaning: cleaning,
                                                            street: record.street)
        }
    }

    /// Reminders name their car once there's more than one, so they're
    /// scheduled again when cars are added, renamed or removed.
    private func rescheduleAllNotifications() {
        for car in garage.parkedCars { scheduleNotifications(for: car.id) }
    }

    private func openDirectionsToCar(_ id: UUID) {
        guard let car = garage[id], let record = car.parked else { return }
        let coord = record.carCoordinate
        let placemark = MKPlacemark(coordinate: coord)
        let mapItem = MKMapItem(placemark: placemark)
        mapItem.name = garage.hasSeveralCars ? car.name : "My Car"
        mapItem.openInMaps(launchOptions: [
            MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeWalking
        ])
    }

    private var dotLegend: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(ParkingDay.allCases) { day in
                HStack(spacing: 7) {
                    Circle()
                        .fill(day.color)
                        .frame(width: 9, height: 9)
                    Text(day.short)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 20)
        .padding(.bottom, 20)
        .glassCapsule()
    }

    @Environment(\.colorScheme) private var colorScheme

    private var glassIconColor: Color { colorScheme == .dark ? .white : .accentColor }

    private var countdownLegend: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Days until move")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.secondary)
            HStack(spacing: 3) {
                ForEach(MoveUrgency.allCases, id: \.self) { urgency in
                    legendSwatch(urgency.color, label: urgency.legendLabel)
                }
                // Metered curbs: meter blue, with the countdown on their pills.
                legendSwatch(Color(uiColor: StripeBuilder.meteredCurbColor), label: "P")
                    .padding(.leading, 6)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .glassRoundedRect()
        .accessibilityElement(children: .combine)
    }

    private func legendSwatch(_ color: Color, label: String) -> some View {
        VStack(spacing: 3) {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(color)
                .frame(width: 16, height: 8)
            Text(label)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .foregroundStyle(Color.primary)
                .fixedSize()
        }
    }

    private var compassNeedle: some View {
        ZStack {
            Capsule().fill(.primary.opacity(0.55)).frame(width: 4, height: 9).offset(y: 5)
            Capsule().fill(Color.red).frame(width: 4, height: 9).offset(y: -5)
            Circle().fill(.primary.opacity(0.8)).frame(width: 4, height: 4)
        }
    }
}

// MARK: - Glass Circle Helper (loading spinner only)

private extension View {
    @ViewBuilder
    func glassCircle() -> some View {
        if #available(iOS 26, *) {
            glassEffect(in: Circle())
        } else {
            background(.ultraThinMaterial, in: Circle())
                .shadow(color: .black.opacity(0.15), radius: 4, x: 0, y: 2)
        }
    }

    @ViewBuilder
    func glassRoundedRect() -> some View {
        if #available(iOS 26, *) {
            glassEffect(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        } else {
            background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
    }

    @ViewBuilder
    func glassCapsule() -> some View {
        if #available(iOS 26, *) {
            glassEffect(in: Capsule())
        } else {
            background(.ultraThinMaterial, in: Capsule())
        }
    }
}

// MARK: - Banners

/// The move-by and upcoming-holiday banners. A separate view so its inputs are
/// compared on every update (state read inside the TimelineView closure would
/// otherwise go stale until the next tick); the timeline re-evaluates each
/// minute so urgency and wording stay current.
private struct TopBanners: View {
    let cars: [Car]
    /// Several cars: each banner says which car.
    let showsNames: Bool
    let holidays: [NamedHoliday]
    let showsHolidayBanner: Bool
    let reparkLeadMinutes: Int
    let onMoveTap: (UUID) -> Void
    let onHolidayTap: () -> Void

    /// What one parked car's banner says.
    private enum CarBanner: Equatable {
        case repark(CleaningTime)
        case moveNow(MoveCountdown)
        case move(MoveDeadline)
    }

    var body: some View {
        TimelineView(.everyMinute) { _ in
            let now = AppClock.now
            let banners = carBanners(at: now)
            let holiday = showsHolidayBanner ? upcomingHoliday(from: now) : nil
            VStack(spacing: 8) {
                ForEach(banners, id: \.car.id) { item in
                    carBanner(item.banner, name: showsNames ? item.car.name : nil, now: now)
                        .onTapGesture { onMoveTap(item.car.id) }
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if let holiday {
                    holidayBanner(holiday.holiday, daysAway: holiday.days)
                        .onTapGesture(perform: onHolidayTap)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .animation(.easeInOut(duration: 0.3), value: banners.map(\.banner))
            .animation(.easeInOut(duration: 0.3), value: holiday?.holiday.id)
            .animation(.easeInOut(duration: 0.3), value: banners.map { item -> MoveBannerStage? in
                if case .move(let move) = item.banner { return MoveBannerStage(deadline: move.date, now: now) }
                return nil
            })
        }
    }

    /// The most urgent car's banner, and any other car's that's urgent too
    /// (tinted), so a second car's deadline isn't hidden behind the first's.
    private func carBanners(at now: Date) -> [(car: Car, banner: CarBanner)] {
        let all = cars.compactMap { car in banner(for: car, at: now).map { (car: car, banner: $0) } }
            .sorted { urgency($0.banner, now) < urgency($1.banner, now) }
        guard let first = all.first else { return [] }
        return [first] + all.dropFirst().filter { isUrgent($0.banner, now) }
    }

    private func banner(for car: Car, at now: Date) -> CarBanner? {
        guard let record = car.parked else { return nil }
        // A rule in effect right now (parked anyway, or it started while
        // parked) comes before the next deadline.
        if let inEffect = record.restrictionInEffect(at: now, holidays: holidays) {
            // Double-parked through cleaning with a repark reminder set.
            if inEffect.kind == .cleaning, let cleaning = record.cleaning(around: now, holidays: holidays),
               DoubleParking.isReminderSet(car.reparkCleaningEnds, forCleaningEnding: cleaning.end) {
                return .repark(cleaning)
            }
            return .moveNow(inEffect)
        }
        return record.nextMove(after: now, holidays: holidays).map { .move($0) }
    }

    /// Sooner first: a rule in effect now, then reparking, then deadlines by date.
    private func urgency(_ banner: CarBanner, _ now: Date) -> Date {
        switch banner {
        case .moveNow:           return .distantPast
        case .repark(let c):     return DoubleParking.reminderDate(cleaningEnds: c.end, leadMinutes: reparkLeadMinutes)
        case .move(let move):    return move.date
        }
    }

    private func isUrgent(_ banner: CarBanner, _ now: Date) -> Bool {
        switch banner {
        case .moveNow, .repark:  return true
        case .move(let move):    return MoveBannerStage(deadline: move.date, now: now).tint != nil
        }
    }

    @ViewBuilder
    private func carBanner(_ banner: CarBanner, name: String?, now: Date) -> some View {
        switch banner {
        case .repark(let cleaning): reparkBanner(cleaning, name: name, now: now)
        case .moveNow(let rule):    moveNowBanner(rule, name: name)
        case .move(let move):       moveCarBanner(for: move, name: name, now: now)
        }
    }

    /// "Civic · Move by 8:30 AM tomorrow" with several cars.
    private func named(_ text: String, _ name: String?) -> String {
        name.map { "\($0) · \(text)" } ?? text
    }

    /// "Move now · No standing until 7 PM", in the countdown's red.
    private func moveNowBanner(_ rule: MoveCountdown, name: String?) -> some View {
        Label(named("Move now · \(rule.inEffectText)", name), systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 14, weight: .semibold, design: .rounded))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .modifier(BannerBackground(tint: MoveUrgency(days: 0)))
    }

    /// "Double-parked · repark at 10:10 AM", then red once it's time:
    /// "Repark now · cleaning ends 10:30 AM".
    private func reparkBanner(_ cleaning: CleaningTime, name: String?, now: Date) -> some View {
        let at = DoubleParking.reminderDate(cleaningEnds: cleaning.end, leadMinutes: reparkLeadMinutes)
        let isTime = at <= now
        let text = isTime
            ? "Repark now · cleaning ends \(cleaning.end.formatted(.newYorkTime))"
            : "Double-parked · repark at \(at.formatted(.newYorkTime))"
        return Label(named(text, name), systemImage: isTime ? "car.fill" : "car.2.fill")
            .font(.system(size: 14, weight: .semibold, design: .rounded))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .modifier(BannerBackground(tint: isTime ? MoveUrgency(days: 0) : nil))
    }

    /// Yellow from the day before the move, red within the final hour.
    /// "Move by 8:30 AM tomorrow"; "Pay or move by …" when it's the meter.
    private func moveCarBanner(for move: MoveDeadline, name: String?, now: Date) -> some View {
        let date = move.date
        let stage = MoveBannerStage(deadline: date, now: now)
        let time = date.formatted(.newYorkTime)
        let text: String
        switch stage {
        case .imminent:
            let minutes = max(1, Int((date.timeIntervalSince(now) / 60).rounded(.up)))
            text = "\(move.kind.isMeter ? "Pay or move" : "Move") in \(minutes) min · \(time)"
        case .dayBefore where Calendar.newYork.isDate(date, inSameDayAs: now):
            text = "\(move.verb) \(time) today"
        case .dayBefore:
            text = "\(move.verb) \(time) tomorrow"
        case .normal:
            let df = DateFormatter.newYork("h:mm a, EEE MMM d")
            text = "\(move.verb) \(df.string(from: date))"
        }
        let icon = stage == .imminent ? "clock.badge.exclamationmark.fill" : "calendar.badge.clock"
        return Label(named(text, name), systemImage: icon)
            .font(.system(size: 14, weight: .semibold, design: .rounded))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .modifier(BannerBackground(tint: stage.tint))
    }

    /// An ASP holiday within two weeks means a skipped cleaning day.
    private func upcomingHoliday(from now: Date) -> (holiday: NamedHoliday, days: Int)? {
        let cal = Calendar.newYork
        let today = cal.startOfDay(for: now)
        return holidays
            .compactMap { holiday -> (holiday: NamedHoliday, days: Int)? in
                guard let days = cal.dateComponents([.day], from: today,
                                                    to: cal.startOfDay(for: holiday.date)).day,
                      (0...14).contains(days) else { return nil }
                return (holiday, days)
            }
            .min { $0.days < $1.days }
    }

    private func holidayBanner(_ holiday: NamedHoliday, daysAway: Int) -> some View {
        let when: String
        switch daysAway {
        case 0:  when = "today"
        case 1:  when = "tomorrow"
        default: when = holiday.date.formatted(.newYorkDateTime.weekday(.abbreviated).month(.abbreviated).day())
        }
        return Label {
            Text("No ASP \(when) · \(holiday.name)")
        } icon: {
            Image(systemName: "calendar.badge.checkmark")
                .foregroundStyle(MoveUrgency(days: MoveUrgency.maxLevel).color)
        }
        .font(.system(size: 14, weight: .semibold, design: .rounded))
        .lineLimit(1)
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .modifier(BannerBackground(tint: nil))
    }
}

/// Outside NYC: says the rules cover the five boroughs, rather than leave an
/// empty map unexplained. "Show NYC" goes back while the map's elsewhere.
/// It stays while you're outside NYC, so the way back is always there.
private struct CoverageBanner: View {
    let onShowNYC: (() -> Void)?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "map")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.blue)
            Text("Parking rules cover the five boroughs.")
                .font(.system(size: 14, weight: .semibold, design: .rounded))
                .lineLimit(2)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 4)
            if let onShowNYC {
                Button(action: onShowNYC) {
                    Text("Show NYC")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .background(Color.blue, in: Capsule())
                }
            }
        }
        .frame(minHeight: 44)
        .padding(.leading, 16)
        .padding(.trailing, onShowNYC == nil ? 16 : 6)
        .padding(.vertical, 4)
        .modifier(GlassRoundedBackground())
    }
}

/// Which parked car's sheet is showing.
private struct CarSheetItem: Identifiable {
    let id: UUID
}

/// Street cleaning on a parked car's block, offered a repark alarm.
private struct DoubleParkOffer {
    let carID: UUID
    let start: Date
    let end: Date
}

/// How close the move-by deadline is.
private enum MoveBannerStage: Equatable {
    case normal     // two or more days out
    case dayBefore  // the day before, or the day of (more than an hour away)
    case imminent   // within the hour

    init(deadline: Date, now: Date) {
        let cal = Calendar.newYork
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: now),
                                      to: cal.startOfDay(for: deadline)).day ?? 0
        if deadline.timeIntervalSince(now) <= 3600 {
            self = .imminent
        } else if days <= 1 {
            self = .dayBefore
        } else {
            self = .normal
        }
    }

    /// Matches the countdown map: yellow (3 days) and red (today) steps.
    var tint: MoveUrgency? {
        switch self {
        case .normal:    return nil
        case .dayBefore: return MoveUrgency(days: 3)
        case .imminent:  return MoveUrgency(days: 0)
        }
    }
}

/// Glass capsule, or a solid urgency color with contrasting text.
private struct BannerBackground: ViewModifier {
    let tint: MoveUrgency?

    func body(content: Content) -> some View {
        if let tint {
            content
                .foregroundStyle(tint.textColor)
                .background(tint.color, in: Capsule())
                .shadow(color: tint.color.opacity(0.55), radius: 10, x: 0, y: 2)
        } else if #available(iOS 26, *) {
            content
                .foregroundStyle(.primary)
                .glassEffect(in: Capsule())
        } else {
            content
                .foregroundStyle(.primary)
                .background(.ultraThinMaterial, in: Capsule())
        }
    }
}

// MARK: - Glass Buttons

private struct GlassCircleButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(colorScheme == .dark ? .white : Color.accentColor)
            .frame(width: 52, height: 52)
            .contentShape(Circle())
            .modifier(GlassCircleModifier(isPressed: configuration.isPressed))
            .scaleEffect(configuration.isPressed ? 1.15 : 1.0)
            .animation(.spring(response: 0.3, dampingFraction: 0.65), value: configuration.isPressed)
    }
}

private struct GlassCircleModifier: ViewModifier {
    let isPressed: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.glassEffect(in: Circle())
        } else {
            content
                .background(.ultraThinMaterial, in: Circle())
                .brightness(isPressed ? 0.1 : 0)
                .shadow(color: .black.opacity(0.15), radius: 4, x: 0, y: 2)
        }
    }
}
