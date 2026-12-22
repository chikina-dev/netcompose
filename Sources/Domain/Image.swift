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
