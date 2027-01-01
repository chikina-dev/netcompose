import ArgumentParser
import ComposeSpec
import Domain
import Foundation
import LocalAPI
import ServiceManager

protocol Operation: ParsableCommand {
    func resolve(in workspace: Workspace) throws -> Invocation
}

enum Invocation {
    case system(ServiceManager.Action)
    case config(String)
    case request(Request)
}


struct Workspace {
    let directory: URL
    let environment: [String: String]
    let hasTerminal: Bool
    let project: String?
    let file: String?

    var defaultName: String {
        project ?? environment["COMPOSE_PROJECT_NAME"] ?? "default"
    }

    func loadProject() throws -> ProjectSpec? {
        if let file {
            let url = URL(fileURLWithPath: file, relativeTo: directory)
            return try Compose.load(file: url, project: project, environment: environment)
        }

        for name in ["compose.yaml", "compose.yml"] {
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                return try Compose.load(file: url, project: project, environment: environment)
            }
        }

        return nil
    }

    func requiredProject() throws -> ProjectSpec {
        guard let definition = try loadProject() else { throw Problem("A Compose file is required") }
        return definition
    }

    /// An explicit -p can still address stored VMs if the original file is broken.
    func target() throws -> String {
        if let project, file == nil { return project }
        return try loadProject()?.name ?? defaultName
    }


    func request(_ command: Request.Command, service: String = "") throws -> Invocation {
        try .request(Request(project: target(), service: service, command: command))
    }

    func prepare(_ intent: ImageIntent, services: [String]) throws -> Invocation {
        let definition = try requiredProject()
        let command = Request.Command.prepareImages(definition, intent, selected: services)
        return .request(Request(project: definition.name, service: "", command: command))
    }
}
