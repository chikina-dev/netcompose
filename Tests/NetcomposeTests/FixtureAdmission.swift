import Domain
import Foundation
import NetworkAPI

@_spi(Orchestration) @testable import Lifecycle
@testable import Orchestrator

/// Test setups may start below the daemon. These adapters cannot be
/// used to prove that the production listener admitted a command.
extension Workspace {
    func run(
        _ action: Action,
        specs: [String: Spec]? = nil,
        selected: [String],
        source: ProjectAdmission.Source = .compose(),
        permit: CommandPermit? = nil
    ) async throws -> [ContainerStatus] {
        let registered = try await registerPrepared(
            action,
            specs: specs,
            selected: selected,
            source: source,
            submission: SubmittedCommand(permit: permit)
        )
        let outcome: Result<[ContainerStatus], Error>
        do { outcome = .success(try await registered.selection.result()) } catch { outcome = .failure(error) }
        return try await reflect(outcome, registration: registered)
    }


    func registerChange(
        _ action: Action,
        specs: [String: Spec]?,
        selected: [String],
        source: ProjectAdmission.Source
    ) async throws -> Registration {
        try await registerPrepared(
            action,
            specs: specs,
            selected: selected,
            source: source,
            submission: SubmittedCommand(permit: nil)
        )
    }

    func single(
        _ name: String,
        action: Action,
        spec: Spec?,
        permit: CommandPermit? = nil
    ) async throws -> ContainerStatus {
        if action == .restart {
            let states = try await run(.restart, selected: [name], source: .standalone, permit: permit)
            guard let result = states.first(where: { $0.service == name }) else {
                throw Problem("Missing restart result for \(name)")
            }
            return result
        }
        if action == .up, let spec {
            let states = try await run(
                .up,
                specs: [name: spec],
                selected: [name],
                source: .standalone,
                permit: permit
            )
            guard let result = states.first(where: { $0.service == name }) else {
                throw Problem("Missing launch result for \(name)")
            }
            return result
        }

        let member = try existing(name)
        try await ProjectResources.single(member, action: action, spec: spec, command: permit)
        return await member.status
    }


}

extension ProjectAdmission {
    func submit(
        _ action: Action,
        specs: [String: Spec]?,
        selected: [String],
        members: [String: Controller],
        source: Source = .compose(),
        command: CommandPermit? = nil
    ) async throws -> [ContainerStatus] {
        let registered = try await admit(
            action,
            specs: specs,
            selected: selected,
            members: members,
            source: source,
            submission: SubmittedCommand(permit: command)
        )
        let results = try await registered.selection.result()
        try registered.targets.verify(results) { $0 }
        return results
    }


}

extension ProjectResources {
    static func submit(_ work: [Work], networks: any NetworkService) async throws -> AdmittedSelection {
        try await submit(work, networks: networks, submission: SubmittedCommand(permit: nil))
    }

    static func single(
        _ member: Controller,
        action: Action,
        spec: Spec? = nil,
        command: (any CommandAuthority)? = nil
    ) async throws {
        try await member.serializeSubmission {
            try await NetworkPrerequisites.review([member], before: action, command: command)
            let admission = try await Controller.withMutations([member]) { slots -> AdmittedSelection in
                try command?.check()
                if let item = try await member.memberDemand(
                    action,
                    spec: spec,
                    using: slots.permit(for: member),
                    command: command
                ) {
                    return try await ProjectResources.submit([item], networks: member.networkService)
                }
                return .unchanged([])
            }
            _ = try await admission.result()
        }
    }


}
