import Domain
import Foundation

public struct Request: Codable, Sendable, ClientCommand {
    public typealias Command = ServiceCommand

    public let identities: [String: UUID]?
    package var build: String?
    public let version: Int
    public let id: UUID
    package var observation: UUID?

    public let project: String
    public let service: String
    public let command: Command

    public init(project: String, service: String, command: Command, identities: [String: UUID]? = nil) {
        self.identities = identities
        version = 5
        id = UUID()

        self.project = project
        self.service = service
        self.command = command
    }


    /// Look up the saved outcome without reissuing the original command.
    public init(observing operationID: UUID) {
        self.init(project: "", service: "", command: .status)
        observation = operationID
    }

    var supported: Bool { version == 5 }

    public var streams: Bool {
        switch command.kind {
        case .foregroundUp, .logs, .execute: true
        case .project, .up, .down, .lifecycle, .prepareImages, .imageList, .loadImage,
            .health, .status, .interfaces, .exec, .detached:
            false
        }
    }
}
