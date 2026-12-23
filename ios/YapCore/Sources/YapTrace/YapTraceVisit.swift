import Foundation

/// A visit without where it was: what the place is called, and when.
public struct YapTraceVisit: Codable, Equatable, Sendable {
    public enum Name: Codable, Equatable, Sendable {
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
    /// How often Privacy Lock had been on when this was put by to wait.
    var lockGeneration: UInt64?

    public init(name: Name, tokens: [String], arrived: Date? = nil, left: Date? = nil) {
        self.name = name
        self.tokens = tokens
        self.arrived = arrived
        self.left = left
    }
}
