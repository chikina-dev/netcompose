import Foundation

/// Keep each attempt separate. A later pass cannot erase an earlier failure.
package struct VerificationReport {
    package enum Outcome: String, Codable, CaseIterable, Sendable {
        case passed, notGenerated, unreached, unchecked, unclassified, failed, unexpected

        fileprivate var severity: Int {
            switch self {
            case .notGenerated: 0
            case .passed: 1
            case .unchecked: 2
            case .unreached: 3
            case .unclassified: 4
            case .failed: 5
            case .unexpected: 6
            }
        }
    }

    package struct Attempt: Codable, Sendable {
        package let rules: [String]
        package let outcome: Outcome

        package init(_ rules: [String], _ outcome: Outcome) {
            self.rules = rules
            self.outcome = outcome
        }
    }

    package let results: [String: Outcome]
    private let required: Set<String>
    package var passed: Bool { !results.isEmpty && results.values.allSatisfy { $0 == .passed } }

    package init(required: Set<String>, attempts: [Attempt]) {
        self.required = required
        var results = Dictionary(uniqueKeysWithValues: required.map { ($0, Outcome.notGenerated) })
        for attempt in attempts {
            for key in attempt.rules {
                guard let prior = results[key] else {
                    results[key] = .unexpected
                    continue
                }
                if attempt.outcome.severity > prior.severity { results[key] = attempt.outcome }
            }
        }
        self.results = results
    }

    /// Report only declared obligations. Unexpected observations cannot
    /// increase either the numerator or the denominator.
    package var nodeSummary: [String] {
        let rules = required.filter { $0.hasPrefix("node/") }
        let groups = Dictionary(grouping: rules) { $0.split(separator: "/").prefix(3).joined(separator: "/") }
        return groups.keys.sorted().map { group in
            let items = groups[group, default: []]
            let passed = items.count { results[$0] == .passed }
            return "\(group) \(passed)/\(items.count)"
        }
    }

    package func write(to directory: URL) throws {
        var summary = [String]()
        for outcome in Outcome.allCases {
            let rules = results.filter { $0.value == outcome }.keys.sorted()
            let file = outcome == .passed ? "observed" : outcome.rawValue
            let contents = rules.map { $0 + "\n" }.joined()
            try contents.write(
                to: directory.appendingPathComponent(file + ".txt"),
                atomically: true,
                encoding: .utf8
            )
            summary.append("\(file): \(rules.count)")
            if outcome != .passed { summary += rules.prefix(10).map { "  \($0)" } }
        }
        summary += nodeSummary
        let text = summary.joined(separator: "\n") + "\n"
        try text.write(
            to: directory.appendingPathComponent("coverage.summary"),
            atomically: true,
            encoding: .utf8
        )
        print(text, terminator: "")
    }
}

#if COVERAGE_REPORT
    @main struct ReportCommand {
        static func main() {
            do { try collect() } catch {
                print("Unable to verify coverage: \(error)")
                exit(1)
            }
        }

        private static func collect() throws {
            let root = URL(fileURLWithPath: CommandLine.arguments[1])
            let manifest = root.appendingPathComponent("requirements.txt")
            let lines = try String(contentsOf: manifest, encoding: .utf8).split(separator: "\n").map(
                String.init
            )
            let directory = root.appendingPathComponent("attempts")
            let files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )
            let attempts = try files.filter { $0.pathExtension == "json" }.map {
                try JSONDecoder().decode(VerificationReport.Attempt.self, from: Data(contentsOf: $0))
            }
            let report = VerificationReport(required: Set(lines), attempts: attempts)
            try report.write(to: root)
            guard report.passed, lines.count == report.results.count else { exit(1) }
        }
    }
#endif
