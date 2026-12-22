import Domain
import Foundation
import Images
import LocalAPI
import Orchestrator

actor Daemon {
    private let home: URL
    private let catalog: ImageCatalog
    private let runtime: any Runtime

    private var workspaces = [String: Workspace]()
    private var closing = false

    private var queues = [Resource: [CheckedContinuation<Void, Never>]]()

    init(home: URL, runtime: any Runtime, catalog: ImageCatalog) {
        self.home = home
        self.runtime = runtime
        self.catalog = catalog
    }

    private func workspace(_ name: String) -> Workspace {
        if let existing = workspaces[name] { return existing }

        let workspace = Workspace(project: name, home: home, runtime: runtime)
        workspaces[name] = workspace
        return workspace
    }


    func restore() async throws {
        let projects = Dictionary(grouping: try ContainerFiles.existing(in: home), by: \.project)

        for name in projects.keys.sorted() {
            do {
                try await workspace(name).restore(projects[name] ?? [])
            } catch {
                FileHandle.standardError.write(Data("Cannot restore project \(name): \(error)\n".utf8))
            }
        }
    }

    func shutdown() async throws {
        closing = true

        for key in Array(queues.keys) {
            await enter(key)
            leave(key)
        }

        var failure: Error?
        for project in workspaces.values {
            do {
                try await project.shutdown()
            } catch {
                failure = error
            }
        }

        if let failure { throw failure }
    }


    func handle(_ request: Request) async -> Output {
        guard !closing else { return Output(code: 1, stderr: "Daemon shutting down\n") }

        let resources = Resource.required(by: request)
        for resource in resources {
            await enter(resource)
        }
        defer {
            for resource in resources.reversed() { leave(resource) }
        }

        do {
            guard !closing else { throw Problem("Daemon shutting down") }
            return try await dispatch(request)
        } catch {
            return Output(code: 1, stderr: "netcompose: \(error)\n")
        }
    }

    private func dispatch(_ request: Request) async throws -> Output {
        switch request.command {
        case .imageList:
            return try await Reports.lines(["IMAGE\tDIGEST"] + catalog.list())

        case .loadImage(let path):
            return try await Reports.lines(catalog.load(URL(fileURLWithPath: path)).map { "Loaded " + $0 })

        case .prepareImages(let definition, let intent, let selected):
            return try await Reports.lines(catalog.prepare(definition, intent: intent, selected: selected))


        case .up(let definition, let selected, let build):
            guard request.project == definition.name else { throw Problem("Inconsistent project identifier") }

            let prepared = try await catalog.prepare(
                definition,
                intent: .up(build: build),
                selected: selected
            )

            let states = try await workspace(request.project).run(
                .up,
                specs: definition.services,
                selected: selected
            )

            return Reports.changes(states, before: prepared)

        case .down(let selected, let mode):
            let project = workspace(request.project)
            let tags = await project.removalCandidates(selected, mode: mode)

            let states = try await project.run(.down, selected: selected)
            guard !tags.isEmpty else { return Reports.changes(states) }

            let protected = try Set(ContainerFiles.existing(in: home).compactMap { try $0.savedImage() })
            let removed = try await catalog.remove(tags, protecting: protected)

            return Reports.changes(states, after: removed)

        case .project(let action, let specs, let selected):
            let states = try await workspace(request.project).run(action, specs: specs, selected: selected)
            return Reports.changes(states)

        case .lifecycle(let action, let spec):
            let result = try await workspace(request.project).single(
                request.service,
                action: action,
                spec: spec
            )
            return Reports.changes([result])


        case .interfaces(let names, let network, let quiet):
            let targets = await workspace(request.project).targets(names)
            return try await Reports.interfaces(targets, network: network, quiet: quiet)

        case .status:
            return await Reports.status(workspace(request.project).status())


        case .detached(let args):
            let member = try await workspace(request.project).existing(request.service)
            return try await Output(code: member.execute(args, mode: .detached))

        case .exec(let args):
            return try await workspace(request.project).existing(request.service).exec(args)

        case .execute, .logs:
            throw Problem("A stream is required")
        }
    }


    func stream(_ request: Request, io: SessionIO) async -> Int32 {
        do {
            guard !closing else { throw Problem("Daemon shutting down") }
            let project = workspace(request.project)

            switch request.command {
            case .execute(let args, let interactive, let tty):
                let input: Execution.Input = tty ? .terminal : interactive ? .pipe : .none
                return try await project.existing(request.service).execute(
                    args,
                    mode: .attached(io, input: input)
                )

            case .logs(let names, let follow, let attached):
                let session = try await LogSession(
                    workspace: project,
                    services: names,
                    matching: request.identities
                )

                do {
                    try await session.send(to: io, follow: follow)
                } catch {
                    if !attached || !io.disconnected { throw error }
                }

                if attached && io.disconnected {
                    let key = Resource.project(request.project)
                    await enter(key)
                    defer { leave(key) }

                    if !closing { try await project.stopAttached(session.identities) }
                }
                return 0

            default: throw Problem("Invalid stream request")
            }
        } catch {
            try? io.write(Data("netcompose: \(error)\n".utf8), true)
            return 1
        }
    }


    // Actor reentrancy permits unrelated work while a VM is starting. Acquire
    // project before images, and keep publication serialized through unpack.
    private enum Resource: Hashable {
        case project(String)
        case images

        static func required(by request: Request) -> [Resource] {
            let project = Resource.project(request.project)

            switch request.command {
            case .imageList, .loadImage, .prepareImages: return [.images]
            case .up, .down: return [project, .images]
            case .project(let action, _, _), .lifecycle(let action, _):
                return action == .up ? [project, .images] : [project]
            case .status, .exec, .execute, .detached, .logs, .interfaces: return []
            }
        }
    }


    private func enter(_ key: Resource) async {
        if queues[key] == nil {
            queues[key] = []
            return
        }

        await withCheckedContinuation { queues[key, default: []].append($0) }
    }

    private func leave(_ key: Resource) {
        if queues[key]?.isEmpty == false {
            queues[key]?.removeFirst().resume()
        } else {
            queues.removeValue(forKey: key)
        }
    }
}
