import LocalAuthentication
import YapCore

/// Asks for Face ID, Touch ID or the passcode before a locked moment is opened.
@MainActor
enum YapMomentAuthenticator {
    /// What unlocks this iPhone, as the lock is called: "Locked with Face ID" only where it is
    /// Face ID that opens it.
    static var name: String {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else { return "Passcode" }
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "Passcode"
        }
    }

    static var symbolName: String {
        switch name {
        case "Face ID": return "faceid"
        case "Touch ID": return "touchid"
        default: return "lock.fill"
        }
    }

    static var lockedLabel: String { "Locked with \(name)" }

    /// There is a passcode. Without one nothing could be opened again, and nothing is locked.
    static var isAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    /// Whether the user was recognized. The passcode is offered when a face is not.
    static func authenticate(_ reason: String) async -> Bool {
        let context = LAContext()
        // Each time anew: a face recognized for the photo before does not open this one.
        context.touchIDAuthenticationAllowableReuseDuration = 0
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}
