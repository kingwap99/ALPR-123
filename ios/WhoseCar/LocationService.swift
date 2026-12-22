// 定位（規格 D-6 + §7.2）：座標離線也要拿到，地址才需要上網。
//
// The record therefore always stores lat/lon when the user allowed location, plus a
// `geocodeState` so the UI can honestly say "座標已存、地址待補" instead of pretending the
// address is there.
import CoreLocation
import Foundation
import Observation
import WhoseCarKit

@MainActor
@Observable
final class LocationService: NSObject, CLLocationManagerDelegate {
    struct Fix: Equatable, Sendable {
        var latitude: Double
        var longitude: Double
        /// Metres; shown in the record detail so a 5 km Wi-Fi fix looks like one.
        var accuracy: Double
        var takenAt: Date
    }

    private(set) var lastFix: Fix?
    private(set) var authorization: CLAuthorizationStatus = .notDetermined
    private(set) var lastError: String?
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        // Addresses are never back-posted to the ALPR server (D-5: no sync at all), so
        // precise location is not needed; 100 m is plenty for "where did I see this car".
        manager.distanceFilter = kCLDistanceFilterNone
    }

    func start() {
        authorization = manager.authorizationStatus
        if authorization == .notDetermined { manager.requestWhenInUseAuthorization() }
    }

    /// Single-shot fix: cheaper than heading/continuous updates for an app that only
    /// stamps events.
    func refresh() {
        guard authorization == .authorizedWhenInUse || authorization == .authorizedAlways else {
            start()
            return
        }
        manager.requestLocation()
    }

    /// Reverse geocode one fix.  Fails fast when offline; the caller leaves the record in
    /// `.pending` so a later pass can finish it (spec §7.2).  Apple throttles geocoding per
    /// app, so concurrent requests are refused instead of queued.
    func address(for fix: Fix) async -> Result<String, GeocodeFailure> {
        guard !isGeocoding else { return .failure(.offline) }
        isGeocoding = true
        defer { isGeocoding = false }
        let location = CLLocation(latitude: fix.latitude, longitude: fix.longitude)
        do {
            let placemarks = try await CLGeocoder().reverseGeocodeLocation(
                location, preferredLocale: Locale(identifier: "zh-Hant"))
            guard let placemark = placemarks.first else { return .failure(.noResult) }
            let parts = [placemark.administrativeArea, placemark.locality, placemark.subLocality,
                         placemark.thoroughfare].compactMap { $0 }
            guard !parts.isEmpty else { return .failure(.noResult) }
            return .success(parts.joined(separator: ""))
        } catch let error as CLError {
            // Apple throttles/rejects geocoding offline; keep the row `.pending` instead of
            // marking it failed, so the next online pass can finish it (spec §7.2).
            // NOTE: `CLError.Code` has no `.cancelled`; the geocode-specific abort is
            // `.geocodeCanceled`, and a task cancellation also surfaces as NSURLError cancelled.
            let ns = error as NSError
            switch error.code {
            case .network, .geocodeCanceled: return .failure(.offline)
            default:
                if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled { return .failure(.offline) }
                return .failure(.other(String(describing: error)))
            }
        } catch {
            return .failure(.other(String(describing: error)))
        }
    }

    private var isGeocoding = false

    enum GeocodeFailure: Error, Equatable {
        case offline, noResult, other(String)
    }

    // Swift 6 requires `nonisolated` here because `CLLocationManagerDelegate` itself is not
    // main-actor isolated (`ConformanceIsolation`). The manager is created on the main actor,
    // so its callbacks are delivered on the main queue; `assumeIsolated` states that instead of
    // re-hopping through a Task on every fix.
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        MainActor.assumeIsolated {
            authorization = status
            if status == .authorizedWhenInUse || status == .authorizedAlways { refresh() }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        let fix = Fix(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude,
                      accuracy: max(0, location.horizontalAccuracy), takenAt: location.timestamp)
        MainActor.assumeIsolated { lastFix = fix }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let text = String(describing: error)
        MainActor.assumeIsolated { lastError = text }
    }

    /// A record's location column set. A struct (not a tuple) so the call site keeps its
    /// field names — an unlabeled tuple literal in a ternary silently drops labels.
    struct Stamp {
        var lat: Double?
        var lon: Double?
        var accuracy: Double?
        var state: GeocodeState

        /// Location disabled by the user (D-6 switch off).
        static let off = Stamp(lat: nil, lon: nil, accuracy: nil, state: .off)
        /// Permission/fix not available yet — distinguishable from `.off` when backfilling.
        static let unavailable = Stamp(lat: nil, lon: nil, accuracy: nil, state: .pending)
    }

    /// Snapshot for a new record, or `.unavailable` when no fix is known yet.
    func stamp() -> Stamp {
        guard let fix = lastFix else { return .unavailable }
        return Stamp(lat: fix.latitude, lon: fix.longitude, accuracy: fix.accuracy, state: .pending)
    }
}
