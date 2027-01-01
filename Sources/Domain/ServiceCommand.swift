import CaseKinds
import Foundation

@CaseKind
public enum ServiceCommand: Codable, Sendable {
    case project(Action, [String: Spec]?, [String])
    case up(ProjectSpec, selected: [String], build: Bool)
    case foregroundUp(ProjectSpec, selected: [String], build: Bool)
    case down([String], RemoveImages)
    case lifecycle(Action, Spec?)

    case prepareImages(ProjectSpec, ImageIntent, selected: [String])
    case imageList
    case loadImage(String)

    case health
    case status
    case interfaces(services: [String], network: String?, quiet: Bool)
    case logs([String], follow: Bool, attached: Bool)

    case exec([String])
    case execute([String], interactive: Bool, tty: Bool)
    case detached([String])
}

/// Only commands received at a client endpoint may request a new delivery.
/// Journal entries and internal foreground stops are observations.
package protocol ClientCommand: CommandInput {}

package protocol CommandInput: Sendable {
    var project: String { get }
    var service: String { get }
    var command: ServiceCommand { get }
    var identities: [String: UUID]? { get }
}
