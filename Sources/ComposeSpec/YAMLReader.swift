import Domain
import Yams

typealias ServiceFields = [ServiceKey: YAMLValue]


/// Values in one document share an expansion budget, including aliases and merges.
struct YAMLValue {
    private final class Document {
        let variables: Variables
        var remaining = 50_000

        init(_ variables: Variables) { self.variables = variables }
    }

    private let document: Document
    private let node: Node
    private let path: String

    var location: String { node.mark.map { "\($0.line):\($0.column)" } ?? "?" }
    var isNull: Bool { node.tag == Tag(.null) }
    var isMapping: Bool { node.mapping != nil }
    var items: [YAMLValue]? { node.sequence?.map { child($0, path: path) } }


    init(yaml: String, variables: Variables) throws {
        guard let root = try Yams.compose(yaml: yaml) else { throw Problem("Empty Compose document") }

        document = Document(variables)
        node = root
        path = ""
    }

    private init(_ node: Node, path: String, document: Document) {
        self.node = node
        self.path = path
        self.document = document
    }

    private func child(_ value: Node, path: String) -> YAMLValue {
        YAMLValue(value, path: path, document: document)
    }


    func string() throws -> String {
        guard let raw = node.scalar?.string, !isNull else {
            throw Problem("\(location): expected scalar at \(path)")
        }

        let expanded = try document.variables.expand(raw)
        guard !expanded.contains("\0") else { throw Problem("Invalid NUL in value") }
        return expanded
    }

    func boolean() throws -> Bool {
        switch try string().lowercased() {
        case "true": return true
        case "false": return false
        default: throw Problem("\(location): expected true or false at \(path)")
        }
    }


    /// User-defined names are literal. Only schema objects reserve the x- prefix.
    func members() throws -> [String: YAMLValue] {
        try mapping { $0 }
    }

    func fields<Key: YAMLKey>(_ type: Key.Type) throws -> [Key: YAMLValue] {
        try mapping { Key(rawValue: $0) }
    }

    private func mapping<Key: Hashable>(
        depth: Int = 0,
        key: (String) -> Key?
    ) throws -> [Key: YAMLValue] {
        guard let pairs = node.mapping else { throw Problem("\(location): expected mapping at \(path)") }
        guard depth < 32 else { throw Problem("YAML merge too deeply nested") }

        var explicit = [Key: YAMLValue]()
        var inherited = [Key: YAMLValue]()

        for (name, value) in pairs {
            document.remaining -= 1
            guard document.remaining >= 0 else { throw Problem("Compose expansion limit exceeded") }

            let field = child(name, path: path)
            guard let raw = name.scalar?.string else {
                throw Problem("\(field.location): expected a text key")
            }

            if raw == "<<" {
                let merge = child(value, path: path)
                for source in merge.items ?? [merge] {
                    let defaults = try source.mapping(depth: depth + 1, key: key)
                    inherited.merge(defaults) { first, _ in first }
                }
                continue
            }

            let fullPath = path.isEmpty ? raw : "\(path).\(raw)"
            guard let id = key(raw) else {
                if raw.hasPrefix("x-") { continue }
                throw Problem("\(field.location): unsupported field \(fullPath)")
            }
            guard explicit[id] == nil else { throw Problem("\(field.location): duplicate key \(raw)") }

            explicit[id] = child(value, path: fullPath)
        }

        return explicit.merging(inherited) { local, _ in local }
    }


    func bindings() throws -> Bindings {
        var result = Bindings()
        let environment = document.variables.values

        if let items {
            for item in items {
                let pair = try item.string().split(
                    separator: "=",
                    maxSplits: 1,
                    omittingEmptySubsequences: false
                )
                let name = String(pair[0])
                let value = pair.count == 2 ? String(pair[1]) : environment[name]
                try result.assign(name, value, at: path)
            }
        } else {
            for (name, item) in try members() {
                let value = try item.isNull ? environment[name] : item.string()
                try result.assign(name, value, at: path)
            }
        }

        return result
    }
}


/// Missing variables remove inherited values. Empty strings override them.
struct Bindings {
    private(set) var values = [String: String]()
    private(set) var unset = Set<String>()

    fileprivate mutating func assign(_ name: String, _ value: String?, at path: String) throws {
        guard !name.isEmpty, !name.contains("="), !name.contains("\0") else {
            throw Problem("Invalid key in \(path)")
        }

        values[name] = value
        if value == nil { unset.insert(name) } else { unset.remove(name) }
    }
}
