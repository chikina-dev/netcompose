import CaseKinds
import Foundation
import Testing

struct LifecycleMacroTests {
    @Test func launchRulesCompileWithValueTypesAlone() throws {
        let trial = try Evidence.Trial(["compiler/launchRules"])
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let source = root.appendingPathComponent("Sources/Lifecycle/LaunchAssessment.swift")
        // Compile the production rule as its own module. Import just the
        // four value types it shares with the launch and storage adapters.
        let imports = """
            import struct Lifecycle.Record
            import enum Lifecycle.RestartIntent
            @testable import struct Lifecycle.RestartHistory
            @testable import struct Lifecycle.RestartTicket
            """
        let rules = try imports + "\n" + String(contentsOf: source, encoding: .utf8)
        let call = """
            func decide(_ facts: LaunchInput, at instant: ContinuousClock.Instant) -> Bool {
                LaunchAssessment(facts, at: instant).ready
            }
            """
        try checkCompilation(rules + "\n" + call)
        let fabricated = """
            func bypass(_ verdicts: LaunchConditions, at now: ContinuousClock.Instant) -> LaunchAssessment {
                LaunchAssessment(verdicts, at: now)
            }
            """
        try checkCompilation(
            rules + "\n" + fabricated,
            rejecting: [
                "cannot convert value of type 'LaunchConditions' to expected argument type 'LaunchInput'"
            ]
        )
        let forbidden = [
            "DependencySource", "Controller", "OperationScope", "LaunchClaim", "Database", "AppleRuntime",
        ]
        let bypass = forbidden.map { "_ = \($0).self" }.joined(separator: "\n")
        try checkCompilation(
            rules + "\n" + call + "\nfunc bypass() {\n" + bypass + "\n}",
            rejecting: forbidden.map { "cannot find '\($0)' in scope" }
        )
        try trial.finish(.passed)
    }

    private struct Stop: ~Copyable {
        enum Work: Sendable { case persist, retire }
        let pendingWork: [Work]
    }

    private struct Restart {
        enum Work: Sendable { case persist }
        var pendingWork: [Work]
    }

    @WorkGroup
    private struct Sources: ~Copyable {
        let stop: Stop
        var restart: Restart
    }

    @Test func aggregatesEverySourceWithoutConsumingIt() throws {
        let trial = try Evidence.Trial(["compiler/workGroup"])
        var group = Sources(
            stop: Stop(pendingWork: [.persist, .retire]),
            restart: Restart(pendingWork: [.persist])
        )
        let first = group.pendingWork
        try #require(first.count == 3)
        guard case .stop(.persist) = first[0], case .stop(.retire) = first[1],
            case .restart(.persist) = first[2]
        else {
            Issue.record("Wrong source or order")
            return
        }

        group.restart.pendingWork = []
        try #require(group.pendingWork.count == 2)
        try trial.finish(.passed)
    }

    @Test func evidenceAndSourcesRejectUnsupportedDeclarations() throws {
        let trial = try Evidence.Trial(["compiler/lifecycleDeclarations"])
        let valid = """
            import CaseKinds

            @Permit struct Grant: ~Copyable, Sendable { let attempt: Int }
            @Receipt struct Applied: ~Copyable, Sendable { let attempt: Int }
            func apply(_ grant: consuming Grant) -> Applied {
                Applied(attempt: grant.attempt)
            }
            func valid() -> Int {
                let result = apply(Grant(attempt: 1))
                return result.attempt
            }
            """
        let plugins = ["CaseKindMacros"]
        try checkCompilation(valid, plugins: plugins)
        try checkCompilation(
            valid + """

                func invalid(_ grant: consuming Grant) {
                    _ = apply(grant)
                    _ = apply(grant)
                }
                """,
            plugins: plugins,
            rejecting: ["consumed more than once"]
        )

        let cases = [
            ("@Permit struct Bad { let n: Int }", "must explicitly declare ~Copyable"),
            ("@Receipt struct Bad { var n: Int }", "Evidence fields must be immutable"),
            ("@Receipt struct Bad: Decodable { let n: Int }", "cannot be decoded"),
            ("@Receipt struct Bad { let n: Int; init() { n = 0 } }", "one typed stored property"),
            ("@WorkGroup struct Bad { var n: Int { 1 } }", "one typed stored property"),
            ("@WorkGroup struct Bad { var added: Int }", "'Work' is not a member type"),
            ("@WorkGroup struct Bad {}", "at least one field"),
        ]
        for (declaration, reason) in cases {
            try checkCompilation("import CaseKinds\n\(declaration)", plugins: plugins, rejecting: [reason])
        }
        try trial.finish(.passed)
    }

    @Test func aTimerCannotDispatchWithoutAdmission() throws {
        let trial = try Evidence.Trial(["compiler/launchEntry"])
        let header = """
            @_spi(Orchestration) import Lifecycle
            func verify(_ member: Controller, _ ticket: RestartTicket, _ permit: any CommandAuthority,
                        _ scope: LaunchScope) async throws {
            """
        try checkCompilation(
            header + "\nawait PolicyLaunch.retry(member, ticket: ticket, command: permit)\n}"
        )
        try checkCompilation(
            header + """

                    await PolicyLaunch.retry(member, ticket: ticket)
                    try await member.restore()
                    try await member.markRemovalCommitted()
                    try await member.finishRemoval()
                    _ = AllocationReservation()
                    _ = LaunchClaim()
                    scope.routeRestarts { _, _ in }
                }
                """,
            rejecting: [
                "missing argument for parameter 'command'",
                "has no member 'restore'",
                "has no member 'routeRestarts'",
                "has no member 'markRemovalCommitted'",
                "has no member 'finishRemoval'",
                "'AllocationReservation' initializer is inaccessible",
                "'LaunchClaim' initializer is inaccessible",
            ]
        )
        try trial.finish(.passed)
    }

    @Test func coordinatorCanInspectButCannotRewriteTheController() throws {
        let trial = try Evidence.Trial(["compiler/lifecycleBoundary"])
        try checkCompilation(
            """
            import Lifecycle
            func intercept(_ scope: LaunchScope) {
                scope.routeContainerDeadlines { _, _, _ in }
            }
            """,
            rejecting: ["'routeContainerDeadlines' is inaccessible"]
        )

        let header = """
            import Domain
            @_spi(Orchestration) import Lifecycle
            func inspect(_ controller: Controller) async {
            """
        try checkCompilation(header + "\n_ = await controller.status\n}")
        try checkCompilation(
            header + """

                    _ = await controller.lifecycle
                    _ = await controller.network
                    _ = await controller.mutations
                    _ = await controller.machine
                    _ = await controller.activation
                    _ = await controller.restart
                    _ = await controller.stop
                }
                """,
            rejecting: ["lifecycle", "network", "mutations", "machine", "activation", "restart", "stop"]
                .map { "'\($0)' is inaccessible" }
        )
        try trial.finish(.passed)
    }
}


extension LifecycleMacroTests {
    @Test func resultCaptureAndDispatchHaveSeparateAuthority() throws {
        let trial = try Evidence.Trial(["compiler/operationProjection"])
        let binding = """
            func attach(_ key: ResourceKey) -> CandidateWriter {
                CandidateWriter(key)
            }
            """
        try checkCompilation("import Lifecycle\n" + binding, rejecting: ["initializer is inaccessible"])
        try checkCompilation(
            "@_spi(Orchestration) import Lifecycle\n" + binding,
            rejecting: ["initializer is inaccessible"]
        )
        let header = """
            import Foundation
            import Domain
            @_spi(Orchestration) import Lifecycle
            func report(_ store: any OperationJournal, _ reader: any OperationReader, _ request: UUID, _ response: OperationResponse,
                        _ member: Controller, _ receipt: OperationResult) async throws {
            """
        try checkCompilation(
            header + "\n_ = try store.capture(request, response: response)\n_ = try reader.result(request)\n}"
        )
        try checkCompilation(
            header + """

                    _ = try reader.capture(request, response: response)
                    try store.complete(request, result: receipt)
                    try store.scheduleConfirmation(request, project: "other")
                    _ = response.outcomes
                    _ = try JSONDecoder().decode(CandidateStatus.Member.self, from: Data())
                    _ = try await member.dispatchVM()
                }
                """,
            rejecting: [
                "has no member 'capture'",
                "has no member 'complete'",
                "has no member 'scheduleConfirmation'",
                "has no member 'outcomes'",
                "conform to 'Decodable'",
                "'dispatchVM' is inaccessible",
            ]
        )
        try trial.finish(.passed)
    }
}


extension LifecycleMacroTests {
    @Test func memberCompletionRequiresExecutionEvidence() throws {
        let trial = try Evidence.Trial(["compiler/memberEvidence"])
        let header = """
            import Domain
            import Lifecycle
            func check(_ owner: Owner, _ tx: TransactionID, _ target: CandidateMember,
                       _ demand: DiskDeclaration, _ proof: DiskObservation, _ stop: StoppedTarget,
                       _ replacement: ReplacementStop) {
            """
        try checkCompilation(
            header + """
                    _ = ResourceObservation.disk(target, proof)
                    _ = ResourceObservation.container(target, .stopped(stop))
                    _ = ResourceObservation.container(target, .replaced(replacement))
                }
                """
        )
        try checkCompilation(
            header + """
                    _ = ResourceObservation.disk(target, demand)
                    _ = ResourceObservation.container(target, .stopped)
                    _ = ResourceObservation.container(target, .replaced)
                    _ = DiskObservation(owner: owner, id: target.id, transaction: tx, result: .verified)
                }
                """,
            rejecting: [
                "cannot convert value of type 'DiskDeclaration'",
                "member 'stopped' expects argument",
                "member 'replaced' expects argument",
                "'DiskObservation' initializer is inaccessible",
            ]
        )
        try trial.finish(.passed)
    }

    @Test func driversCanOnlyUseTheirOwnOperation() throws {
        let trial = try Evidence.Trial(["compiler/memberPorts"])
        let header = """
            import Domain
            @_spi(Orchestration) import Lifecycle
            @testable import Orchestrator
            func review(_ disk: DiskOwner, _ allocation: AllocationOwner, _ container: ContainerOwner,
                        _ network: Orchestrator.NetworkOwner, _ snapshot: CandidateSnapshot, _ writer: CandidateWriter,
                        _ grant: RetryOverride) async throws {
            """
        try checkCompilation(
            header + """
                    try await network.reconcile(snapshot, using: writer)
                    _ = try await allocation.attachment()
                    _ = try await disk.apply(.verify)
                    _ = try await container.stop()
                }
                """
        )
        try checkCompilation(
            header + """
                    _ = network.storage
                    _ = network.publication
                    _ = network.networks
                    _ = RestorationBudget(explicit: "demo")
                    _ = RestorationBudget(grant)
                    _ = disk.access
                    _ = allocation.access
                    _ = container.access
                    try await disk.stop()
                    try await allocation.stop()
                    try await container.apply(.materialize)
                    _ = try await disk.acquire()
                    _ = try await container.acquire()
                }
                """,
            rejecting: [
                "'NetworkOwner' has no member 'storage'",
                "'NetworkOwner' has no member 'publication'",
                "'NetworkOwner' has no member 'networks'",
                "no exact matches in call to initializer",
                "'RestorationBudget' initializer is inaccessible",
                "'access' is inaccessible",
                "'DiskOwner' has no member 'stop'",
                "'AllocationOwner' has no member 'stop'",
                "'ContainerOwner' has no member 'apply'",
                "'DiskOwner' has no member 'acquire'",
                "'ContainerOwner' has no member 'acquire'",
            ]
        )
        try trial.finish(.passed)
    }
}


extension LifecycleMacroTests {
    @Test func intakeAndEvidenceHaveDisjointWriters() throws {
        let trial = try Evidence.Trial(["compiler/intakeBoundaries"])
        let header = """
            import Domain
            import Foundation
            import NetworkAPI
            import Lifecycle
            func review(_ incoming: any CommandIntake, _ intake: any ProjectIntake,
                        _ journal: any ProjectJournal, _ stop: any StopStore,
                        _ submission: borrowing StopSubmission, _ network: any NetworkObservation,
                        _ tx: TransactionID, _ response: OperationResponse) async throws {
            """
        try checkCompilation(
            header + """

                    try incoming.check()
                    _ = try journal.candidate(tx)
                    _ = try await network.readOnlySnapshot()
                }
                """
        )
        try checkCompilation(
            header + """

                    _ = incoming.beginDelivery
                    _ = intake.beginWithdrawal
                    _ = journal.beginStarts
                    _ = stop.acceptStop
                    _ = network.perform
                    response.completedSession = UUID()
                }
                """,
            rejecting: [
                "has no member 'beginDelivery'",
                "has no member 'beginWithdrawal'",
                "has no member 'beginStarts'",
                "has no member 'acceptStop'",
                "has no member 'perform'",
                "'completedSession' setter is inaccessible",
            ]
        )
        try trial.finish(.passed)
    }
}


extension LifecycleMacroTests {
    @Test func projectOperationsRequireTheirAssignedRole() throws {
        let trial = try Evidence.Trial(["compiler/assignedProject"])
        let header = """
            import Domain
            import Foundation
            @_spi(Orchestration) import Lifecycle
            import NetworkAPI
            func check(_ controller: Controller, _ intake: any ProjectIntake, _ journal: any ProjectJournal,
                       _ snapshot: CandidateSnapshot, _ writer: CandidateWriter, _ inputs: DecisionInputs,
                       _ change: NetworkChange, _ service: any NetworkService,
                       _ registration: consuming CandidateIntake.Registration, _ work: Work, _ stored: RemoteAbort) async throws {
            """
        try checkCompilation(
            header + """

                    _ = try controller.pendingNetworkAbort()
                    try await inputs.reconcile(snapshot, using: writer)
                }
                """
        )
        try checkCompilation(
            header + """

                    try journal.beginWithdrawal(snapshot.request.id, failure: nil)
                    _ = controller.projectIntake
                    _ = controller.journal
                    _ = controller.networkStore
                    try await inputs.reconcile(snapshot)
                    try journal.adoptRemoteAbort(stored)
                    _ = AbortAdoption(stored)
                    _ = CandidateIntake.Registration(nil)
                    _ = CandidateIntake(work, submitted: nil)
                    _ = try intake.begin(change, intent: nil, declaration: nil, registration: registration)
                    try await Reconciler.cancel(change, storage: journal, networks: service)
                }
                """,
            rejecting: [
                "expected argument type 'WithdrawalPermit'",
                "'projectIntake' is inaccessible", "'journal' is inaccessible",
                "'networkStore' is inaccessible",
                "expected argument type 'AbortAdoption'", "'AbortAdoption' initializer is inaccessible",
                "missing argument for parameter 'using'",
                "'nil' is not compatible with expected argument type 'ProjectIntent'",
                "'CandidateIntake.Registration' initializer is inaccessible",
                "'CandidateIntake' initializer is inaccessible",
                "'cancel' is inaccessible",
            ]
        )
        try trial.finish(.passed)
    }
}


extension LifecycleMacroTests {
    @Test func diskAndNetworkEffectsRequireDelivery() throws {
        let trial = try Evidence.Trial(["compiler/diskAndNetworkDelivery"])
        let header = """
            import Domain
            import NetworkAPI
            @_spi(Orchestration) import Lifecycle
            func check(_ files: any DiskStore, _ record: Record, _ storage: any NetworkPreparationStore,
                       _ change: inout NetworkChange, _ network: any NetworkService,
                       _ input: CandidateSnapshot, _ writer: CandidateWriter,
                       _ catalog: any ImageRemovalCatalog, _ pending: borrowing PendingImageRemoval,
                       _ session: NetworkSession, _ snapshot: NetworkSnapshot) async throws {
            """
        try checkCompilation(
            header + """

                    _ = try files.logsPending(record.id)
                    _ = try await NetworkResource(network).prepare(input, using: writer, storage: storage)
                }
                """
        )
        try checkCompilation(
            header + """

                    _ = try await session.establish { _ in snapshot }
                    _ = ImageRemovalPermit(pending, protected: [])
                    _ = try files.checkpointLogs(record)
                    try files.restoreLogs(record.id)
                    try files.remove(record)
                    _ = try StorageLifecycle.remove(record, from: files)
                    _ = try await NetworkResource(network).prepare(input, storage: storage)
                    _ = try await NetworkCoordinator.prepare(&change, networks: network, storage: storage)
                }
                """,
            rejecting: [
                "'establish' is inaccessible",
                "'ImageRemovalPermit' initializer is inaccessible",
                "expected argument type 'LogCapture'", "expected argument type 'LogRollback'",
                "expected argument type 'DiskRemovalPermit'", "'remove' is inaccessible",
                "missing argument for parameter 'using'", "'prepare' is inaccessible",
            ]
        )
        try trial.finish(.passed)
    }
}
