public struct Spec: Codable, Equatable, Sendable {
    public let image: String
    public let generatedTag: Bool

    public let entrypoint: [String]?
    public let command: [String]
    public let clearCommand: Bool

    public let environment: [String: String]
    public let unset: [String]

    public let restart: RestartPolicy
    public let useInit: Bool
    public let dependsOn: [String]

    public let mounts: [BindMount]
    public let ports: [PublishedPort]
    public let networks: [Attachment]
    public let dns: [String]

    public init(
        image: String,
        command: [String],
        restart: RestartPolicy = .no,
        mounts: [BindMount] = [],
        ports: [PublishedPort] = [],
        networks: [Attachment] = [],
        dependsOn: [String] = [],
        dns: [String] = [],
        environment: [String: String] = [:],
        unset: [String] = [],
        entrypoint: [String]? = nil,
        clearCommand: Bool = false,
        useInit: Bool = false,
        generatedTag: Bool = false
    ) {
        self.image = image
        self.generatedTag = generatedTag

        self.entrypoint = entrypoint
        self.command = command
        self.clearCommand = clearCommand

        self.environment = environment
        self.unset = unset.sorted()

        self.restart = restart
        self.useInit = useInit
        self.dependsOn = dependsOn.sorted()

        self.mounts = mounts.sorted { $0.target < $1.target }
        self.ports = ports.sorted { $0.endpoint < $1.endpoint }
        self.networks = networks
        self.dns = dns
    }


    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)

        image = try fields.decode(String.self, forKey: .image)
        generatedTag = try fields.decodeIfPresent(Bool.self, forKey: .generatedTag) ?? false

        command = try fields.decode([String].self, forKey: .command)
        restart = try fields.decode(RestartPolicy.self, forKey: .restart)
        dependsOn = try fields.decodeIfPresent([String].self, forKey: .dependsOn) ?? []

        dns = try fields.decodeIfPresent([String].self, forKey: .dns) ?? []
        environment = try fields.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        unset = try fields.decodeIfPresent([String].self, forKey: .unset) ?? []

        entrypoint = try fields.decodeIfPresent([String].self, forKey: .entrypoint)
        clearCommand = try fields.decodeIfPresent(Bool.self, forKey: .clearCommand) ?? false
        useInit = try fields.decodeIfPresent(Bool.self, forKey: .useInit) ?? false

        mounts = try fields.decodeIfPresent([BindMount].self, forKey: .mounts) ?? []
        ports = try fields.decodeIfPresent([PublishedPort].self, forKey: .ports) ?? []

        // A missing network list in older records means the VM had no NIC.
        networks = try fields.decodeIfPresent([Attachment].self, forKey: .networks) ?? []
        try validateHostResources()
    }
}


/// Snapshot the image defaults so start never follows a moved tag.
public struct BootConfig: Codable, Equatable, Sendable {
    public let spec: Spec
    public let digest: String
    public let manifestDigest: String?

    public let arguments: [String]
    public let environment: [String]
    public let directory: String
    public let user: String

    public init(
        spec: Spec,
        digest: String,
        manifestDigest: String? = nil,
        arguments: [String],
        environment: [String] = [],
        directory: String = "/",
        user: String = ""
    ) {
        self.spec = spec
        self.digest = digest
        self.manifestDigest = manifestDigest

        self.arguments = arguments
        self.environment = environment
        self.directory = directory
        self.user = user
    }


    /// Older records only know the index. Keep exact equality for storage ownership.
    public func canReuse(_ other: BootConfig) -> Bool {
        let sameImage: Bool
        if let manifestDigest, let candidate = other.manifestDigest {
            sameImage = manifestDigest == candidate
        } else {
            sameImage = digest == other.digest
        }

        return sameImage && spec == other.spec && sameBytes(arguments, other.arguments)
            && sameBytes(environment, other.environment)
            && directory.utf8.elementsEqual(other.directory.utf8) && user.utf8.elementsEqual(other.user.utf8)
    }
}


func sameBytes(_ lhs: String?, _ rhs: String?) -> Bool {
    switch (lhs, rhs) {
    case (nil, nil): true
    case (.some(let left), .some(let right)): left.utf8.elementsEqual(right.utf8)
    default: false
    }
}

func sameBytes(_ lhs: [String], _ rhs: [String]) -> Bool {
    lhs.elementsEqual(rhs) { $0.utf8.elementsEqual($1.utf8) }
}

func sameBytes(_ lhs: [String: String], _ rhs: [String: String]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    return lhs.allSatisfy { key, value in
        guard let index = rhs.index(forKey: key) else { return false }
        return key.utf8.elementsEqual(rhs[index].key.utf8) && value.utf8.elementsEqual(rhs[index].value.utf8)
    }
}
