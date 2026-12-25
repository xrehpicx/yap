import Foundation

/// `POST /v1/remote/makima/search`: what this Mac has on the record for a question somebody asked Makima on a paired iPhone.
/// It is looked for as it is when she is asked here, and the answer is written on the iPhone.
///
/// Shut while this Mac's screen is locked, the Ambient Vault or Privacy Mute is on, Yap is switched off, or iPhones may
/// not use this Mac. That is asked before anything is looked through, and once more before a word of it goes out.
enum PhoneSyncMakimaSearch {
    static let path = "/v1/remote/lyla/search"
    static let maxBodyBytes = 16 * 1024

    static func refusal(_ state: PhoneSyncParityState) -> PhoneSyncParityRefusal? { PhoneSyncParityPolicy.macMemory.refusalOfAnswer(state) }

    static func respond(to request: PhoneSyncHTTPRequest, host: PhoneSyncMakimaHost) async -> PhoneSyncHTTPResponse {
        let started = Date()
        guard request.body.count <= maxBodyBytes else { return .computeError(413, "That is too long", code: "too_large") }
        guard let question = (try? JSONDecoder().decode(YapMakimaArchiveRequest.self, from: request.body))?.question else {
            return .computeError(400, "Invalid request", code: "invalid_request")
        }
        if let refusal = refusal(await host.state()) { return refusal.response }
        guard let found = await host.search(question) else { return PhoneSyncParityError.unavailable.response }
        // A password somebody read out stays here.
        let answer = YapMakimaArchiveAnswer(found.filter { !PhoneSyncParitySecrets.contains($0.text) })
        if let refusal = refusal(await host.state()) { return refusal.response }
        Log.info("phone sync: makima search found \(answer.lines.count) lines in \(PhoneSyncComputePipeline.milliseconds(since: started))ms")
        return .json(200, answer)
    }

    /// Through the same index as everything that is looked for on this Mac: nothing sealed is in it.
    static func live(_ question: YapMakimaQuestion) async -> [YapMakimaSource]? {
        guard let all = await YapGlobalSearchIndex.shared.sources(for: question) else { return nil }
        return await Task.detached(priority: .userInitiated) { YapMakimaSearch.ranked(question, in: all) }.value
    }
}
