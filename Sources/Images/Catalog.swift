import Containerization
import ContainerizationArchive
import ContainerizationOCI
import Domain
import Foundation

// The daemon serializes store mutations with image resolution and VM creation.
// Each batch shares the content-addressed blobs but has its own reference map.
public struct ImageCatalog: Sendable {
    public static let initVersion = "0.53.0"
    public static let initImage = "ghcr.io/apple/containerization/vminit:\(initVersion)"
    public let store: ImageStore

    private let content: LocalContentStore
    private let builder: any Builder

    public init(path: URL, builder: any Builder = AppleBuilder()) throws {
        self.builder = builder
        content = try LocalContentStore(path: path.appendingPathComponent("content"))
        store = try ImageStore(path: path, contentStore: content)
    }

    public func bootstrap(layout: URL?, container: any ContainerTool = InstalledContainer()) async throws {
        if let layout { _ = try await load(layout, bootstrap: true) }
        guard try await store.getOrNil(reference: Self.initImage) == nil else { return }

        try await transaction { batch in
            let descriptor = try await batch.resolveInitImage(using: container)
            try await batch.publish([Self.initImage: descriptor], bootstrap: true)
        }
    }


    public func prepare(
        _ project: ProjectSpec,
        intent: ImageIntent,
        selected: [String]
    ) async throws -> [String] {
        let cached = try await Set(store.list().map(\.reference))
        let jobs = try ImagePlan.jobs(project, intent: intent, selected: selected, cached: cached)
        guard !jobs.isEmpty else { return [] }

        return try await transaction { batch in
            try await ImageCoordinator.execute(jobs, using: batch)
        }
    }

    public func load(_ url: URL, bootstrap: Bool = false) async throws -> [String] {
        try await transaction { batch in
            let loaded = try await batch.read(url)
            var tags = [String: Descriptor]()
            for image in loaded {
                let name = try ImageName.normalize(image.reference)
                if name == Self.initImage && !bootstrap { continue }
                guard tags[name] == nil else { throw Problem("Duplicate image in OCI layout: \(name)") }
                tags[name] = image.descriptor
            }

            guard !tags.isEmpty else { throw Problem("No application images in layout") }
            try await batch.publish(tags, bootstrap: bootstrap)
            return tags.keys.sorted()
        }
    }


    public func list() async throws -> [String] {
        try await store.list().filter { $0.reference != Self.initImage }
            .map { "\($0.reference)\t\($0.digest)" }.sorted()
    }

    public func remove(_ tags: Set<String>, protecting refs: Set<String>) async throws -> [String] {
        var report = [String]()
        for tag in tags.sorted() where tag != Self.initImage {
            guard try await store.getOrNil(reference: tag) != nil else { continue }
            if refs.contains(tag) {
                report.append("Kept \(tag) (in use)")
            } else {
                try await store.delete(reference: tag)
                report.append("Removed \(tag)")
            }
        }

        if !tags.isEmpty { _ = try await store.cleanUpOrphanedBlobs() }
        return report
    }


    private func transaction<Result>(_ body: (Batch) async throws -> Result) async throws -> Result {
        let root = store.path.appendingPathComponent(".staging-\(UUID())")
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: root) }

        let pending = try ImageStore(path: root, contentStore: content)
        return try await body(Batch(root: root, pending: pending, live: store, builder: builder))
    }
}


private struct Batch: ImageTransaction {
    let root: URL
    let pending: ImageStore
    let live: ImageStore
    let builder: any Builder

    func resolveInitImage(using container: any ContainerTool) async throws -> Descriptor {
        let tag = ImageCatalog.initImage
        let archive = root.appendingPathComponent("vminit.tar")

        do {
            try await container.run([
                "image", "save", "--platform", "linux/arm64", "--output", archive.path, tag,
            ])
        } catch {
            return try await fetchInitImage(tag, exportError: error)
        }

        // A successful export must be valid. Never mask a corrupt archive with a download.
        let images = try await read(archive)
        guard let image = images.first(where: { $0.reference == tag }) else {
            throw Problem("Missing \(tag) in export")
        }
        return image.descriptor
    }

    private func fetchInitImage(_ tag: String, exportError: Error) async throws -> Descriptor {
        do {
            guard let descriptor = try await fetch(tag) else { throw Problem("Manifest not found: \(tag)") }
            return descriptor
        } catch {
            throw Problem("Could not prepare \(tag). Apple Container: \(exportError)\nRegistry: \(error)")
        }
    }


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

        let loaded = try await pending.load(from: layout)
        for image in loaded { try await validate(image) }
        return loaded
    }

    private func validate(_ image: Containerization.Image) async throws {
        let config = try await image.config(for: .current)
        guard config.os == "linux", config.architecture == "arm64" else {
            throw Problem("Expected linux/arm64 image: \(image.reference)")
        }
    }


    func fetch(_ tag: String) async throws -> Descriptor? {
        let ref = try Reference.parse(tag)
        guard let version = ref.digest ?? ref.tag else { throw Problem("Missing image tag") }

        do {
            let image = try await pending.pull(reference: tag, platform: .current)
            try await validate(image)
            return image.descriptor
        } catch RegistryClient.Error.invalidStatus(let url, let status, _)
            where status.code == 404 && URL(string: url)?.path == "/v2/\(ref.path)/manifests/\(version)"
        {
            return nil
        }
    }

    func build(_ recipe: BuildRecipe, noCache: Bool) async throws -> Descriptor {
        let archive = root.appendingPathComponent("\(UUID()).tar")
        try await builder.export(recipe, noCache: noCache, to: archive)

        let built = try await read(archive)
        guard built.count == 1, let image = built.first else {
            throw Problem("Expected a single built image")
        }

        return image.descriptor
    }


    func publish(_ images: [String: Descriptor]) async throws {
        try await publish(images, bootstrap: false)
    }

    func publish(_ images: [String: Descriptor], bootstrap: Bool) async throws {
        guard bootstrap || images[ImageCatalog.initImage] == nil else { throw Problem("Reserved vminit tag") }

        let prior = Dictionary(
            uniqueKeysWithValues: try await live.list().map { ($0.reference, $0.description) }
        )
        var applied = [String]()

        do {
            for (tag, descriptor) in images.sorted(by: { $0.key < $1.key }) {
                try await live.create(description: .init(reference: tag, descriptor: descriptor))
                applied.append(tag)
            }
        } catch {
            var failed = [String]()
            for tag in applied.reversed() {
                do {
                    if let old = prior[tag] {
                        try await live.create(description: old)
                    } else {
                        try await live.delete(reference: tag)
                    }
                } catch { failed.append(tag) }
            }

            if failed.isEmpty { throw error }
            throw Problem("Image publication failed. Could not restore \(failed.joined(separator:", "))")
        }
    }
}
