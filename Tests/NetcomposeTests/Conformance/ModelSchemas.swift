import Foundation

#if !STANDALONE_SCOPE
    import Domain
    import TestModel
#endif

/// The same schema defines the independently generated requirements, the
/// checked graph and the names of the evidence produced during playback.
protocol Specification: ModelNode {
    static var size: (states: Int, transitions: Int) { get }
    static func rule(_ edge: ModelEdge<Self>) -> String
    static func checkRelation(_ graph: ModelGraph<Self>) throws
}

extension Specification {
    static func checkRelation(_ graph: ModelGraph<Self>) throws {}
    static func rule(_ edge: ModelEdge<Self>) -> String { "model/\(model)/\(edge.key)" }
}

extension ModelEdge where N: Specification {
    /// Keep transition identity stable and track each state's observable
    /// contract independently. A changed view must appear in the scope diff.
    func requirements() throws -> [String] {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        func observation(_ node: N) throws -> String {
            let value = String(decoding: try encoder.encode(node.view), as: UTF8.self)
            return "model/\(N.model)/view/\(node.context)/\(node.key) -> \(value)"
        }

        let before = try observation(source)
        let after = try observation(target)
        return before == after ? [N.rule(self), before] : [N.rule(self), before, after]
    }
}

extension ModelGraph where N: Specification {
    static func read(from directory: URL) throws -> Self {
        let raw = try Data(contentsOf: directory.appendingPathComponent("\(N.model).json"))
        return try validated(raw)
    }

    static func validated(_ raw: Data) throws -> Self {
        let graph = try Self(data: raw)
        guard graph.stateCount == N.size.states, graph.edges.count == N.size.transitions else {
            throw ModelViolation.invalid(
                "\(N.model) coverage changed: \(graph.stateCount) states, \(graph.edges.count) edges"
            )
        }
        try N.checkRelation(graph)
        return graph
    }
}

/// Histories generated independently of the shortest path to a TLC edge.
/// A missing adapter, interleaving or replay must leave an unobserved rule.
enum IndependentHistory {
    static let required: [String] = {
        var ids = [
            "Dependency/notice", "Dependency/rediscovery", "Dependency/publication", "Recovery/isolated",
        ]
        for mode in ["true", "false"] {
            for event in ["stop", "disconnect", "close", "deadline", "replacement", "dependency"] {
                for queued in ["true", "false"] {
                    ids.append("Admission/\(mode)/\(event)/\(queued)")
                }
            }
            for order in ["before", "after", "sibling"] { ids.append("Admission/\(mode)/\(order)") }
        }
        for (cut, count) in [4, 4, 3, 3].enumerated() {
            for offset in 0..<count { ids.append("Activation/\(cut)/\(offset)") }
        }
        for first in ["before", "after"] {
            for retry in ["before", "after", "ok"] { ids.append("Recovery/\(first)/\(retry)") }
        }
        ids += (0..<5).map { "Ownership/\($0)" }
        ids += (0..<30).map { "Restart/concurrent/\($0)" }
        ids += (0..<16).map { "Commit/fixed/\($0)" }
        ids += (0..<128).map { "Commit/seed/\($0)" }
        return ids.map(rule)
    }()

    static func rule(_ id: String) -> String { "model/history/" + id }
}

enum FormalScope {
    static func rules(in directory: URL) throws -> [String] {
        func rules<N: Specification>(_ type: N.Type) throws -> [String] {
            let graph = try ModelGraph<N>.read(from: directory)
            let transitions = graph.edges.map(N.rule)
            guard Set(transitions).count == transitions.count else {
                throw ModelViolation.invalid("duplicate rule")
            }
            return try Set(graph.edges.flatMap { try $0.requirements() }).sorted()
        }
        let obligation = try ModelGraph<ObligationNode>.read(from: directory)
        let histories = try obligation.terminalRoutes().map(ObligationNode.historyRule)
        return try rules(ObligationNode.self) + histories + ObligationNode.checks
            + rules(AdmissionNode.self) + rules(CommitState.self) + rules(OwnershipNode.self)
            + rules(RestartState.self) + rules(ActivationNode.self) + rules(RecoveryNode.self)
            + rules(DependencyNode.self) + IndependentHistory.required
            + [
                "mutation/dependency/relocatedAttempt", "contract/dependency/completeRelation",
                "contract/dependency/fairCompletion",
            ]
    }
}


struct CommitState: Specification {
    static let size = (states: 36, transitions: 178)
    typealias Action = CommitScenario.Step
    static let model = "Commit"
    static let launch = Action.launch
    static var contexts: Set<String> {
        Set(
            CommitScenario.Fault.allCases.flatMap { fault in
                [false, true].map { "joint/\(fault.rawValue)/foreground=\($0)" }
            }
        )
    }
    static func allows(_ action: Action, _ outcome: ModelDelivery) -> ModelCardinality {
        outcome == .ok ? .one : .reject
    }
    struct View: Codable, Hashable {
        let launches: Int
        let pending, applied, attached, stopped, retryArmed, published: Bool
    }
    enum VM: String, Codable { case first, exited, replacement, stopped }
    enum Timer: String, Codable { case none, armed, due, cancelled }
    let fault: CommitScenario.Fault
    let foreground: Bool
    let vm: VM
    let timer: Timer
    let confirmed: Bool
    let launches: Int
    let view: View
    var key: String { "\(vm.rawValue)-\(timer.rawValue)-\(confirmed ? "confirmed" : "pending")-\(launches)" }
    var context: String { "joint/\(fault.rawValue)/foreground=\(foreground)" }

    static func rule(_ edge: ModelEdge<Self>) -> String {
        "\(edge.source.context)/\(edge.source.key)/\(edge.action.rawValue) -> \(edge.target.key)"
    }
}


struct AdmissionNode: Specification {
    static let size = (states: 38, transitions: 217)
    enum Action: String, Codable, CaseIterable {
        case register, queue, replacement, dependency, deadline, repair, grant
        case dispatch, stop, disconnect, close, siblingStop, finish
    }

    struct View: Hashable, Codable {
        let phase: String
        let repairs, launches: Int
        let retry: Bool
    }

    enum Generation: String, Codable { case same, replacement, dependency }

    let owner: Generation
    let expired: Bool
    let view: View

    static let model = "Admission"
    static let launch = Action.register
    static let contexts: Set<String> = ["launch"]
    var context: String { "launch" }
    var key: String {
        "\(owner.rawValue)-\(expired)-\(view.phase)-\(view.repairs)-\(view.launches)-\(view.retry)"
    }

    static func allows(_ action: Action, _ outcome: ModelDelivery) -> ModelCardinality {
        outcome == .ok ? .one : .reject
    }
}


struct OwnershipNode: Specification {
    static let size = (states: 21, transitions: 79)
    enum Action: String, Codable, CaseIterable {
        case begin, decide, settle, reserve, assign, move, purge, replay, read
    }
    enum Binding: String, Codable { case original, free, reserved, replacement }
    enum Decision: String, Codable { case open, committed, settled }
    enum Disk: String, Codable { case live, trash, gone }
    enum Receipt: String, Codable { case none, pending, moved }

    let binding: Binding
    let decision: Decision
    let disk: Disk
    let receipt: Receipt

    static let model = "Ownership"
    static let launch = Action.begin
    static let contexts: Set<String> = ["disk"]
    var context: String { "disk" }
    var key: String { "\(binding)-\(decision)-\(disk)-\(receipt)" }
    var view: Self { self }

    static func allows(_ action: Action, _ outcome: ModelDelivery) -> ModelCardinality {
        if outcome == .ok { return .one }
        switch (action, outcome) {
        case (.decide, .before), (.move, .after), (.purge, .after): return .one
        default: return .reject
        }
    }
}


struct RestartState: Specification {
    static let size = (states: 19, transitions: 57)
    enum Action: String, CaseIterable, Codable {
        case launch, exit7, save, dispatch, stop, stopAndDeadline, shutdown, replay, read
    }
    static let launch = Action.launch
    static let model = "Restart"
    static let contexts: Set<String> = ["published"]
    static func allows(_ action: Action, _ outcome: ModelDelivery) -> ModelCardinality {
        switch action {
        case .launch, .stop, .replay, .read: return outcome == .ok ? .one : .reject
        case .exit7, .save, .shutdown, .dispatch: return outcome == .raced ? .reject : .one
        case .stopAndDeadline: return outcome == .raced ? .alternatives : .reject
        }
    }
    enum Phase: String, Codable {
        case running, pending, armed, deferred, replacement, exhausted, stopped, stopPending, closed,
            closedStopped, handoff, handoffStopped
    }
    struct View: Hashable, Codable {
        let tries, launches: Int
        let running, saved, manual, scheduled, handoff: Bool
    }
    let phase: Phase
    let attempts: Int
    let view: View
    var context: String { "published" }
    var key: String { "\(phase.rawValue)-\(attempts)" }
}


struct ActivationNode: Specification {
    static let size = (states: 17, transitions: 59)
    enum Action: String, CaseIterable, Codable {
        case stage, commit, withdraw, resolve, rejectAbort, partial, publish, stop, exit7, deadline, late,
            read
    }
    enum Phase: String, Codable { case staged, unknown, confirmed, published, withdrawn }
    enum Job: String, Codable { case running, waiting, deferred, retry, done }
    enum Decision: String, Codable { case open, commit, none }

    struct View: Hashable, Codable {
        let decision: Decision
        let published: Bool
        let first, second: State
        let created: Bool
        let launches: Int
        let terminal: Bool
    }

    let phase: Phase
    let job: Job
    let stopped: Bool
    let view: View

    static let model = "Activation"
    static let launch = Action.stage
    static let contexts: Set<String> = ["group"]
    var context: String { "group" }
    var key: String { "\(phase.rawValue)-\(job.rawValue)-\(stopped)" }

    static func allows(_ action: Action, _ outcome: ModelDelivery) -> ModelCardinality {
        if outcome == .ok { return .one }
        return action == .commit && outcome != .raced ? .one : .reject
    }
}


struct RecoveryNode: Specification {
    static let size = (states: 9, transitions: 31)
    enum Action: String, Codable, CaseIterable {
        case open, release, reopen, replace, stale, late, start, reject, read
    }
    enum Scope: String, CaseIterable, Codable { case protected, isolated }
    enum Member: String, Codable { case original, free, replacement }

    let scope: Scope
    let member: Member
    let pending, reserved, rotated: Bool
    let launches: Int

    static let model = "Recovery"
    static let launch = Action.open
    static let contexts = Set(Scope.allCases.map(\.rawValue))
    var context: String { scope.rawValue }
    var key: String { "\(member)-\(pending)-\(reserved)-\(rotated)-\(launches)" }
    var view: Self { self }

    static func allows(_ action: Action, _ outcome: ModelDelivery) -> ModelCardinality {
        switch (action, outcome) {
        case (_, .ok), (.release, .before), (.release, .after), (.start, .before): .one
        default: .reject
        }
    }
}


/// The exported view retains both witnesses during a handoff. Do not
/// collapse them into one owner or hide a second concurrent executor.
struct ObligationNode: Specification {
    static let size = (states: 58, transitions: 164)
    static let model = "Obligation"
    static let launch = Action.begin
    static let contexts: Set<String> = ["release"]

    enum Action: String, Codable, CaseIterable {
        case begin, accept, handoff, forgetSender, interrupt, rescan, start, apply, confirm, cancel, read
    }

    enum Outcome: String, Codable { case new, open, done, cancelled }

    var outcome: Outcome
    var sender, receiver, accepted: Bool
    var runningSender, runningReceiver: Bool
    var wake: Bool
    var losses, effects: Int

    var context: String { "release" }
    var view: Self { self }
    var key: String {
        let flags = [sender, receiver, accepted, runningSender, runningReceiver, wake]
        return "\(outcome.rawValue)-\(flags.map { $0 ? "1" : "0" }.joined())-\(losses)-\(effects)"
    }

    static func allows(_ action: Action, _ outcome: ModelDelivery) -> ModelCardinality {
        outcome == .ok ? .one : .reject
    }

    static func historyRule(_ actions: [Action]) -> String {
        "model/Obligation/history/" + actions.map(\.rawValue).joined(separator: "/")
    }

    enum Check: String, CaseIterable {
        case reachableResolution, weakFairness, missingRescan, missingConfirmation,
            completionWithoutCancellation
        case lostEvidence, prematureForgetting, concurrentExecution, duplicateEffect, staleOwner, hiddenStep
    }

    static func rule(_ check: Check) -> String { "model/Obligation/check/\(check.rawValue)" }
    static var checks: [String] { Check.allCases.map(rule) }
}


extension ModelGraph where N == ObligationNode {
    /// A read is checked as an edge, but repeating it adds no new effect.
    /// Any other cycle invalidates this finite enumeration.
    func terminalRoutes() throws -> [[N.Action]] {
        let children = Dictionary(grouping: edges.filter { $0.action != .read }, by: \.source)
        let roots = Set(edges.map(\.source).filter { $0.outcome == .new })
        guard roots.count == 1, let initial = roots.first else {
            throw ModelViolation.invalid("Obligation root")
        }
        var trails = [[N.Action]]()
        func visit(_ node: N, _ path: [N.Action], _ ancestors: Set<N>) throws {
            guard !ancestors.contains(node) else { throw ModelViolation.invalid("Obligation cycle") }
            guard let steps = children[node] else {
                guard node.outcome == .done || node.outcome == .cancelled else {
                    throw ModelViolation.invalid("Unfinished obligation")
                }
                trails.append(path)
                return
            }
            for step in steps {
                try visit(step.target, path + [step.action], ancestors.union([node]))
            }
        }
        try visit(initial, [], [])
        guard trails.count == 506, Set(trails).count == trails.count else {
            throw ModelViolation.invalid("Obligation history coverage changed")
        }
        return trails
    }
}


struct DependencyNode: Specification {
    static let size = (states: 14, transitions: 28)
    enum Action: String, CaseIterable, Codable { case stage, publish, exit, restore, lose, scan, attempt }
    enum Guest: String, CaseIterable, Codable { case staged, published, exited, replacement }
    struct View: Hashable, Codable {
        let `internal`: Bool
        let external: Bool
        let changed: Bool
        let sent: Bool
    }
    let guest: Guest
    let notice: Bool
    let consumed: Bool
    let view: View

    static let model = "Dependency"
    static let launch = Action.stage
    static let contexts: Set<String> = ["service"]
    var context: String { "service" }
    var key: String { "\(guest.rawValue)-\(notice)-\(consumed)" }

    static func allows(_ action: Action, _ outcome: ModelDelivery) -> ModelCardinality {
        outcome == .ok ? .one : .reject
    }
}


extension DependencyNode {
    // Enumerate the domain independently of the export. Absence of an edge
    // matters too: a consumed command no longer owns an attempt.
    private init(_ guest: Guest, notice: Bool, consumed: Bool) {
        self.guest = guest
        self.notice = notice
        self.consumed = consumed
        view = View(
            internal: guest != .exited,
            external: guest == .published || guest == .replacement,
            changed: guest == .replacement,
            sent: consumed
        )
    }

    private var expectedEdges: [ModelEdge<Self>] {
        func edge(_ action: Action, to target: Self) -> ModelEdge<Self> {
            .init(action: action, outcome: .ok, source: self, target: target)
        }

        let notification = Self(guest, notice: !notice, consumed: consumed)
        var edges = [edge(notice ? .lose : .scan, to: notification)]
        if notice && !consumed {
            edges.append(edge(.attempt, to: Self(guest, notice: true, consumed: view.external)))
        }

        let change: (Action, Guest)
        switch guest {
        case .staged: change = (.publish, .published)
        case .published: change = (.exit, .exited)
        case .exited: change = (.restore, .replacement)
        case .replacement: return edges
        }
        edges.append(edge(change.0, to: Self(change.1, notice: notice, consumed: consumed)))
        return edges
    }

    static func checkRelation(_ graph: ModelGraph<Self>) throws {
        let initial = Self(.staged, notice: true, consumed: false)
        guard try graph.start("service", observed: initial.view) == [initial] else {
            throw ModelViolation.invalid("Dependency root")
        }

        var required = Set<ModelEdge<Self>>()
        for guest in Guest.allCases {
            for notice in [false, true] {
                // The first consumption requires publication and no input returns to staged.
                for consumed in [false, true] where guest != .staged || !consumed {
                    required.formUnion(Self(guest, notice: notice, consumed: consumed).expectedEdges)
                }
            }
        }

        let actual = Set(graph.edges)
        guard required == actual else {
            let missing = required.subtracting(actual).map(\.key).sorted()
            let extra = actual.subtracting(required).map(\.key).sorted()
            throw ModelViolation.invalid("Dependency relation: missing \(missing), unexpected \(extra)")
        }
    }
}
