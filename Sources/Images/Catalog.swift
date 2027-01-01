import Containerization
import ContainerizationArchive
import ContainerizationEXT4
import ContainerizationOCI
import Domain
import Foundation
import SpecRules

public protocol Builder: Sendable {
    func export(_ recipe: BuildRecipe, noCache: Bool, to archive: URL) async throws
}


// Each batch shares the content-addressed blobs but has its own reference map.
public struct ImageCatalog: Sendable {
    public static let initVersion = "0.53.0"
    public static let initImage = "ghcr.io/apple/containerization/vminit:\(initVersion)"
    let store: ImageStore
    private let tags: TagPublication

    private let content: LocalContentStore
    private let builder: any Builder

    public init(path: URL, builder: any Builder) throws {
        self.builder = builder
        content = try LocalContentStore(path: path.appendingPathComponent("content"))
        store = try ImageStore(path: path, contentStore: content)
        tags = TagPublication(store: store)
    }

    public func recover() async throws {
        try await tags.recover()
    }

    public func image(for reference: String) async throws -> Containerization.Image {
        let image = try await tags.read { try await store.get(reference: reference) }
        try await ImageIdentity.validatePin(image)
        return image
    }

    public func bootstrap(layout: URL?) async throws {
        try await recover()
        if let layout { _ = try await load(layout, bootstrap: true) }
        let installed = try await tags.read { try await store.getOrNil(reference: Self.initImage) }
        guard installed == nil else { return }

        try await transaction { batch in
            guard let descriptor = try await batch.fetch(Self.initImage) else {
                throw Problem("Manifest not found: \(Self.initImage)")
            }
            try await batch.publish([Self.initImage: descriptor], bootstrap: true)
        }
    }


    public func prepare(
        _ project: ProjectSpec,
        intent: ImageIntent,
        selected: [String]
    ) async throws -> [String] {
        let cached = try await tags.read {
            Dictionary(uniqueKeysWithValues: try await store.list().map { ($0.reference, $0.descriptor) })
        }
        let plan = try ImagePlan(project, intent: intent, selected: selected, cached: Set(cached.keys))
        let generated = try GeneratedTags(plan: plan, cached: cached)
        let jobs = plan.jobs
        guard !jobs.isEmpty else { return [] }

        return try await transaction(generated: generated) { batch in
            try await ImageCoordinator.execute(jobs, using: batch)
        }
    }

    public func load(_ url: URL, bootstrap: Bool = false) async throws -> [String] {
        try await transaction { batch in
            let loaded = try await batch.read(url)
            var tags = [String: Batch.Candidate]()
            for image in loaded {
                let name = try ImageName.normalize(image.reference)
                if name == Self.initImage && !bootstrap { continue }
                guard tags[name] == nil else { throw Problem("Duplicate image in OCI layout: \(name)") }
                tags[name] = .reference(image.descriptor)
            }

            guard !tags.isEmpty else { throw Problem("No application images in layout") }
            try await batch.publish(tags, bootstrap: bootstrap)
            return tags.keys.sorted()
        }
    }


    public func list() async throws -> [String] {
        try await tags.read {
            try await store.list().filter { $0.reference != Self.initImage }
                .map { "\($0.reference)\t\($0.digest)" }.sorted()
        }
    }

    public func adoptLegacyTags(_ uses: [ImageUse]) async throws {
        try await tags.update { (try await legacyUpdates(uses), ()) }
    }

    private func legacyUpdates(_ uses: [ImageUse]) async throws -> [TagPublication.Entry] {
        var updates = [TagPublication.Entry]()
        for (tag, candidates) in Dictionary(grouping: uses, by: \.tag) {
            guard let current = try await store.getOrNil(reference: tag),
                GeneratedTags.isLegacy(current.descriptor)
            else { continue }
            let matching = candidates.filter { $0.digest == current.digest }
            let owners = Set(matching.compactMap(\.owner))
            guard owners.count == 1, let owner = owners.first, Set(matching.map(\.project)).count == 1 else {
                continue
            }

            var descriptor = current.descriptor
            var annotations = descriptor.annotations ?? [:]
            annotations[GeneratedTags.ownerKey] = owner
            descriptor.annotations = annotations
            updates.append(.init(tag: tag, descriptor: descriptor))
        }
        return updates
    }


    @_spi(DaemonHost) public func remove(
        _ uses: Set<ImageUse>,
        protecting refs: Set<String>
    ) async throws -> [String] {
        try await tags.content.run {
            let (report, cleanup) = try await tags.update { try await removals(uses, protecting: refs) }
            if cleanup { _ = try await store.cleanUpOrphanedBlobs() }
            return report
        }
    }

    private func removals(
        _ uses: Set<ImageUse>,
        protecting refs: Set<String>
    ) async throws -> ([TagPublication.Entry], ([String], Bool)) {
        let tags = Dictionary(grouping: uses, by: \.tag)
        var removals = [TagPublication.Entry]()
        var missingTag = false
        var report = [String]()
        for tag in tags.keys.sorted() where tag != Self.initImage {
            guard let current = try await store.getOrNil(reference: tag) else {
                missingTag = true
                continue
            }
            if refs.contains(tag) {
                report.append("Kept \(tag) (in use)")
            } else if tags[tag]?.contains(where: { $0.matches(current.descriptor) }) != true {
                let owner = current.descriptor.annotations?[GeneratedTags.ownerKey]
                let sameOwner = tags[tag]?.contains { $0.owner == owner } == true
                let reason = sameOwner ? "digest changed" : "ownership changed"
                report.append("Kept \(tag) (\(reason))")
            } else {
                removals.append(.init(tag: tag, descriptor: nil))
                report.append("Removed \(tag)")
            }
        }

        // A prior attempt may have committed tag deletion before blob cleanup failed.
        return (removals, (report, !removals.isEmpty || missingTag))
    }


    private func transaction<Result: Sendable>(
        generated: GeneratedTags = GeneratedTags(),
        _ body: @Sendable (Batch) async throws -> Result
    ) async throws -> Result {
        try await tags.content.run(shared: true) {
            try await stage(generated, body)
        }
    }

    private func stage<Result>(
        _ generated: GeneratedTags,
        _ body: (Batch) async throws -> Result
    ) async throws -> Result {
        let root = store.path.appendingPathComponent(".staging-\(UUID())")
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let pending = try ImageStore(path: root, contentStore: content)
        return try await body(
            Batch(root: root, pending: pending, publication: tags, builder: builder, generated: generated)
        )
    }
}


private struct Batch: ImageTransaction {
    let root: URL
    let pending: ImageStore
    let publication: TagPublication
    let builder: any Builder
    let generated: GeneratedTags

    func read(_ source: URL) async throws -> [Containerization.Image] {
        var dir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &dir) else {
            throw Problem("OCI input does not exist: \(source.path)")
        }

        var layout = source
        if !dir.boolValue {
            layout = root.appendingPathComponent(UUID().uuidString)
            let rejected = try ArchiveReader(file: source).extractContents(to: layout)
            guard rejected.isEmpty else { throw Problem("Rejected unsafe entries in image archive") }
        }

        let index: ContainerizationOCI.Index = try LocalContent(
            path: layout.appendingPathComponent("index.json")
        ).decode()
        guard !index.manifests.isEmpty else { throw Problem("Empty OCI layout") }
        let view = try importDirectory(for: layout)
        var images = [Containerization.Image]()

        // Use one ingest session per root. Shared layers may otherwise be copied
        // twice to the same ingest path. No live tags are changed in this loop.
        for descriptor in index.manifests {
            try Task.checkCancellation()
            let single = ContainerizationOCI.Index(manifests: [descriptor])
            try JSONEncoder().encode(single).write(
                to: view.appendingPathComponent("index.json"),
                options: .atomic
            )
            let loaded = try await pending.load(from: view)
            guard loaded.count == 1, let image = loaded.first else { throw Problem("Expected one OCI image") }
            try await ImageIdentity.validateImport(image, root: descriptor)
            try await validate(image)
            images.append(image)
        }
        return images
    }

    private func importDirectory(for layout: URL) throws -> URL {
        let manager = FileManager.default
        let blobs = layout.appendingPathComponent("blobs")
        for path in [blobs, blobs.appendingPathComponent("sha256")] {
            let attributes = try manager.attributesOfItem(atPath: path.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw Problem("Expected an OCI blob directory: \(path.path)")
            }
        }

        let view = root.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: view, withIntermediateDirectories: false)
        let version: Data = try LocalContent(path: layout.appendingPathComponent("oci-layout")).data()
        try version.write(to: view.appendingPathComponent("oci-layout"))
        try manager.createSymbolicLink(at: view.appendingPathComponent("blobs"), withDestinationURL: blobs)
        return view
    }

    private func validate(_ image: Containerization.Image) async throws {
        let config = try await image.config(for: .current)
        guard config.os == "linux", config.architecture == "arm64" else {
            throw Problem("Expected linux/arm64 image: \(image.reference)")
        }
    }


    enum Candidate: Sendable {
        case reference(Descriptor)
        case build(Containerization.Image)

        func replacement(
            for tag: String,
            in store: ImageStore,
            generated: GeneratedTags
        ) async throws -> Descriptor? {
            switch self {
            case .reference(let descriptor):
                return descriptor
            case .build(let image):
                // Keep the previous synthetic index when only the temporary export name or date changed.
                if let old = try await store.getOrNil(reference: tag),
                    generated.matches(old.descriptor, tag: tag),
                    let previous = try? await old.index(),
                    previous.annotations?[AnnotationKeys.containerizationIndexIndirect] == "true",
                    previous.manifests.count == 1,
                    try await image.descriptor(for: .current).digest == previous.manifests[0].digest
                {
                    return GeneratedTags.isLegacy(old.descriptor) ? old.descriptor : nil
                }
                return image.descriptor
            }
        }
    }

    func fetch(_ tag: String) async throws -> Candidate? {
        let ref = try Reference.parse(tag)
        guard let version = ref.digest ?? ref.tag else { throw Problem("Missing image tag") }

        do {
            let image = try await pending.pull(reference: tag, platform: .current)
            try await ImageIdentity.validatePin(image)
            try await validate(image)
            return .reference(image.descriptor)
        } catch RegistryClient.Error.invalidStatus(let url, let status, _)
            where status.code == 404 && URL(string: url)?.path == "/v2/\(ref.path)/manifests/\(version)"
        {
            return nil
        }
    }

    func build(_ recipe: BuildRecipe, noCache: Bool) async throws -> Candidate {
        let archive = root.appendingPathComponent("\(UUID()).tar")
        try await builder.export(recipe, noCache: noCache, to: archive)

        let built = try await read(archive)
        guard built.count == 1, let image = built.first else {
            throw Problem("Expected a single built image")
        }

        return .build(image)
    }


    func publish(_ images: [String: Candidate]) async throws {
        try await publish(images, bootstrap: false)
    }

    func publish(_ images: [String: Candidate], bootstrap: Bool) async throws {
        guard bootstrap || images[ImageCatalog.initImage] == nil else { throw Problem("Reserved vminit tag") }

        try await publication.update { (try await replacements(images), ()) }
    }

    private func replacements(_ images: [String: Candidate]) async throws -> [TagPublication.Entry] {
        let live = publication.store
        var changes = [TagPublication.Entry]()
        for (tag, image) in images.sorted(by: { $0.key < $1.key }) {
            if generated.owns(tag), let current = try await live.getOrNil(reference: tag),
                !generated.matches(current.descriptor, tag: tag)
            {
                throw Problem("Implicit image owner changed: \(tag)")
            }
            if let descriptor = try await image.replacement(for: tag, in: live, generated: generated) {
                changes.append(.init(tag: tag, descriptor: generated.recordingOwner(of: tag, on: descriptor)))
            }
        }
        return changes
    }
}


extension ImageCatalog {
    package func resolve(_ spec: Domain.Spec) async throws -> BootConfig {
        try await tags.content.run(shared: true) {
            try await resolveProtected(spec)
        }
    }

    private func resolveProtected(_ spec: Domain.Spec) async throws -> BootConfig {
        let image = try await self.image(for: spec.image)
        let defaults = try await image.config(for: .current).config

        let inheritCommand = spec.command.isEmpty && !spec.clearCommand && spec.entrypoint == nil
        let command = inheritCommand ? (defaults?.cmd ?? []) : spec.command
        let args = (spec.entrypoint ?? defaults?.entrypoint ?? []) + command

        let inherited = (defaults?.env ?? []).filter { entry in
            let name = String(entry.prefix { $0 != "=" })
            return spec.environment[name] == nil && !spec.unset.contains(name)
        }
        let environment = inherited + spec.environment.map { $0.key + "=" + $0.value }.sorted()

        guard let first = args.first, !first.isEmpty else { throw Problem("No executable configured") }

        return BootConfig(
            spec: spec,
            digest: image.digest,
            manifestDigest: try await image.descriptor(for: .current).digest,
            arguments: args,
            environment: environment,
            directory: defaults?.workingDir ?? "/",
            user: defaults?.user ?? ""
        )
    }

    package func unpack(_ config: BootConfig, into output: FileHandle) async throws {
        try await tags.content.run(shared: true) {
            try await unpackProtected(config, into: output)
        }
    }

    private func unpackProtected(_ config: BootConfig, into output: FileHandle) async throws {
        let image = try await self.image(for: config.spec.image)
        guard image.digest == config.digest,
            try await image.descriptor(for: .current).digest == config.manifestDigest
        else { throw Problem("Image changed during creation") }
        let manifest = try await image.manifest(for: .current)

        // Darwin opens /dev/fd/N as a duplicate of the descriptor. No
        // temporary path is reopened between extraction and registration.
        let filesystem = try EXT4.Formatter(
            .init("/dev/fd/\(output.fileDescriptor)"),
            minDiskSize: 512 << 20,
            journal: .default
        )
        for layer in manifest.layers {
            try Task.checkCancellation()
            let filter = try Self.compression(for: layer.mediaType)
            let content = try await image.getContent(digest: layer.digest)
            let reader = try ArchiveReader(format: .paxRestricted, filter: filter, file: content.path)
            try await filesystem.unpack(reader: reader)
        }
        try Task.checkCancellation()
        try filesystem.close()
    }

    static func compression(for mediaType: String) throws -> ContainerizationArchive.Filter {
        switch mediaType {
        case MediaTypes.imageLayer, MediaTypes.dockerImageLayer: .none
        case MediaTypes.imageLayerGzip, MediaTypes.dockerImageLayerGzip: .gzip
        case MediaTypes.imageLayerZstd, MediaTypes.dockerImageLayerZstd: .zstd
        default: throw Problem("Unsupported image layer: \(mediaType)")
        }
    }
}
