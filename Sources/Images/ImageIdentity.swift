import Containerization
import ContainerizationOCI
import Domain
import Foundation
import SpecRules

enum ImageIdentity {
    static func validateImport(_ image: Containerization.Image, root: Descriptor) async throws {
        guard let pin = try Reference.parse(image.reference).digest else { return }

        // A single imported manifest gets its own synthetic index in the local store.
        let actual: String
        switch root.mediaType {
        case MediaTypes.imageManifest, MediaTypes.dockerManifest:
            actual = try await image.descriptor(for: .current).digest
        default:
            actual = image.digest
        }
        guard pin == root.digest, pin == actual else {
            throw Problem("OCI digest mismatch for \(image.reference)")
        }
    }

    static func validatePin(_ image: Containerization.Image) async throws {
        guard let pin = try Reference.parse(image.reference).digest, pin != image.digest else { return }

        let index = try await image.index()
        guard index.annotations?[AnnotationKeys.containerizationIndexIndirect] == "true",
            index.manifests.count == 1, try await image.descriptor(for: .current).digest == pin
        else { throw Problem("Image digest mismatch for \(image.reference)") }
    }
}


/// This annotation belongs to the local tag. Never accept an owner from an imported image.
struct GeneratedTags: Sendable {
    static let ownerKey = "io.netcompose.generated-owner"
    private static let explicitKey = "io.netcompose.explicit-tag"
    private var owners = [String: String]()

    init() {}

    init(plan: ImagePlan, cached: [String: Descriptor]) throws {
        owners = plan.generatedOwners
        for (tag, owner) in owners {
            if let entry = cached[tag], entry.annotations?[Self.ownerKey] != owner {
                throw Problem("Cannot reuse implicit tag \(tag) for \(owner). Set image explicitly.")
            }
        }
    }

    // An unowned explicit tag must never be adopted as a legacy generated tag.
    static func isLegacy(_ descriptor: Descriptor) -> Bool {
        descriptor.annotations?[ownerKey] == nil && descriptor.annotations?[explicitKey] == nil
    }

    func owns(_ tag: String) -> Bool { owners[tag] != nil }

    func matches(_ descriptor: Descriptor, tag: String) -> Bool {
        descriptor.annotations?[Self.ownerKey] == owners[tag]
    }

    func recordingOwner(of tag: String, on descriptor: Descriptor) -> Descriptor {
        var local = descriptor
        var annotations = local.annotations ?? [:]
        annotations[Self.ownerKey] = owners[tag]
        annotations[Self.explicitKey] = owners[tag] == nil ? "true" : nil
        local.annotations = annotations
        return local
    }
}


extension ImageUse {
    func matches(_ descriptor: Descriptor) -> Bool {
        let currentOwner = descriptor.annotations?[GeneratedTags.ownerKey]
        return owner == currentOwner && digest == descriptor.digest
    }
}
