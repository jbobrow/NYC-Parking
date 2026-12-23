import CoreLocation
import Combine

final class LocationManager: NSObject, ObservableObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()

    @Published var location: CLLocation?
    @Published var authorizationStatus: CLAuthorizationStatus = .notDetermined

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = 50
    }

    func requestPermission() {
        manager.requestWhenInUseAuthorization()
    }

    private var isNavigating = false

    /// Every fix rather than one each 50 m, while the exact spot matters:
    /// choosing where along a curb to park.
    var isPrecise = false {
        didSet { if isPrecise != oldValue { updateDistanceFilter() } }
    }

    private func updateDistanceFilter() {
        manager.distanceFilter = isNavigating || isPrecise ? kCLDistanceFilterNone : 50
    }

    func startNavigationMode() {
        isNavigating = true
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        updateDistanceFilter()
        // Tells Core Location this is in-car use, so it tunes fixes for driving.
        manager.activityType = .automotiveNavigation
    }

    func stopNavigationMode() {
        isNavigating = false
        manager.desiredAccuracy = kCLLocationAccuracyBest
        updateDistanceFilter()
        manager.activityType = .other
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationStatus = manager.authorizationStatus
        if authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways {
            manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        location = locations.last
    }
}
