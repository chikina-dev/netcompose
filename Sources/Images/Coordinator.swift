import Domain

public enum ImageJob: Equatable, Sendable {
    case pull(String, fallback: BuildRecipe?)
    case build(BuildRecipe, [String], noCache: Bool)
}


/// Group by tag to decide acquisition policy, then by recipe to share builds.
public enum ImagePlan {
    public static func validate(_ project: ProjectSpec) throws {
        _ = try targets(project, ids: project.services.keys.sorted())
    }

    public static func jobs(
        _ project: ProjectSpec,
        intent: ImageIntent,
        selected: [String] = [],
        cached: Set<String>
    ) throws -> [ImageJob] {
        let ids: [String]
        switch intent {
        case .up: ids = try project.order(roots: selected)
        case .build, .pull: ids = selected.isEmpty ? project.services.keys.sorted() : selected.sorted()
        }

        var builds = [BuildRecipe: [String]]()
        var pulls = [ImageJob]()

        for target in try targets(project, ids: ids) {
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

        return pulls + shared
    }


    private static func targets(_ project: ProjectSpec, ids: [String]) throws -> [Target] {
        var byTag = [String: [String]]()
        for id in ids {
            guard let spec = project.services[id] else { throw Problem("Unknown service: \(id)") }
            byTag[spec.image, default: []].append(id)
        }

        return try byTag.keys.sorted().map { tag in
            let consumers = byTag[tag] ?? []
            let recipes = Set(consumers.compactMap { project.sources[$0]?.build })
            guard recipes.count <= 1 else {
                throw Problem("Different build inputs target the same image: \(tag)")
            }

            return Target(
                tag: tag,
                recipe: recipes.first,
                generated: consumers.allSatisfy { project.services[$0]?.generatedTag == true },
                policies: Set(consumers.compactMap { project.sources[$0]?.policy })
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
    let generated: Bool
    let policies: Set<PullPolicy>

    func acquisition(_ intent: ImageIntent, cached: Bool) throws -> Acquisition {
        switch intent {
        case .build: return recipe.map(Acquisition.build) ?? .reuse

        case .pull:
            if generated || policies.contains(.never) || policies.contains(.build) { return .reuse }
            return .pull(fallback: nil)

        case .up(let force):
            if let recipe, force || policies.contains(.build) { return .build(recipe) }

            if policies.contains(.never) {
                guard !policies.contains(.always) else {
                    throw Problem("Conflicting pull policies for \(tag)")
                }
                guard cached else { throw Problem("Missing local image \(tag) (pull_policy: never)") }
                return .reuse
            }

            if generated, let recipe { return cached ? .reuse : .build(recipe) }
            if policies.contains(.always) { return .pull(fallback: nil) }
            return !cached || tag.hasSuffix(":latest") ? .pull(fallback: recipe) : .reuse
        }
    }
}


/// A transaction owns an unpublished set of candidates. Returning nil from
/// fetch means the requested manifest was missing, never a transport error.
public protocol ImageTransaction: Sendable {
    associatedtype Candidate: Sendable

    func fetch(_ tag: String) async throws -> Candidate?
    func build(_ recipe: BuildRecipe, noCache: Bool) async throws -> Candidate
    func publish(_ images: [String: Candidate]) async throws
}


public enum ImageCoordinator {
    public static func execute<T: ImageTransaction>(
        _ jobs: [ImageJob],
        using transaction: T
    ) async throws -> [String] {
        var staged = [String: T.Candidate]()
        var builds = [BuildRecipe: T.Candidate]()
        var report = [String]()

        for job in jobs {
            let recipe: BuildRecipe
            let tags: [String]
            let noCache: Bool

            switch job {
            case .pull(let tag, let fallback):
                if let candidate = try await transaction.fetch(tag) {
                    staged[tag] = candidate
                    report.append("Pulled \(tag)")
                    continue
                }

                guard let fallback else { throw Problem("Manifest not found: \(tag)") }
                (recipe, tags, noCache) = (fallback, [tag], false)

            case .build(let source, let outputs, let uncached):
                (recipe, tags, noCache) = (source, outputs, uncached)
            }

            if builds[recipe] == nil {
                builds[recipe] = try await transaction.build(recipe, noCache: noCache)
                report.append("Built \(tags.joined(separator:", "))")
            }
            for tag in tags { staged[tag] = builds[recipe] }
        }

        if !staged.isEmpty { try await transaction.publish(staged) }
        return report
    }
}
