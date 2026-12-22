import Domain
import Foundation

extension BindMount {
    static func read(_ node: YAMLValue?, base: URL) throws -> [BindMount] {
        guard let node else { return [] }
        guard let items = node.items else { throw Problem("\(node.location): volumes must be a list") }

        return try items.map { item in
            do {
                let input = try Volume(item)
                return try input.resolve(base: base)
            } catch {
                throw Problem("\(item.location): volumes: \(error)")
            }
        }
    }

    var yaml: [String: Any] {
        var fields: [VolumeKey: Any] = [.type: "bind", .source: source, .target: target]
        if readOnly { fields[.readOnly] = true }
        if !createHostPath { fields[.bind] = [BindKey.createHostPath: false].yaml }
        return fields.yaml
    }
}


private struct Volume {
    let source: String
    let target: String
    let readOnly: Bool
    let create: Bool

    init(_ node: YAMLValue) throws {
        if node.isMapping {
            let fields = try node.fields(VolumeKey.self)
            guard try fields[.type]?.string() == "bind",
                let source = try fields[.source]?.string(),
                let target = try fields[.target]?.string()
            else { throw Problem("Expected type: bind with source and target") }

            let bind = try fields[.bind]?.fields(BindKey.self)
            self.source = source
            self.target = target
            readOnly = try fields[.readOnly]?.boolean() ?? false
            create = try bind?[.createHostPath]?.boolean() ?? true
        } else {
            let parts = try node.string().split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 || (parts.count == 3 && ["ro", "rw"].contains(parts[2])) else {
                throw Problem("Expected HOST:CONTAINER[:ro|rw]")
            }

            source = String(parts[0])
            target = String(parts[1])
            readOnly = parts.count == 3 && parts[2] == "ro"
            create = true
        }
    }

    func resolve(base: URL) throws -> BindMount {
        guard
            source.hasPrefix("/") || source.hasPrefix("./") || source.hasPrefix("../")
                || source == "." || source == ".."
        else { throw Problem("Expected an absolute path or ./ or ../ path, got \(source)") }

        guard target.hasPrefix("/") else { throw Problem("Container path must be absolute: \(target)") }
        let destination = "/" + target.split(separator: "/").joined(separator: "/")
        let path = URL(fileURLWithPath: source, relativeTo: base).standardizedFileURL.path

        return BindMount(source: path, target: destination, readOnly: readOnly, createHostPath: create)
    }
}


extension PublishedPort {
    static func read(_ node: YAMLValue?) throws -> [PublishedPort] {
        guard let node else { return [] }
        guard let items = node.items else { throw Problem("\(node.location): ports must be a list") }

        return try items.map { item in
            do {
                return try PortMapping(item).resolve()
            } catch {
                throw Problem("\(item.location): ports: \(error)")
            }
        }
    }

    var yaml: String { "127.0.0.1:\(published):\(target)/\(transport.rawValue)" }
}


private struct PortMapping {
    let address: String
    let published: String
    let target: String
    let transport: String

    init(_ node: YAMLValue) throws {
        if node.isMapping {
            let fields = try node.fields(PortKey.self)
            guard let host = try fields[.published]?.string(), let guest = try fields[.target]?.string()
            else { throw Problem("Expected published and target") }

            address = try fields[.hostIP]?.string() ?? "127.0.0.1"
            published = host
            target = guest
            transport = try fields[.transport]?.string() ?? "tcp"
        } else {
            let pair = try node.string().split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            let parts = pair[0].split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 || parts.count == 3 else {
                throw Problem("Expected [127.0.0.1:]HOST:CONTAINER[/tcp|udp]")
            }

            address = parts.count == 3 ? String(parts[0]) : "127.0.0.1"
            published = String(parts[parts.count - 2])
            target = String(parts[parts.count - 1])
            transport = pair.count == 2 ? String(pair[1]) : "tcp"
        }
    }

    func resolve() throws -> PublishedPort {
        guard address == "127.0.0.1" || address == "localhost" else {
            throw Problem("Only localhost (127.0.0.1) can be published")
        }
        guard let kind = PublishedPort.Transport(rawValue: transport) else {
            throw Problem("Expected tcp or udp")
        }

        return try PublishedPort(published: number(published), target: number(target), transport: kind)
    }

    private func number(_ text: String) throws -> UInt16 {
        guard text.wholeMatch(of: /[0-9]+/) != nil, let port = UInt16(text), port > 0 else {
            throw Problem("Expected a port in 1...65535")
        }
        return port
    }
}
