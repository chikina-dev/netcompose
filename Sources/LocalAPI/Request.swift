import Domain
import Foundation

public struct Request: Codable, Sendable {
    public enum Command: Codable, Sendable {
        case project(Action, [String: Spec]?, [String])
        case up(ProjectSpec, selected: [String], build: Bool)
        case down([String], RemoveImages)
        case lifecycle(Action, Spec?)

        case prepareImages(ProjectSpec, ImageIntent, selected: [String])
        case imageList
        case loadImage(String)

        case status
        case interfaces(services: [String], network: String?, quiet: Bool)
        case logs([String], follow: Bool, attached: Bool)

        case exec([String])
        case execute([String], interactive: Bool, tty: Bool)
        case detached([String])
    }

    public let identities: [String: UUID]?
    public let version: Int
    public let id: UUID

    public let project: String
    public let service: String
    public let command: Command

    public init(project: String, service: String, command: Command, identities: [String: UUID]? = nil) {
        self.identities = identities
        version = 2
        id = UUID()

        self.project = project
        self.service = service
        self.command = command
    }


    var supported: Bool { version == 1 || version == 2 }

    public var streams: Bool {
        switch command {
        case .logs, .execute: true
        default: false
        }
    }
}
