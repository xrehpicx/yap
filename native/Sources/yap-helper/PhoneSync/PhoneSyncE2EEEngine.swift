import Foundation

// The Mac's end of sealed iPhone Sync: whose key a request was sealed with, opening it, and
// sealing the answer. What it asks for is answered by the same code as ever.

extension PhoneSyncEngine {
    static func isSealed(_ request: PhoneSyncHTTPRequest) -> Bool {
        PhoneSyncE2EE.Header.raw(inAuthorization: request.headers["authorization"]) != nil
    }

    /// How much longer a sealed body may be than what is in it: its tag and the headers inside.
    static func sealedAllowance(for request: PhoneSyncHTTPRequest) -> Int {
        isSealed(request) ? 4096 : 0
    }

    private struct SealedCaller {
        var device: PhoneSyncDevice
        var keys: PhoneSyncE2EE.Keys
        var header: PhoneSyncE2EE.Header
        var rawHeader: Data
    }

    private static func context(_ request: PhoneSyncHTTPRequest) -> PhoneSyncE2EE.Context {
        PhoneSyncE2EE.Context(method: request.method, target: request.path + (request.query.map { "?" + $0 } ?? ""))
    }

    /// Whose key made the header of a sealed request, from the request line and headers alone.
    /// Every paired iPhone is compared.
    private func sealedCaller(_ request: PhoneSyncHTTPRequest) -> SealedCaller? {
        guard let raw = PhoneSyncE2EE.Header.raw(inAuthorization: request.headers["authorization"]),
              let claimed = try? PhoneSyncE2EE.Header(parsing: raw)
        else { return nil }
        var match: (device: PhoneSyncDevice, keys: PhoneSyncE2EE.Keys)?
        for device in devices.devices {
            guard let keys = PhoneSyncE2EE.Keys(tokenHash: device.tokenHash) else { continue }
            if PhoneSyncE2EE.constantTimeEquals(keys.id, claimed.keyID) { match = (device, keys) }
        }
        guard let match, let header = try? PhoneSyncE2EE.authenticate(
            raw, direction: .toMac, context: Self.context(request), keys: match.keys)
        else { return nil }
        return SealedCaller(device: match.device, keys: match.keys, header: header, rawHeader: raw)
    }

    /// The paired iPhone a request is from, before any of its body has been read: what decides
    /// how much of one it may send. A header that was used already gets no further than one that
    /// was made up. Not enough to answer a sealed request by: `respondSealed` opens it first.
    func authenticateHead(_ head: PhoneSyncHTTPRequest) -> PhoneSyncDevice? {
        guard Self.isSealed(head) else { return authenticate(head) }
        guard let caller = sealedCaller(head), !sealedWindow.contains(caller.header) else { return nil }
        return caller.device
    }

    func respondSealed(
        to request: PhoneSyncHTTPRequest, connection: PhoneSyncConnectionInfo
    ) async -> PhoneSyncHTTPResponse {
        guard let caller = sealedCaller(request) else {
            return .error(401, "Unauthorized", headers: ["WWW-Authenticate": "Bearer"])
        }
        // Not a 401: the pairing is good, and an iPhone told 401 asks to be paired again.
        let refused = PhoneSyncHTTPResponse.error(400, "Invalid sealed request")
        var context = Self.context(request)
        guard let opened = try? PhoneSyncE2EE.open(
            PhoneSyncE2EE.Envelope(header: caller.rawHeader, body: request.body), direction: .toMac,
            context: context, keys: caller.keys)
        else {
            Log.info("phone sync: refused a sealed request that does not open")
            return refused
        }
        context.requestSalt = opened.header.salt

        // Does nothing here, so it may come twice and at any time: what an iPhone learns from it
        // is what it needs for a request that may not.
        if request.path == PhoneSyncE2EE.helloPath {
            guard request.method == "POST" else { return .error(405, "Method not allowed", headers: ["Allow": "POST"]) }
            return seal(PhoneSyncE2EE.Frame(status: 200), context: context, keys: caller.keys)
        }
        switch sealedWindow.admit(opened.header, now: PhoneSyncE2EE.milliseconds(host.now())) {
        case .accepted:
            break
        case .replayed:
            Log.info("phone sync: refused a sealed request seen before")
            return refused
        case .stale:
            return seal(PhoneSyncE2EE.Frame(status: 200), kind: .resync, context: context, keys: caller.keys)
        }
        // Not at the hello: requests the iPhone sent in the clear just before may still be on
        // their way then. This one shows it has what it needs to never do so again.
        // Written down before anything is done: an answer says this Mac will hold to it.
        do {
            guard try devices.markEncrypted(caller.device) else {
                // Unpaired while this was being opened. Sealed, so the iPhone can believe it.
                return seal(Self.frame(.error(401, "Unauthorized")), context: context, keys: caller.keys)
            }
        } catch {
            return seal(
                Self.frame(.error(500, "Your Mac couldn't save its paired iPhones. Check its free disk space.")),
                context: context, keys: caller.keys)
        }

        var inner = PhoneSyncHTTPRequest(
            method: request.method, path: request.path, headers: opened.frame.headers, body: opened.frame.body,
            query: request.query)
        inner.headers["authorization"] = nil
        inner.openedFor = caller.device
        let limit = contentsLimit(for: inner)
        let answer = inner.body.count <= limit
            ? await respond(to: inner, connection: connection)
            : .error(413, PhoneSyncHTTPAccumulator.tooLargeMessage(limit: limit))
        return seal(Self.frame(answer), context: context, keys: caller.keys)
    }

    private static func frame(_ answer: PhoneSyncHTTPResponse) -> PhoneSyncE2EE.Frame {
        var headers = ["cache-control": answer.cacheControl]
        if answer.status != 304 { headers["content-type"] = answer.contentType }
        for (name, value) in answer.headers { headers[name.lowercased()] = value }
        return PhoneSyncE2EE.Frame(status: answer.status, headers: headers, body: answer.body)
    }

    private func seal(
        _ frame: PhoneSyncE2EE.Frame, kind: PhoneSyncE2EE.Kind = .message, context: PhoneSyncE2EE.Context,
        keys: PhoneSyncE2EE.Keys
    ) -> PhoneSyncHTTPResponse {
        // Its key comes from its own salt, so the sequence has nothing to keep apart here.
        let header = PhoneSyncE2EE.Header(
            direction: .toPhone, kind: kind, keys: keys, instance: sealedWindow.instance, sequence: 0,
            timestamp: PhoneSyncE2EE.milliseconds(host.now()))
        guard let sealed = try? PhoneSyncE2EE.seal(frame, header: header, context: context, keys: keys) else {
            Log.info("phone sync: could not seal an answer")
            return .error(500, "Could not seal the answer")
        }
        return PhoneSyncHTTPResponse(
            status: 200, body: sealed.header + sealed.body, contentType: "application/octet-stream")
    }
}
