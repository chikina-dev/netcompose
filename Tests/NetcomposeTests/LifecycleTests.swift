import Domain
import TestModel
import Testing

extension Event {
    fileprivate var modeled: LifecycleModel.Event {
        switch self {
        case .preparing: .preparing
        case .prepared: .prepared
        case .starting: .starting
        case .started: .started
        case .stopping: .stopping
        case .stopped: .stopped
        case .exited: .exited
        case .removing: .removing
        case .removed: .removed
        case .failed: .failed
        }
    }
}


@Test func everyLifecycleInputAndAdjacentPairHasAWitness() throws {
    let events = Dictionary(uniqueKeysWithValues: Event.allCases.map { ($0.modeled, $0) })
    #expect(Set(events.keys) == Set(LifecycleModel.Event.allCases))
    #expect(Set(State.allCases.map(\.rawValue)) == Set(LifecycleModel.State.allCases.map(\.rawValue)))

    let required = LifecycleModel.inputs
    let trial = try Evidence.Trial(
        required.map(Evidence.transition) + LifecycleModel.adjacent.map(Evidence.pair)
    )
    var observed = Set<LifecycleModel.Input>()
    var adjacent = Set<[LifecycleModel.Input]>()
    for path in LifecycleModel.witnesses() {
        var state: State? = .absent
        for input in path {
            let current = try #require(state)
            try #require(current.rawValue == input.state.rawValue)
            let event = try #require(events[input.event])
            state = Lifecycle.reduce(current, event)
            try #require(state?.rawValue == input.destination?.rawValue, "Path: \(path)")
            observed.insert(input)
        }
        if path.count > 1 { adjacent.insert(Array(path.suffix(2))) }
    }
    try #require(observed == Set(required))
    try #require(adjacent == LifecycleModel.adjacent)
    try trial.finish(.passed)
}

@Test func stopKeepsStorageAndDownRemovesIt() throws {
    #expect(Lifecycle.plan(.running, .stop) == .perform([.stop]))
    #expect(Lifecycle.plan(.stopped, .start) == .perform([.start]))
    #expect(Lifecycle.plan(.running, .down) == .perform([.stop, .remove]))
}


@Test func unexpectedExitMustBeReapedBeforeRestart() throws {
    #expect(Lifecycle.reduce(.running, .exited) == .exited)
    #expect(Lifecycle.reduce(.stopped, .exited) == nil)

    #expect(RestartPolicy.onFailure(2).shouldRetry(exit: 1, retries: 0))
    #expect(!RestartPolicy.onFailure(2).shouldRetry(exit: 1, retries: 2))

    #expect(!RestartPolicy.onFailure(nil).restoreAfterDaemonRestart(manualStop: false))
    #expect(!RestartPolicy.unlessStopped.restoreAfterDaemonRestart(manualStop: true))
    #expect(RestartPolicy.always.restoreAfterDaemonRestart(manualStop: true))
}


// The expected table is independent of the planner's switch. Exercise every
// state even where the public behavior of multiple states is identical.
@Test(arguments: State.allCases, Action.allCases)
func actionMatrix(_ state: State, _ action: Action) throws {
    let expected = try #require(actionExpectations[state]?[action])
    let trial = try Evidence.Trial([Evidence.action(state, action, expected)])
    let actual = Lifecycle.plan(state, action)
    try trial.finish(actual == expected ? .passed : .failed)
    try #require(actual == expected)
}

@Test func allRestartPoliciesDistinguishManualStopAndFailure() throws {
    for (name, normal, failed, afterRestart, afterManual) in [
        ("no", false, false, false, false),
        ("always", true, true, true, true),
        ("unless-stopped", true, true, true, false),
        ("on-failure", false, true, false, false),
        ("on-failure:3", false, true, false, false),
    ] {
        let policy = try RestartPolicy(name)

        #expect(policy.shouldRetry(exit: 0, retries: 0) == normal)
        #expect(policy.shouldRetry(exit: 7, retries: 0) == failed)
        #expect(policy.shouldRetry(exit: nil, retries: 0) == normal)
        #expect(policy.restoreAfterDaemonRestart(manualStop: false) == afterRestart)
        #expect(policy.restoreAfterDaemonRestart(manualStop: true) == afterManual)
    }

    #expect(throws: Problem.self) { try RestartPolicy("on-failure:-2") }
}


@Test(arguments: [UInt64(1), 13, 41, 2026])
func operationSequencesKeepLiveVMsAttachedToStorage(seed: UInt64) throws {
    var random = seed
    var state = State.absent
    var disk = false
    var live = false
    let actions = Action.allCases

    for index in 0..<256 {
        random = random &* 6_364_136_223_846_793_005 &+ 1
        let context = Comment(rawValue: "seed=\(seed), step=\(index), state=\(state)")

        if live && (random >> 60) == 0 {
            state = try #require(Lifecycle.reduce(state, .exited), context)
            live = false
            continue
        }

        let action = actions[Int(random >> 32) % actions.count]
        switch Lifecycle.plan(state, action) {
        case .perform(let steps):
            for step in steps {
                let events: [Event]
                switch step {
                case .prepare:
                    try #require(!disk && !live, context)
                    disk = true
                    events = [.preparing, .prepared]

                case .start:
                    try #require(disk && !live, context)
                    live = true
                    events = [.starting, .started]

                case .exec:
                    try #require(live, context)
                    events = []

                case .stop:
                    try #require(live, context)
                    live = false
                    events = [.stopping, .stopped]

                case .remove:
                    try #require(disk && !live, context)
                    disk = false
                    events = [.removing, .removed]
                }

                for event in events { state = try #require(Lifecycle.reduce(state, event), context) }
            }

        case .reject: break
        case .wait, .reconcile: Issue.record(context)
        }

        #expect((state == .running) == live, context)
        #expect((state != .absent) == disk, context)
    }
}
