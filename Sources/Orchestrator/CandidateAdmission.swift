import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

enum AdmittedSelection: Sendable {
    case unchanged([ContainerStatus])
    case project(ProjectResources)
    case services(ServiceCandidates)
    case stop(StopReconciliation)

    func result() async throws -> [ContainerStatus] {
        switch self {
        case .unchanged(let values): return values
        case .services(let candidates): return try await candidates.result()
        case .project(let candidate): return try await candidate.result()
        case .stop(let stops): return try await stops.converge()
        }
    }
}

private enum CandidateSurvey {
    static func admitService(
        _ work: [Work],
        first: Work,
        intake: CandidateIntake,
        intents: [ProjectIntent],
        survey: NetworkSurvey
    ) async throws -> [NetworkChange] {
        var targets = [String: ContainerID]()
        for item in work {
            guard let record = item.change.prior,
                targets.updateValue(record.id, forKey: record.service) == nil
            else { throw Problem("Missing or duplicate service") }
            try await item.controller.verifyStorage()
        }

        let restart = first.change.action == .restart
        let proposal: RestartSubmission?
        if restart {
            proposal = try await first.controller.prepareRestart(first, targets: targets, intake: intake)
        } else {
            proposal = nil
        }
        let connected = work.filter {
            restart && $0.change.reservation == nil && $0.change.boot?.spec.networks.isEmpty == false
        }
        if !connected.isEmpty {
            let snapshot = try await survey.converge(on: first.controller.launches.resources)
            for item in connected { try await item.controller.validateRestart(in: snapshot) }
        }

        try first.command?.check()
        if let proposal { return try proposal.acceptServices(intents) }
        return try intake.starts(intents)
    }

    static func admitProject(
        _ work: [Work],
        intent: ProjectIntent,
        intake: CandidateIntake,
        survey: NetworkSurvey,
        excluding: [String: Set<String>] = [:],
        update: NetworkReservations? = nil,
        retireProject: Bool = false,
        foreground: Bool = false
    ) async throws -> NetworkChange {
        for item in work {
            if item.change.steps.contains(.start) { try await item.controller.verifyStorage() }
            if item.change.steps.contains(.remove) { try await item.controller.verifyRemoval() }
        }

        guard let first = work.first else { throw Problem("Missing project") }
        var removing = [Lease]()
        if first.change.action == .down {
            for item in work {
                if let lease = await item.controller.currentLease(), !lease.links.isEmpty {
                    removing.append(lease)
                }
            }
        }

        var retiring = [Owner: NetworkBinding]()
        if !removing.isEmpty {
            let state = try await survey.converge(on: first.controller.launches.resources)
            for lease in removing {
                if let binding = state.bindings[lease.owner] {
                    retiring[lease.owner] = binding
                }
            }
            for lease in removing where state.leases[lease.owner] != lease {
                throw Problem(
                    "Expired network lease for \(lease.owner.service). Check system status and stop affected VMs."
                )
            }
        }

        var change = NetworkChange(
            project: first.change.owner.project,
            requests: [:],
            excluding: excluding,
            subnets: update.map { Set($0.subnets.values) },
            removing: removing,
            retireProject: retireProject
        )
        if !retiring.isEmpty { change.retiringBindings = retiring }
        return try intake.group(intent, change: change, declaration: update)
    }
}


extension ProjectResources {
    static func submit(
        _ work: [Work],
        networks: any NetworkService,
        submission: SubmittedCommand<CommandPermit>,
        excluding: [String: Set<String>] = [:],
        update: NetworkReservations? = nil,
        retireProject: Bool = false,
        foreground: Bool = false
    ) async throws -> AdmittedSelection {
        guard !work.isEmpty else { return .unchanged([]) }
        return try await accept(
            work,
            intake: submission.intake(for: work),
            networks: networks,
            excluding: excluding,
            update: update,
            retireProject: retireProject,
            foreground: foreground
        )
    }

    private static func accept(
        _ work: [Work],
        intake: CandidateIntake,
        networks: any NetworkService,
        excluding: [String: Set<String>] = [:],
        update: NetworkReservations? = nil,
        retireProject: Bool = false,
        foreground: Bool = false
    ) async throws -> AdmittedSelection {
        guard let first = work.first else { return .unchanged([]) }
        var previous = [String: ProjectIntent.Predecessor]()
        for item in work {
            previous[item.change.owner.service] = try await item.controller.predecessor(for: item)
        }
        let assignment = try CandidateAssignment(queue: first.controller.launches.resources, work: work)
        let intent = try ProjectIntent(
            work,
            foreground: foreground,
            predecessors: previous,
            assignment: assignment
        )

        let admission: AdmittedSelection
        switch intent.action {
        case .up, .down:
            do {
                let request = try await CandidateSurvey.admitProject(
                    work,
                    intent: intent,
                    intake: intake,
                    survey: NetworkSurvey(networks: networks),
                    excluding: excluding,
                    update: update,
                    retireProject: retireProject
                )
                admission = .project(
                    try ProjectResources(
                        intent,
                        assignment: assignment,
                        request: request,
                        work: work,
                        network: networks,
                        excluding: excluding
                    )
                )
            } catch let failure as RemovalIntakeFailure where intent.action == .down {
                return .stop(try await StopReconciliation.interruptedRemoval(work, failure: failure))
            }
        case .start, .restart:
            let intents = try work.map { item in
                try ProjectIntent(
                    [item],
                    foreground: false,
                    predecessors: previous.filter { $0.key == item.change.owner.service },
                    assignment: assignment
                )
            }
            let requests = try await CandidateSurvey.admitService(
                work,
                first: first,
                intake: intake,
                intents: intents,
                survey: NetworkSurvey(networks: networks)
            )
            let projects = try work.indices.map { index in
                let name = work[index].change.owner.service
                return try ProjectResources(
                    intents[index],
                    assignment: assignment,
                    request: requests[index],
                    work: [work[index]],
                    network: networks,
                    excluding: intent.protectedAddresses(for: name, additional: excluding)
                )
            }
            admission =
                projects.count == 1
                ? .project(projects[0]) : .services(try ServiceCandidates(projects, intent))
        case .stop:
            return .stop(try StopReconciliation.admit(work, command: first.command))
        case .exec: throw Problem("Exec cannot change lifecycle state")
        }

        first.command?.didAccept()
        for item in work {
            if let predecessor = previous[item.change.owner.service] {
                try await item.controller.adoptServiceHead(predecessor, using: item.permit)
            }
        }
        return admission
    }
}

extension ProjectResources {
    static func admitRestoration(
        _ member: Controller,
        attempt: RestorationAttempt,
        interrupted: Set<ContainerID>,
        sources: [String: DependencySource] = [:]
    ) async throws -> ProjectResources? {
        do {
            let admission = try await Controller.withMutations([member]) { slots -> AdmittedSelection? in
                let permit = try slots.permit(for: member)
                guard
                    let intake = try await member.restorationClaim(
                        attempt,
                        interrupted: interrupted,
                        using: permit
                    ),
                    var item = try await member.memberDemand(.start, spec: nil, using: permit)
                else { return nil }
                item.dependencies = sources
                return try await ProjectResources.accept(
                    [item],
                    intake: intake,
                    networks: member.networkService
                )
            }
            guard case .project(let candidate) = admission else {
                await member.releaseRestoration(attempt)
                return nil
            }
            return candidate
        } catch {
            await member.releaseRestoration(attempt)
            throw error
        }
    }
}
