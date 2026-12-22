import Foundation

/// A value that carries something said, written, translated or named by a person.
///
/// Printing one, putting it in a string or dumping it gives only its type, so a log line
/// that mentions the value by accident does not carry what is in it.
public protocol YapPrivateContent: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {}

public extension YapPrivateContent {
    var description: String { "\(type(of: self))(private)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}
