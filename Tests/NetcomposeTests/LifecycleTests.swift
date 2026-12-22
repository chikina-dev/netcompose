import Domain
import Testing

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
    let keep = Plan.perform([])
    let create = Plan.perform([.prepare, .start])
    let start = Plan.perform([.start])
    let stop = Plan.perform([.stop])
    let restart = Plan.perform([.stop, .start])
    let exec = Plan.perform([.exec])
    let remove = Plan.perform([.remove])
    let stopAndRemove = Plan.perform([.stop, .remove])

    let inactive: [Action: Plan] = [
        .up: start, .start: start, .stop: keep,
        .restart: start, .exec: .reject, .down: remove,
    ]
    let busy: [Action: Plan] = [
        .up: .wait, .start: .wait, .stop: .wait,
        .restart: .wait, .exec: .reject, .down: .wait,
    ]

    let rows: [State: [Action: Plan]] = [
        .absent: [
            .up: create, .start: .reject, .stop: keep,
            .restart: .reject, .exec: .reject, .down: keep,
        ],

        .creating: busy,
        .created: inactive,
        .starting: busy,

        .running: [
            .up: keep, .start: keep, .stop: stop,
            .restart: restart, .exec: exec, .down: stopAndRemove,
        ],

        .stopping: busy,
        .stopped: inactive,
        .exited: inactive,
        .removing: busy,

        .failed: [
            .up: .reconcile, .start: .reject, .stop: .reconcile,
            .restart: .reject, .exec: .reject, .down: .reconcile,
        ],
    ]

    let expected = try #require(rows[state]?[action])
    #expect(Lifecycle.plan(state, action) == expected)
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
