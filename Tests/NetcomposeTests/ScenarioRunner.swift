import Domain
import Foundation
import TestModel
import Testing

private enum Scenario {
    case commit(CommitScenario)
    case recovery(RecoveryScenario)
    case recorded(RecordedScenario)

    func run() async throws -> ScenarioResult {
        let fixture = RecoveryContractTests()
        switch self {
        case .commit(let input): return .commit(try await fixture.run(input))
        case .recovery(let input): return .recovery(try await fixture.runRecovery(input))
        case .recorded(let input): return .recorded(try await input.run())
        }
    }

    var candidates: [Scenario] {
        switch self {
        case .commit(let input): input.shorterCandidates().map(Scenario.commit)
        case .recovery(let input): input.shorterCandidates().map(Scenario.recovery)
        case .recorded(.topology(let input)):
            input.shorterCandidates().map { .recorded(.topology($0)) }
        case .recorded: []
        }
    }
}


enum ScenarioResult: Codable {
    case commit(CommitTrace)
    case recovery(RecoveryTrace)
    case recorded(RecordedTrace)

    fileprivate var scenario: Scenario {
        switch self {
        case .commit(let trace): .commit(trace.scenario)
        case .recovery(let trace): .recovery(trace.scenario)
        case .recorded(let trace): .recorded(trace.input)
        }
    }

    var failure: String? {
        switch self {
        case .commit(let trace): trace.complete ? nil : trace.summary
        case .recovery(let trace): trace.diagnostic
        case .recorded(let trace): trace.failure
        }
    }

    private var identifier: String {
        switch self {
        case .commit(let trace):
            return trace.scenario.seed.map(String.init)
                ?? CommitScenario.required.firstIndex(of: trace.scenario).map { "required-\($0)" }
                ?? "joint-\(trace.scenario.fault)-\(trace.scenario.foreground)-\(trace.scenario.steps.map(\.rawValue).joined(separator: "-"))"
        case .recovery(let trace):
            return trace.scenario.id + (trace.scenario.seed.map { "-\($0)" } ?? "")
        case .recorded(let trace): return trace.input.id
        }
    }

    fileprivate func reproduces(_ original: Self) -> Bool {
        switch (self, original) {
        case (.commit(let next), .commit(let prior)): next.reproduces(prior)
        case (.recovery(let next), .recovery(let prior)): next.reproduces(prior)
        case (.recorded(let next), .recorded(let prior)):
            next.reproduces(prior)
        default: false
        }
    }

    func divergence(from original: Self) -> String {
        func compare<T: Equatable>(_ previous: [T], _ current: [T]) -> String? {
            let reached = zip(previous, current).prefix { $0 == $1 }.count
            guard reached != previous.count || reached != current.count else { return nil }
            let before = reached < previous.count ? String(describing: previous[reached]) : "end"
            let after = reached < current.count ? String(describing: current[reached]) : "end"
            return "Matched \(reached) observations. First difference at \(reached + 1): \(before) → \(after)"
        }
        let difference: String?
        switch (original, self) {
        case (.commit(let a), .commit(let b)): difference = compare(a.history, b.history)
        case (.recovery(let a), .recovery(let b)):
            difference = compare(a.events, b.events) ?? compare(a.results, b.results)
        case (.recorded(let a), .recorded(let b)): difference = compare(a.checks, b.checks)
        default: return "Scenario type changed"
        }
        return difference ?? "Reached the end of the recorded observations. The verdict changed."
    }

    private struct Replay: Codable {
        let version: Int
        let revision: String?
        let runtime: String?
        let specification: String?
        let regressionRules: [String]?
        let result: ScenarioResult
    }

    @discardableResult
    func save(_ name: String, in destination: URL? = nil) throws -> URL {
        let environment = ProcessInfo.processInfo.environment
        if name == "incomplete", let path = environment["NETCOMPOSE_REPLAY"],
            let original = try? Self.load(URL(fileURLWithPath: path))
        {
            print("Replay stopped early. \(divergence(from: original))")
        }
        let location = environment["NETCOMPOSE_EVIDENCE"] ?? ".build/evidence"
        let directory = destination ?? URL(fileURLWithPath: location)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let regressions: [String]?
        if case .recorded(let trace) = self {
            switch trace.input {
            case .incident, .obligation: regressions = trace.input.rules
            default: regressions = nil
            }
        } else {
            regressions = nil
        }
        let replay = Replay(
            version: 5,
            revision: environment["GITHUB_SHA"],
            runtime: ProcessInfo.processInfo.operatingSystemVersionString,
            specification: "netcompose-lifecycle-v5",
            regressionRules: regressions,
            result: self
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let base = identifier.replacingOccurrences(of: ":", with: "-")
        var filename = "\(base)-\(name)"
        if name != "shortened",
            FileManager.default.fileExists(atPath: directory.appendingPathComponent("\(filename).json").path)
        {
            filename += "-\(UUID().uuidString)"
        }
        let url = directory.appendingPathComponent("\(filename).json")
        try encoder.encode(replay).write(to: url, options: .atomic)
        if name != "shortened" {
            let summary = failure ?? "Required observation not reached"
            try "\(identifier) / \(summary)\n".write(
                to: directory.appendingPathComponent("\(filename).summary"),
                atomically: true,
                encoding: .utf8
            )
        }
        return url
    }

    static func load(_ path: URL) throws -> Self {
        let replay = try JSONDecoder().decode(Replay.self, from: Data(contentsOf: path))
        guard [2, 3, 4, 5].contains(replay.version) else { throw Problem("Unsupported replay format") }
        return replay.result
    }

    fileprivate func shrink(until end: ContinuousClock.Instant) async throws {
        var best = self
        search: while ContinuousClock.now < end {
            for candidate in best.scenario.candidates {
                guard ContinuousClock.now < end else { return }
                guard let next = try? await candidate.run(), next.reproduces(self) else { continue }
                best = next
                try next.save("shortened")
                continue search
            }
            break
        }
    }
}


@Test func replayReportsTheFirstDivergence() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let migration = try #require(StorageScenario.required.first { $0.second?.point == .cleanup })
    let image = try #require(StorageScenario.required.first { $0.second?.point == .finishImage })
    let guest = try #require(GuestScenario.required.first)
    let shutdown = try #require(ShutdownScenario.required.first)
    let topology = try #require(TopologyScenario.required.first)
    let crash = try #require(CrashScenario.required.first)

    var inputs: [RecordedScenario] = [
        .guest(guest), .shutdown(shutdown), .topology(topology), .crash(crash),
        .storage(migration), .storage(image), .confirmation(4), .allocation(3),
        .boundary(.concurrent(.local)), .boundary(.interrupted(.local, .bothDeclarationFirst, cold: true)),
        .interruptedRestart(.onFailure(2), sent: true), .lostReply(.always),
        .independent(.restart), .shared(.start), .atomicity(.betweenWrites),
    ]
    inputs.append(.interruption(try #require(NetworkInterruption.required.last)))
    inputs.append(.race(.stop(.detached)))
    inputs.append(.stopCrash(try #require(StopCrash.required.last)))
    inputs.append(.attempt(try #require(AutomaticAttempt.required.first { $0.cut == .applied })))
    inputs.append(.migrationCrash(try #require(MigrationCrash.required.last)))
    inputs.append(.durableWrite(try #require(DurableWrite.required.last)))
    inputs.append(.replacement(try #require(NetworkReplacement.required.last)))
    inputs.append(contentsOf: Incident.allCases.map(RecordedScenario.incident))
    let regressions = Incident.allCases.flatMap(\.rules)
    try #require(regressions.count == Set(regressions).count)
    try #require(Set(regressions) == Set(verificationScope().filter { $0.hasPrefix("regression/") }))
    for input in inputs {
        var trace = try await input.run()
        try #require(trace.failure == nil)
        trace.mark("synthetic")
        trace.check("unexpected launch", expected: 0, actual: 1)
        let path = try ScenarioResult.recorded(trace).save("original", in: directory)
        let duplicate = try ScenarioResult.recorded(trace).save("original", in: directory)
        #expect(path != duplicate)
        let report = path.deletingPathExtension().appendingPathExtension("summary")
        let summary = try String(contentsOf: report, encoding: .utf8)
        #expect(summary.contains("unexpected launch expected 0, observed 1"))
        #expect(!summary.contains(directory.path))
        if case .incident(let incident) = input {
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: path))
            let object = try #require(json as? [String: Any])
            #expect(object["regressionRules"] as? [String] == incident.rules)
        }
        let original = try ScenarioResult.load(path)
        let replay = try await original.scenario.run()
        #expect(replay.failure == nil)
        #expect(!replay.reproduces(original))
        #expect(replay.divergence(from: original).contains("unexpected launch"))
        #expect(try !String(contentsOf: path, encoding: .utf8).contains(directory.path))
    }
}


@Test func exploreEventOrders() async throws {
    let environment = ProcessInfo.processInfo.environment
    let seconds = min(900, max(0, Int(environment["NETCOMPOSE_EXPLORE_SECONDS"] ?? "") ?? 0))
    let end = ContinuousClock.now + .seconds(seconds)
    if let path = environment["NETCOMPOSE_REPLAY"] {
        let original = try ScenarioResult.load(URL(fileURLWithPath: path))
        let current = try await original.scenario.run()
        if !current.reproduces(original) {
            print("Original violation not reproduced. \(current.divergence(from: original))")
        } else if seconds > 0 {
            try await current.shrink(until: end)
        }
        if let issue = current.failure { Issue.record("\(issue)") }
        return
    }

    let seed = environment["NETCOMPOSE_SEED"].flatMap(UInt64.init) ?? 0
    var trial = seed
    repeat {
        let inputs: [Scenario] = [
            .commit(.generate(seed: trial)), .recovery(.generate(seed: trial)),
            .recorded(.topology(.generate(seed: trial))),
        ]
        for input in inputs {
            let result = try await input.run()
            if let issue = result.failure {
                try result.save("original")
                Issue.record("\(issue)")
                try await result.shrink(until: end)
                return
            }
        }
        trial &+= 1
    } while ContinuousClock.now < end || trial &- seed < 8
}
