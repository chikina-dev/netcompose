/// Build inputs are resolved on the client. Do not persist build arguments
/// (which can contain credentials) in the container's boot configuration.
public struct BuildRecipe: Hashable, Codable, Sendable {
    public let context: String
    public let dockerfile: String
    public let args: [String: String]
    public let target: String?

    public init(context: String, dockerfile: String, args: [String: String] = [:], target: String? = nil) {
        self.context = context
        self.dockerfile = dockerfile
        self.args = args
        self.target = target
    }


    // BuildKit consumes the original bytes. Swift String equality normalizes Unicode.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.context.utf8.elementsEqual(rhs.context.utf8)
            && lhs.dockerfile.utf8.elementsEqual(rhs.dockerfile.utf8)
            && sameBytes(lhs.target, rhs.target)
            && sameBytes(lhs.args, rhs.args)
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(Array(context.utf8))
        hasher.combine(Array(dockerfile.utf8))
        hasher.combine(target.map { Array($0.utf8) })
        for key in args.keys.sorted() {
            hasher.combine(Array(key.utf8))
            hasher.combine(args[key].map { Array($0.utf8) })
        }
    }
}


public enum PullPolicy: String, Codable, Sendable { case missing, never, always, build }

public struct ImageSource: Equatable, Codable, Sendable {
    public let build: BuildRecipe?
    public let policy: PullPolicy?

    public init(build: BuildRecipe? = nil, policy: PullPolicy? = nil) {
        self.build = build
        self.policy = policy
    }
}


public enum ImageIntent: Codable, Sendable {
    case up(build: Bool)
    case build(noCache: Bool)
    case pull
}

public enum RemoveImages: String, Codable, Sendable { case local, all }


/// The saved reference records who requested an image, independent of later tag changes.
public struct ImageUse: Codable, Hashable, Sendable {
    package let project: String
    package let service: String
    package let generated: Bool
    package let tag: String
    package let digest: String
    package var owner: String? { generated ? "\(project)/\(service)" : nil }

    public init(project: String, service: String, boot: BootConfig) {
        self.project = project
        self.service = service
        generated = boot.spec.generatedTag
        tag = boot.spec.image
        digest = boot.digest
    }
}
