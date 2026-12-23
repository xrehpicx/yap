import Foundation

/// What `POST /v1/trace` asks the app. Until the app supplies one there is no trace here, and the
/// answer is the 404 an older Mac gives.
struct PhoneSyncTraceHost: Sendable {
    struct State: Equatable, Sendable {
        /// Off, nothing is kept or sent. What an iPhone forgot is still forgotten.
        var enabled = false
        var keepsDeviceEvents = false
        /// The Ambient Vault is on. Asked again after the answer is made.
        var vaultLocked = true
    }

    var store: AmbientTraceStore
    var state: @Sendable () async -> State
    /// What a paired iPhone sent. `isNearby` when it is on the same small network as this Mac.
    var received: @Sendable (_ request: AmbientTraceSyncRequest, _ isNearby: Bool) async -> Void = { _, _ in }
}

extension PhoneSyncEngine {
    func trace(
        _ request: PhoneSyncHTTPRequest, device: PhoneSyncDevice, connection: PhoneSyncConnectionInfo
    ) async -> PhoneSyncHTTPResponse {
        guard let trace = host.trace else { return .error(404, "Not found") }
        guard request.body.count <= AmbientTraceSyncRequest.maxBodyBytes else {
            return .error(413, PhoneSyncHTTPAccumulator.tooLargeMessage(limit: AmbientTraceSyncRequest.maxBodyBytes))
        }
        guard let body = try? JSONDecoder().decode(AmbientTraceSyncRequest.self, from: request.body) else {
            return .error(400, "Invalid JSON body")
        }
        let before = await trace.state()
        var response: AmbientTraceSyncResponse
        do {
            response = try trace.store.exchange(
                body, deviceId: device.deviceId, macId: macId, macName: macName, keeps: before.enabled,
                keepsDeviceEvents: before.keepsDeviceEvents)
        } catch {
            Log.info("phone sync: trace not kept (code=\(AmbientVault.failureCode(error)))")
            // Forgetting worked, and does not wait for the rest.
            var heard = body
            heard.events = []
            if before.enabled { await trace.received(heard, connection.isSameNetwork) }
            // Not a 200: the iPhone goes on from there, and would never send these again.
            return .error(503, "Trace could not be saved on this Mac")
        }
        // Either switch may have been flipped while this was put together.
        let after = await trace.state()
        response.locked = response.locked || before.vaultLocked || after.vaultLocked
        if response.locked || !after.enabled {
            response.events = []
            response.places = []
            response.more = false
            response.cursor = body.cursor
        }
        if before.enabled { await trace.received(body, connection.isSameNetwork) }
        // Counts. Never a name, and never which app or place.
        Log.info("phone sync: trace \(body.events.count) in, \(response.events.count) out\(response.locked ? " (locked)" : "")")
        return .json(200, response)
    }
}
