import Foundation
import CoreLocation

/// Thin wrapper around CLLocationManager: keeps the latest coordinate for the engine's
/// 30-second location reports (server `/api/state` + `/api/track` on the dispatch console).
final class LocationReporter: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private let lock = NSLock()
    private var lastLat: Double?
    private var lastLng: Double?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 10
    }

    func start() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            let s = self.manager.authorizationStatus
            if s == .notDetermined {
                self.manager.requestWhenInUseAuthorization()
            } else if s == .authorizedWhenInUse || s == .authorizedAlways {
                self.manager.startUpdatingLocation()
            }
        }
    }

    func stop() {
        DispatchQueue.main.async { [weak self] in
            self?.manager.stopUpdatingLocation()
        }
    }

    /// Latest known position as (latitude, longitude), or nil before the first fix.
    func last() -> (Double, Double)? {
        lock.lock()
        defer { lock.unlock() }
        guard let la = lastLat, let lo = lastLng else { return nil }
        return (la, lo)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let s = manager.authorizationStatus
        if s == .authorizedWhenInUse || s == .authorizedAlways {
            manager.startUpdatingLocation()
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        lock.lock()
        lastLat = loc.coordinate.latitude
        lastLng = loc.coordinate.longitude
        lock.unlock()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Ignore transient location errors; the next fix will update the coordinate.
    }
}
