import Foundation

/// What `Metadata.appintents` in the app promises, held against what the app has.
enum SystemSurfaceIntents {
    enum Failure: Error, CustomStringConvertible {
        case noMetadata, missing([String])

        var description: String {
            switch self {
            case .noMetadata: return "Metadata.appintents is missing or cannot be read"
            case .missing(let names): return "no such type in this app: \(names.joined(separator: ", "))"
            }
        }
    }

    /// The names of the actions, each found by its type name just as macOS will look for it.
    static func listed(in bundle: Bundle) throws -> [String] {
        guard let resources = bundle.resourceURL,
              let data = try? Data(contentsOf: resources.appendingPathComponent("Metadata.appintents/extract.actionsdata")) else {
            throw Failure.noMetadata
        }
        return try listed(in: data)
    }

    static func listed(in metadata: Data) throws -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: metadata) as? [String: Any],
              let actions = root["actions"] as? [String: Any], !actions.isEmpty else { throw Failure.noMetadata }
        var missing: [String] = []
        for kind in ["actions", "entities", "queries"] {
            for (name, value) in root[kind] as? [String: Any] ?? [:] {
                let type = (value as? [String: Any])?["mangledTypeName"] as? String
                if type.flatMap(_typeByName) == nil { missing.append(name) }
            }
        }
        guard missing.isEmpty else { throw Failure.missing(missing.sorted()) }
        return actions.keys.sorted()
    }
}
