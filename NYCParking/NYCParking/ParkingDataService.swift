import Foundation
import UIKit

@MainActor
final class ParkingDataService: ObservableObject {
    /// All block faces, indexed. Nil until the bundled database has loaded.
    @Published private(set) var index: SegmentIndex?
    /// The curb each fire hydrant keeps clear, for the map up close. Matched
    /// to the block faces after they load, so they never hold up the launch.
    @Published private(set) var hydrants: HydrantZones?
    /// When NYC last updated the sign and meter data bundled in the app.
    @Published private(set) var sourceDates = DataSourceDates()

    init() {
        removeLegacyCache()
        Task {
            // A second or two at launch: keep going if the app is sent to the
            // background meanwhile, rather than being suspended mid-load.
            loadBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Load block faces") {
                [weak self] in self?.endLoadBackgroundTask()
            }
            defer { endLoadBackgroundTask() }
            let (index, dates) = await Task.detached(priority: .userInitiated) { () -> (SegmentIndex?, DataSourceDates) in
                guard let db = ParkingDatabase() else { return (nil, DataSourceDates()) }
                return (SegmentIndex(segments: db.allSegments()), db.sourceDates)
            }.value
            self.index = index
            self.sourceDates = dates
            print("ParkingDataService: loaded \(index?.segments.count ?? 0) block faces")
            guard let index else { return }
            hydrants = await Task.detached(priority: .utility) { HydrantZones.bundled(for: index) }.value
        }
    }

    private var loadBackgroundTask = UIBackgroundTaskIdentifier.invalid

    private func endLoadBackgroundTask() {
        guard loadBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(loadBackgroundTask)
        loadBackgroundTask = .invalid
    }

    /// Move countdowns for every block face; nil until first computed.
    @Published private(set) var countdown: CountdownSnapshot?
    private var countdownTask: Task<Void, Never>?

    /// Recomputes countdowns off the main thread. Publishes only when some block's
    /// countdown actually changed, so the map doesn't redraw on every refresh.
    func refreshCountdown(calendar: CountdownCalendar) {
        guard let segments = index?.segments else { return }
        countdownTask?.cancel()
        countdownTask = Task {
            let snapshot = await Task.detached(priority: .userInitiated) {
                CountdownSnapshot.compute(for: segments, calendar: calendar)
            }.value
            guard !Task.isCancelled, snapshot.entries != countdown?.entries else { return }
            countdown = snapshot
        }
    }

    /// Day parking verdicts for every block face, for the planned stay; nil
    /// until first computed.
    @Published private(set) var dayParking: DayParkingSnapshot?
    private var dayParkingTask: Task<Void, Never>?

    /// Recomputes day parking verdicts off the main thread, publishing only on change.
    func refreshDayParking(minutes: Int, calendar: CountdownCalendar) {
        guard let segments = index?.segments else { return }
        dayParkingTask?.cancel()
        dayParkingTask = Task {
            let snapshot = await Task.detached(priority: .userInitiated) {
                DayParkingSnapshot.compute(for: segments, minutes: minutes, calendar: calendar)
            }.value
            guard !Task.isCancelled, snapshot.entries != dayParking?.entries else { return }
            dayParking = snapshot
        }
    }

    /// Earlier versions rebuilt a cache database on-device from the raw sign feed,
    /// without street-centerline geometry. It would mask the bundled data, so drop it.
    private func removeLegacyCache() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        for name in ["segments_cache.db", "segments_tmp.db"] {
            try? FileManager.default.removeItem(at: caches.appendingPathComponent(name))
        }
    }
}
