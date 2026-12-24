import Foundation

/// The library's search by session: which meetings and moments have these words in them.
///
/// The words are in `YapGlobalSearchIndex`, turn by turn. This keeps what is around it for the pages
/// that list sessions: the search by meaning, the slides, and word of what was forgotten.
final class MeetingSearchIndex: @unchecked Sendable {
    static let shared = MeetingSearchIndex(
        index: .shared,
        semantics: YapSemanticSearchIndex(provider: YapAppleEmbeddings.shared),
        slides: AmbientLocalAttachmentStore.rootDirectory
    )

    /// Test hook: the index of the sessions in another folder. Always nil in the running app.
    nonisolated(unsafe) static var testIndex: (root: URL, index: MeetingSearchIndex)?

    /// The index that holds the sessions in `root`, if there is one.
    static func holding(_ root: URL) -> MeetingSearchIndex? {
        let root = root.standardizedFileURL
        if root == MeetingStore.rootDirectory.standardizedFileURL { return shared }
        return testIndex.flatMap { $0.root.standardizedFileURL == root ? $0.index : nil }
    }

    let index: YapGlobalSearchIndex
    /// The same sessions by what they mean. In memory only, and it forgets a session the moment
    /// its words change or leave this index: sealed, forgotten or deleted.
    let semantics: YapSemanticSearchIndex?
    /// Where slides are kept. `sessions(withSlidesSaying:)` looks their words up there.
    let slides: URL?
    /// Posted by the index, on whatever thread it is on, when it forgot a session or its words.
    static let didForget = Notification.Name("yap.meetingSearchIndex.didForget")
    private let lock = NSLock()

    init(index: YapGlobalSearchIndex, semantics: YapSemanticSearchIndex? = nil, slides: URL? = nil) {
        self.index = index
        self.semantics = semantics
        self.slides = slides
    }

    convenience init(databaseURL: URL, semantics: YapSemanticSearchIndex? = nil, slides: URL? = nil) {
        self.init(index: YapGlobalSearchIndex(databaseURL: databaseURL), semantics: semantics, slides: slides)
    }

    func close() { index.close() }

    /// The words each session was last saved with here, as a hash. A page has them only once the
    /// library has been read again.
    private var saved: [String: Int] = [:]

    /// Whether `record` still has the words from before the last time its session was saved.
    func isBehind(_ record: MeetingSessionRecord) -> Bool {
        lock.lock()
        let version = saved[record.id]
        lock.unlock()
        return version != nil && version != MeetingSemanticSearch.text(of: record).hashValue
    }

    /// The words of a session changed to `record`'s, or it went.
    private func forget(_ id: String, now record: MeetingSessionRecord? = nil) {
        let version = record.map { MeetingSemanticSearch.text(of: $0).hashValue }
        lock.lock()
        saved[id] = version
        lock.unlock()
        semantics?.evict([id])
        NotificationCenter.default.post(name: Self.didForget, object: self)
    }

    /// `doc` was saved in `directory`, and `record` is its summary.
    func upsert(_ record: MeetingSessionRecord, doc: MeetingTranscriptDocument, in directory: URL) {
        forget(record.id, now: record)
        index.upsertSession(doc, in: directory)
    }

    /// Only the record is at hand.
    func upsert(_ record: MeetingSessionRecord) {
        forget(record.id, now: record)
        index.upsertSession(record, body: record.searchIndexText.isEmpty ? record.previewText : record.searchIndexText)
    }

    /// Posted with the session's id when it may not be quoted any more: it was deleted, by hand or because it was
    /// kept long enough, or the Ambient Vault sealed it. Any thread.
    static let didDelete = Notification.Name("yap.meetingSearch.didDelete")

    func remove(id: String) { remove(ids: [id]) }

    /// Off the disk when this returns, and not found from the moment it is called.
    func remove(ids: Set<String>) {
        for id in ids { forget(id) }
        index.removeSessionSync(ids: ids)
        for id in ids { NotificationCenter.default.post(name: Self.didDelete, object: id) }
    }

    /// Reads what changed on disk since it was indexed, in the background.
    func sync(records: [MeetingSessionRecord]) { index.reconcile(records) }

    /// The sessions with a slide that has every word of `query` on it, newest slide first. Apart from
    /// `search`, whose readers look for the words in the record itself, where a slide's never are.
    func sessions(withSlidesSaying query: String) -> [String] {
        guard let slides else { return [] }
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return AmbientLocalAttachmentStore.sessions(withSlidesSaying: terms, root: slides)
    }

    /// The sessions with every word of `query` somewhere in them, newest first. Words are matched from
    /// their start and without their accents.
    func search(query: String, limit: Int = 200) -> [String] {
        index.sessionIDs(matching: query, limit: limit)
    }
}
