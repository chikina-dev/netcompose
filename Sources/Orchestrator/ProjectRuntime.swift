import Domain
@_spi(Orchestration) import Lifecycle
import NetworkAPI

/// The project can create a controller and coordinate networking. The driver
/// itself is handed only to the owner of the container's runtime slot.
struct ProjectRuntime: Sendable {
    private let factory: any RuntimeFactory
    let projects: ProjectAdmission
    var guestNames: (any GuestNames)? { factory.guestNames }
    var networkService: any NetworkService { factory.networkService }

    let images: any ImageResolver
    let attachments: AttachmentRecovery

    init(_ factory: any RuntimeFactory, launches: LaunchScope) {
        self.factory = factory
        images = Resolver(lookup: factory.resolve)
        attachments = AttachmentRecovery(runtime: factory, launches: launches)
        projects = ProjectAdmission(runtime: factory)
    }

    func controller(
        files: any ContainerStorage,
        publications: ProjectPublications,
        launches: LaunchScope,
        clock: any LifecycleClock
    ) throws -> Controller {
        try Controller(
            storage: files,
            runtime: factory,
            launches: launches,
            clock: clock,
            publications: publications
        )
    }

    private struct Resolver: ImageResolver {
        let lookup: @Sendable (Spec) async throws -> BootConfig
        func resolve(_ spec: Spec) async throws -> BootConfig { try await lookup(spec) }
    }
}
