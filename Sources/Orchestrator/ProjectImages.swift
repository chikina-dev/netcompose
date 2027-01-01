import Domain
import Foundation
import Lifecycle
import NetworkAPI

/// The transaction owns the names and command heads before the catalog
/// may start. No reservation, VM handle or mutation slot enters a builder.
actor ProjectImages {
    private let definition: ProjectSpec
    private let selected: [String]
    private let build: Bool
    private let catalog: any ImageService
    private let resolver: any ImageResolver
    private let reserve: @Sendable (Set<String>) async throws -> SubnetExclusion?
    private let permit: CommandPermit
    private let ranges: Set<String>

    private(set) var exclusion: SubnetExclusion?
    private(set) var messages = [String]()

    init(
        definition: ProjectSpec,
        selected: [String],
        build: Bool,
        ranges: Set<String>,
        catalog: any ImageService,
        resolver: any ImageResolver,
        reserve: @escaping @Sendable (Set<String>) async throws -> SubnetExclusion?,
        permit: CommandPermit
    ) {
        self.definition = definition
        self.selected = selected
        self.build = build
        self.ranges = ranges
        self.catalog = catalog
        self.resolver = resolver
        self.reserve = reserve
        self.permit = permit
    }

    func resolve(
        _ project: ProjectResources,
        against snapshot: CandidateSnapshot
    ) async throws -> ProjectResources {
        try Task.checkCancellation()
        try permit.check()
        guard snapshot.intent.operation == permit.id.value, snapshot.intent.needsImages,
            snapshot.request.project == definition.name, snapshot.decision == .open,
            snapshot.intent.order == (try definition.order(roots: selected))
        else { throw Problem("Image declaration superseded") }
        guard exclusion == nil else { throw Problem("Image exclusion already registered") }
        exclusion = try await reserve(ranges)
        try permit.check()
        messages = try await catalog.prepare(definition, intent: .up(build: build), selected: selected)
        var resolved = [String: BootConfig]()
        for name in snapshot.intent.order {
            try Task.checkCancellation()
            try permit.check()
            guard let spec = snapshot.intent.members[name]?.imageSource, spec == definition.services[name]
            else { throw Problem("Invalid image target") }
            resolved[name] = try await resolver.resolve(spec)
        }
        try Task.checkCancellation()
        let saved = try project.resolve(resolved, against: snapshot)
        try permit.confirmImages(in: saved)
        return saved
    }
}
