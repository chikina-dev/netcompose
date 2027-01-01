import Testing

@Test func continuityAuthorityRequiresTheIssuingOwner() throws {
    let trial = try Evidence.Trial(["compiler/continuityAuthority"])
    func compile(_ body: String, rejecting diagnostics: [String] = []) throws {
        try checkCompilation(
            """
            import Domain
            import Foundation
            import NetworkAPI
            @_spi(Orchestration) import Lifecycle
            import Orchestrator

            struct Replay: ClientCommand {
                let project: String
                let service: String
                let command: ServiceCommand
                let identities: [String: UUID]?
            }

            func check<Work: CandidateWork>(
                _ home: PreparedHome, _ store: any LifecycleStorage, _ id: ContainerID,
                _ launches: LaunchScope, _ candidate: ResourceKey, _ work: Work,
                _ publication: OperationResponse, _ session: UUID, _ identities: [String: UUID],
                _ key: RetiredDiskKey
            ) async throws {
                let files = try store.files(project: "demo", service: "app")
                let prior = try files.restartHistory(id)
                let queue = launches.resources
                let disks = files.disks
                let fence = CancellationFence()
                \(body)
            }
            """,
            rejecting: diagnostics
        )
    }

    try checkCompilation(
        """
        import NetworkAPI
        import Lifecycle
        struct Detached: NetworkAccess {
            let networkService: any NetworkService
        }
        """,
        rejecting: ["does not conform to protocol 'NetworkAccess'"]
    )

    try compile(
        """
        _ = home.storage
        _ = try files.restartIntent(id)
        if let saved = try store.pendingRequest(session) {
            let replay = Replay(project: saved.project, service: saved.service, command: saved.command, identities: nil)
            _ = try store.pendingDecisionRetry(replay)
        }
        _ = prior.dispatched
        _ = try files.allocationWait(id)
        _ = try await queue.submit(work, as: .scan(session), cancellation: fence)
        _ = publication.identities
        try store.verifyForegroundPublication(session, identities: identities)
        _ = try disks.inventoryForCleanup()
        """
    )
    try compile(
        """
        _ = PreparedHome(storage: store, projects: [:], inherit: { [:] })
        _ = try store.startupDecisions()
        func raw(_ network: any NetworkService) async throws {
            try await network.perform(.commit(TransactionID()))
            if let release = try files.pendingRelease() {
                let driver = files.retirement(release, using: network)
                try await driver.deliver(observed: NetworkSnapshot(instance: InstanceID()))
            }
        }
        _ = home.decisionDelivery
        _ = home.decisions
        _ = try files.acceptRestart(NetworkChange(project: "demo", requests: [:]), expecting: prior, intent: nil, submission: nil)
        _ = DecisionIntake(store: store)
        if let saved = try store.pendingRequest(session), let delivery = try store.pendingDecisionRetry(saved) {
            let replay = Replay(project: saved.project, service: saved.service, command: saved.command, identities: nil)
            _ = try delivery.accept(replay, in: store, notifying: nil)
            _ = try delivery.accept(saved, in: store, notifying: nil)
        }
        try files.resolveRestart(id, attempt: session)
        try files.cancelRestart(id, request: TransactionID())
        let decoded = try JSONDecoder().decode(ExitUpdate.self, from: Data())
        _ = try files.saveExit(decoded)
        try files.handoffExit(decoded)
        try files.storeRestartHistory(prior.resuming(attempt: UUID()), replacing: prior, for: id)
        try files.finishAllocationRecovery(id)
        _ = try await queue.submitCandidates([(candidate, work)], cancellation: fence)
        _ = try publication.completing(session, matching: identities)
        try disks.reclaim(key, automatic: false, clock: ContinuousClock())
        """,
        rejecting: [
            "'PreparedHome' initializer is inaccessible",
            "has no member 'startupDecisions'",
            "'perform' is inaccessible",
            "argument passed to call that takes no arguments",
            "'decisionDelivery' is inaccessible",
            "'decisions' is inaccessible",
            "has no member 'acceptRestart'",
            "'DecisionIntake' initializer is inaccessible",
            "has no member 'accept'",
            "has no member 'resolveRestart'",
            "has no member 'cancelRestart'",
            "expected argument type 'ObservedExit'",
            "has no member 'storeRestartHistory'",
            "expected argument type 'InactiveAllocation'",
            "missing argument for parameter 'using'",
            "has no member 'completing'",
            "extra arguments at positions #2, #3 in call",
            "missing argument for parameter 'under'",
        ]
    )
    try trial.finish(.passed)
}


@Test func recoveryCannotChooseToCompletePublication() throws {
    let trial = try Evidence.Trial(["compiler/publicationAuthority"])
    let source = """
        import Domain
        import NetworkAPI
        @_spi(Orchestration) import Lifecycle

        func review(_ confirmation: ConfirmedCommit, _ members: [Controller],
                    _ network: any NetworkService, _ journal: any ProjectJournal) async throws {
        """
    try checkCompilation(
        source + """
                try await Controller.publishRecovered(confirmation, among: members, networks: network)
            }
            """
    )
    try checkCompilation(
        source + """
                try await Controller.publishRecovered(confirmation, among: members, networks: network, completing: true)
                try await Controller.publishBatch(confirmation, among: members, networks: network, disposition: .finish)
                _ = try PublicationProof(confirmation, evidence: [], disposition: .finish)
            }
            """,
        rejecting: [
            "extra argument 'completing' in call",
            "'publishBatch' is inaccessible",
            "'PublicationProof' initializer is inaccessible",
        ]
    )
    try trial.finish(.passed)
}
