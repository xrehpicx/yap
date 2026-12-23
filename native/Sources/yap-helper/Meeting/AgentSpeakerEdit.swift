import Foundation

/// Something a coding agent did to a speaker, waiting for the user to agree. While it is on the
/// transcript no Voice ID learns from that speaker. Naming, confirming or un-naming the speaker in
/// Yap settles it.
struct AgentSpeakerEdit: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case assign, merge }

    var kind: Kind
    /// The operation in the session's journal, for `yap speakers undo`.
    var operationId: String
    var agent: String
    var at: String
}
