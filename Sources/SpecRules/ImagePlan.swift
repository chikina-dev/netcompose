import Domain

public enum ImageJob: Equatable, Sendable {
    case pull(String, fallback: BuildRecipe?)
    case build(BuildRecipe, [String], noCache: Bool)
}


/// Group by tag to decide acquisition policy, then by recipe to share builds.
public struct ImagePlan {
    package let generatedOwners: [String: String]
    package let jobs: [ImageJob]

    public static func validate(_ project: ProjectSpec) throws {
        _ = try targets(project, ids: project.services.keys.sorted())
    }

    public static func jobs(
        _ project: ProjectSpec,
        intent: ImageIntent,
        selected: [String] = [],
        cached: Set<String>
    ) throws -> [ImageJob] {
        try ImagePlan(project, intent: intent, selected: selected, cached: cached).jobs
    }

    package init(_ project: ProjectSpec, intent: ImageIntent, selected: [String], cached: Set<String>) throws
    {
        let ids: [String]
        switch intent {
        case .up: ids = try project.order(roots: selected)
        case .build, .pull: ids = selected.isEmpty ? project.services.keys.sorted() : selected.sorted()
        }

        var builds = [BuildRecipe: [String]]()
        var pulls = [ImageJob]()

        var owners = [String: String]()
        for target in try Self.targets(project, ids: ids) {
            if case .pull = intent, target.owner != nil { continue }
            owners[target.tag] = target.owner
            switch try target.acquisition(intent, cached: cached.contains(target.tag)) {
            case .reuse: continue
            case .build(let recipe): builds[recipe, default: []].append(target.tag)
            case .pull(let fallback): pulls.append(.pull(target.tag, fallback: fallback))
            }
        }

        let noCache: Bool
        if case .build(let value) = intent {
            noCache = value
        } else {
            noCache = false
        }

        let shared = builds.sorted { $0.value[0] < $1.value[0] }.map {
            ImageJob.build($0.key, $0.value, noCache: noCache)
        }

        jobs = pulls + shared
        generatedOwners = owners
    }


    private static func targets(_ project: ProjectSpec, ids: [String]) throws -> [Target] {
        var byTag = [String: [String]]()
        for id in ids {
            guard let spec = project.services[id] else { throw Problem("Unknown service: \(id)") }
            byTag[spec.image, default: []].append(id)
        }

        // A selected peer can reference the producer's implicit tag without
        // depending on its running container. Include the producer's recipe only.
        var producers = [String: String]()
        for (id, spec) in project.services where spec.generatedTag && byTag[spec.image] != nil {
            guard producers.updateValue(id, forKey: spec.image) == nil else {
                throw Problem("Multiple implicit owners for \(spec.image)")
            }
        }

        return try byTag.keys.sorted().map { tag in
            var consumers = byTag[tag] ?? []
            let producer = producers[tag]
            if let producer, !consumers.contains(producer) { consumers.append(producer) }
            let recipes = Set(consumers.compactMap { project.sources[$0]?.build })
            guard recipes.count <= 1 else {
                throw Problem("Different build inputs target the same image: \(tag)")
            }

            let policies = Set(consumers.compactMap { project.sources[$0]?.policy })
            for id in consumers where project.sources[id]?.policy == .build {
                guard producer != nil || project.sources[id]?.build != nil else {
                    throw Problem("pull_policy build requires build")
                }
            }
            if policies.contains(.always)
                && (producer != nil || policies.contains(.never) || policies.contains(.build))
            {
                throw Problem("Conflicting pull policies for \(tag)")
            }

            return Target(
                tag: tag,
                recipe: recipes.first,
                owner: producer.map { "\(project.name)/\($0)" },
                policies: policies
            )
        }
    }
}


private enum Acquisition {
    case reuse
    case build(BuildRecipe)
    case pull(fallback: BuildRecipe?)
}

private struct Target {
    let tag: String
    let recipe: BuildRecipe?
    let owner: String?
    let policies: Set<PullPolicy>

    func acquisition(_ intent: ImageIntent, cached: Bool) throws -> Acquisition {
        switch intent {
        case .build: return recipe.map(Acquisition.build) ?? .reuse

        case .pull:
            if policies.contains(.never) || policies.contains(.build) { return .reuse }
            return .pull(fallback: nil)

        case .up(let force):
            if let recipe, force || policies.contains(.build) { return .build(recipe) }

            if policies.contains(.never) {
                guard cached else { throw Problem("Missing local image \(tag) (pull_policy: never)") }
                return .reuse
            }

            if owner != nil, let recipe { return cached ? .reuse : .build(recipe) }
            if policies.contains(.always) { return .pull(fallback: nil) }
            return !cached || tag.hasSuffix(":latest") ? .pull(fallback: recipe) : .reuse
        }
    }
}
