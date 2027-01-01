import Domain
import SpecRules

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
        var builtTags = [BuildRecipe: [String]]()

        for job in jobs {
            try Task.checkCancellation()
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
            }
            builtTags[recipe, default: []].append(contentsOf: tags)
            for tag in tags { staged[tag] = builds[recipe] }
        }

        try Task.checkCancellation()
        if !staged.isEmpty { try await transaction.publish(staged) }
        for tags in builtTags.values.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
            report.append("Built \(tags.joined(separator: ", "))")
        }
        return report
    }
}
