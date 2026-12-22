import Domain
import Foundation
import Networking
import Orchestrator

/// The registry and restored state for exactly one project. Mutation order
/// across requests is controlled by the daemon, including image operations.
actor Workspace {
    private let project: String
    private let home: URL
    private let runtime: any Runtime

    private var members: [String: Controller] = [:]

    init(project: String, home: URL, runtime: any Runtime) {
        self.project = project
        self.home = home
        self.runtime = runtime
    }


    private func register(_ name: String) throws -> Controller {
        if let current = members[name] { return current }

        let files = try ContainerFiles(home: home, project: project, service: name)
        let controller = try Controller(files: files, runtime: runtime)
        members[name] = controller
        return controller
    }

    func existing(_ name: String) throws -> Controller {
        guard let member = members[name] else { throw Problem("Unknown service: \(name)") }
        return member
    }


    func restore(_ files: [ContainerFiles]) async throws {
        var saved = [String: Spec]()
        var requests = [Owner: [Attachment]]()

        for file in files {
            let member = try register(file.service)
            guard let spec = await member.restoreSpec else { continue }
            saved[file.service] = spec
            requests[member.owner] = spec.networks
        }

        let order = try ProjectSpec(name: project, services: saved).order(allowMissing: true)
        let reservations = try await runtime.networks.reserve(requests)

        for name in order {
            let member = try existing(name)
            do {
                try await member.restore(reserved: reservations[member.owner])
            } catch {
                FileHandle.standardError.write(Data("Cannot restore \(project)/\(name): \(error)\n".utf8))
            }
        }
    }

    func shutdown() async throws {
        var failure: Error?
        for member in members.values {
            do {
                try await member.shutdown()
            } catch {
                failure = error
            }
        }

        if let failure { throw failure }
    }


    func run(
        _ action: Action,
        specs: [String: Spec]? = nil,
        selected: [String]
    ) async throws -> [ContainerStatus] {
        for name in specs?.keys.sorted() ?? [] {
            _ = try register(name)
        }

        return try await ProjectRunner(runtime: runtime).run(
            action,
            specs: specs,
            selected: selected,
            members: members
        )
    }

    func single(_ name: String, action: Action, spec: Spec?) async throws -> ContainerStatus {
        let member = try register(name)
        try await member.apply(action, spec: spec)
        return await member.status
    }

    func removalCandidates(_ selected: [String], mode: RemoveImages) async -> Set<String> {
        var tags = Set<String>()
        for (name, member) in members where selected.isEmpty || selected.contains(name) {
            if let spec = await member.savedBoot?.spec, mode == .all || spec.generatedTag {
                tags.insert(spec.image)
            }
        }

        return tags
    }


    func status() async -> [ContainerStatus] {
        var result = [ContainerStatus]()
        for member in targets([]) {
            let status = await member.status
            if status.state != .absent { result.append(status) }
        }

        return result
    }

    func targets(_ names: [String]) -> [Controller] {
        members.keys.sorted().filter { names.isEmpty || names.contains($0) }.compactMap { members[$0] }
    }


    func stopAttached(_ identities: [String: UUID]) async throws {
        let current = await status().filter { identities[$0.service] == $0.identity }

        // Empty selection means "all" to the project runner.
        guard !current.isEmpty else { return }
        _ = try await run(.stop, selected: current.map(\.service))
    }
}
