import CoreLocation
import CryptoKit
import Foundation

// This file and `YapPlaceAnchor.swift` are the only ones in Trace that may know a position, and only
// in a local: `YapTraceExtensionLeakTests` looks for the words everywhere else. What leaves here is
// a name, or tokens under this Mac's own key.

/// Asks this Mac where it is, once, and says what the place is called.
///
/// Made only on a MacBook with Places on. There is no standing location service: one request, one
/// answer, and the answer is forgotten when `resolve` returns.
final class YapPlaceResolver: NSObject, CLLocationManagerDelegate {
    enum Name: Equatable, Sendable {
        /// A place the user named, by its id.
        case named(String)
        /// What Apple Maps calls the area.
        case area(String, isCity: Bool)
        case unnamed
    }

    struct Answer: Equatable, Sendable {
        var name: Name
        /// What to recognise this spot by. For this Mac alone.
        var tokens: [String]
    }

    /// A fix no better than this could be the street next door, or the next one.
    static let worstAccuracy: Double = 250

    private let key: SymmetricKey
    private let manager = CLLocationManager()
    private var waiting: [(anchors: [String: [String]], namesAreas: Bool, done: (Answer?) -> Void)] = []

    init(key: SymmetricKey) {
        self.key = key
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    var isDenied: Bool { [.denied, .restricted].contains(manager.authorizationStatus) }

    /// Main thread. `done` gets nil when there is no answer, or none that is good enough.
    func whereAmI(anchors: [String: [String]], namesAreas: Bool, done: @escaping (Answer?) -> Void) {
        guard !isDenied else { return done(nil) }
        waiting.append((anchors, namesAreas, done))
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else if waiting.count == 1 {
            manager.requestLocation()
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard !waiting.isEmpty, manager.authorizationStatus != .notDetermined else { return }
        if isDenied { finish(nil) } else { manager.requestLocation() }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) { finish(nil) }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        finish(locations.last)
    }

    private func finish(_ fix: CLLocation?) {
        let asked = waiting
        waiting = []
        for question in asked {
            guard let fix else {
                question.done(nil)
                continue
            }
            Self.resolve(fix, key: key, anchors: question.anchors, namesAreas: question.namesAreas, done: question.done)
        }
    }

    /// The only thing ever done with a position. It is a local here, and gone when this is done.
    private static func resolve(
        _ fix: CLLocation, key: SymmetricKey, anchors: [String: [String]], namesAreas: Bool,
        done: @escaping (Answer?) -> Void
    ) {
        guard (0...worstAccuracy).contains(fix.horizontalAccuracy),
              let tokens = YapPlaceAnchor.tokens(
                latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude, key: key)
        else { return done(nil) }
        if let id = YapPlaceAnchor.match(tokens, in: anchors) { return done(Answer(name: .named(id), tokens: tokens)) }
        guard namesAreas, let blurred = blurred(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude)
        else { return done(Answer(name: .unnamed, tokens: tokens)) }
        // Apple Maps is only ever asked about the blurred one.
        let geocoder = CLGeocoder()
        geocoder.reverseGeocodeLocation(CLLocation(latitude: blurred.0, longitude: blurred.1)) { [geocoder] found, _ in
            _ = geocoder
            let place = found?.first
            let area = place?.subLocality ?? place?.locality
            let name = area.map { Name.area($0, isCity: place?.subLocality == nil) } ?? .unnamed
            DispatchQueue.main.async { done(Answer(name: name, tokens: tokens)) }
        }
    }

    /// Two decimals: about a kilometre.
    static func blurred(latitude: Double, longitude: Double) -> (Double, Double)? {
        guard latitude.isFinite, longitude.isFinite else { return nil }
        return ((latitude * 100).rounded() / 100, (longitude * 100).rounded() / 100)
    }
}
