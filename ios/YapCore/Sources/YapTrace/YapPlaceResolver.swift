import CoreLocation
import CryptoKit
import Foundation

// This file and `YapPlaceAnchor.swift` are the only ones in Trace that may know a position, and only
// in a local: `YapTraceExtensionLeakTests` looks for the words everywhere else. What leaves here is
// a name, or tokens under this iPhone's own key.

/// A visit without where it was: what the place is called, and when.
public struct YapTraceVisit: Equatable, Sendable {
    public enum Name: Equatable, Sendable {
        /// A place the user named, by its id.
        case named(String)
        /// What Apple Maps calls the area.
        case area(String, isCity: Bool)
        case unnamed
    }

    public var name: Name
    /// What to recognise this spot by. For this iPhone alone.
    public var tokens: [String]
    /// Nil when iOS does not know.
    public var arrived: Date?
    /// Nil while it goes on.
    public var left: Date?

    public init(name: Name, tokens: [String], arrived: Date? = nil, left: Date? = nil) {
        self.name = name
        self.tokens = tokens
        self.arrived = arrived
        self.left = left
    }
}

/// Hears of visits from iOS, which works them out by itself and wakes Yap for one. There is no
/// background location mode and no stream of positions. The one time this iPhone is asked where it
/// is, is when somebody taps Name Where I Am Now.
///
/// Main thread only.
public final class YapPlaceResolver: NSObject, YapPlaceSource, CLLocationManagerDelegate {
    /// A visit no more certain than this could be at the place next door.
    static let worstAccuracy: Double = 250

    private let key: () throws -> SymmetricKey
    private let manager = CLLocationManager()
    private var naming: [(YapTraceVisit?) -> Void] = []
    private var asksForAlways = false

    public var anchors: () -> [String: [String]] = { [:] }
    public var namesAreas: () -> Bool = { false }
    public var onVisit: ((YapTraceVisit) -> Void)?
    public var onAccessChange: (() -> Void)?

    public init(key: @escaping () throws -> SymmetricKey = { try YapPlaceKey.shared.key() }) {
        self.key = key
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    public var access: YapPlaceAccess {
        switch manager.authorizationStatus {
        case .authorizedAlways: return .always
        case .authorizedWhenInUse: return .whileUsing
        case .notDetermined: return .notAsked
        default: return .denied
        }
    }

    public func start() { manager.startMonitoringVisits() }
    public func stop() { manager.stopMonitoringVisits() }

    /// While Using first, and then Always, which is what visits in the background take. iOS only
    /// shows the second question once the first was answered.
    public func requestAccess() {
        switch access {
        case .notAsked:
            asksForAlways = true
            manager.requestWhenInUseAuthorization()
        case .whileUsing: manager.requestAlwaysAuthorization()
        case .always, .denied: break
        }
    }

    public func whereAmI(_ done: @escaping (YapTraceVisit?) -> Void) {
        guard access == .always || access == .whileUsing else { return done(nil) }
        naming.append(done)
        if naming.count == 1 { manager.requestLocation() }
    }

    // MARK: From iOS

    public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if asksForAlways, access == .whileUsing {
            asksForAlways = false
            manager.requestAlwaysAuthorization()
        }
        onAccessChange?()
    }

    public func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        let arrived = visit.arrivalDate == .distantPast ? nil : visit.arrivalDate
        let left = visit.departureDate == .distantFuture ? nil : visit.departureDate
        resolve(visit.coordinate, accuracy: visit.horizontalAccuracy, namesAreas: namesAreas()) { [weak self] name, tokens in
            self?.onVisit?(YapTraceVisit(name: name, tokens: tokens, arrived: arrived, left: left))
        }
    }

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let asked = naming
        naming = []
        guard let fix = locations.last else { return asked.forEach { $0(nil) } }
        var isAnswered = false
        resolve(fix.coordinate, accuracy: fix.horizontalAccuracy, namesAreas: false) { name, tokens in
            isAnswered = true
            asked.forEach { $0(YapTraceVisit(name: name, tokens: tokens)) }
        }
        // Without the geocoder it answers before it returns, or not at all.
        if !isAnswered { asked.forEach { $0(nil) } }
    }

    public func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let asked = naming
        naming = []
        asked.forEach { $0(nil) }
    }

    /// The only thing ever done with a position. It is a local here, and gone when this is done.
    /// `done` is not called for one that is not certain enough.
    private func resolve(
        _ position: CLLocationCoordinate2D, accuracy: Double, namesAreas: Bool,
        done: @escaping (YapTraceVisit.Name, [String]) -> Void
    ) {
        guard (0...Self.worstAccuracy).contains(accuracy), let key = try? key(),
              let tokens = YapPlaceAnchor.tokens(latitude: position.latitude, longitude: position.longitude, key: key)
        else { return }
        if let id = YapPlaceAnchor.match(tokens, in: anchors()) { return done(.named(id), tokens) }
        guard namesAreas, let blurred = Self.blurred(latitude: position.latitude, longitude: position.longitude)
        else { return done(.unnamed, tokens) }
        // Apple Maps is only ever asked about the blurred one.
        let geocoder = CLGeocoder()
        geocoder.reverseGeocodeLocation(CLLocation(latitude: blurred.0, longitude: blurred.1)) { [geocoder] found, _ in
            _ = geocoder
            let place = found?.first
            let area = place?.subLocality ?? place?.locality
            let name = area.map { YapTraceVisit.Name.area($0, isCity: place?.subLocality == nil) } ?? .unnamed
            DispatchQueue.main.async { done(name, tokens) }
        }
    }

    /// Two decimals: about a kilometre.
    static func blurred(latitude: Double, longitude: Double) -> (Double, Double)? {
        guard latitude.isFinite, longitude.isFinite else { return nil }
        return ((latitude * 100).rounded() / 100, (longitude * 100).rounded() / 100)
    }
}
