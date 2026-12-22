/// Only trust MACs learned on a current member of the bridge with the
/// expected gateway. Missing, aged-out and ambiguous matches are unknown.
public struct BridgeSnapshot: Sendable {
    private struct Bridge: Sendable {
        var addresses = Set<String>()
        var members = Set<String>()
        var learned = [String: Set<String>]()
    }

    private let bridges: [Bridge]

    public init(_ text: String) {
        var result = [Bridge]()
        var current: Bridge?

        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard let first = fields.first else { continue }

            if line.first?.isWhitespace == false {
                if let current { result.append(current) }
                current = first.wholeMatch(of: /bridge[0-9]+:/) != nil ? Bridge() : nil
            } else if current != nil, fields.count > 1 {
                if first == "inet" { current?.addresses.insert(String(fields[1])) }
                if first == "member:", fields[1].wholeMatch(of: /vmenet[0-9]+/) != nil {
                    current?.members.insert(String(fields[1]))
                }

                if fields.count >= 3, fields[1].hasPrefix("Vlan"), let mac = Self.canonical(first) {
                    current?.learned[mac, default: []].insert(String(fields[2]))
                }
            }
        }

        if let current { result.append(current) }
        bridges = result
    }

    private static func canonical(_ raw: Substring) -> String? {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6,
            parts.allSatisfy({ (1...2).contains($0.count) && $0.allSatisfy(\.isHexDigit) })
        else { return nil }

        return parts.map { ($0.count == 1 ? "0" : "") + $0.lowercased() }.joined(separator: ":")
    }


    public func device(gateway: String, mac: String) -> String? {
        let matches = bridges.filter { $0.addresses.contains(gateway) }
        guard matches.count == 1, let bridge = matches.first, let devices = bridge.learned[mac],
            devices.count == 1, let name = devices.first, bridge.members.contains(name)
        else { return nil }

        return name
    }
}
