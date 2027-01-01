import Domain
import NetworkAPI

enum NetworkAttachment {
    case attached(Attached)
    case active(Active)

    var binding: NetworkBinding {
        switch self {
        case .attached(let link): link.binding
        case .active(let link): link.binding
        }
    }

    var phase: AttachmentLifecycle {
        switch self {
        case .attached: .attached
        case .active: .active
        }
    }

    struct Attached {
        let binding: NetworkBinding

        init(_ binding: NetworkBinding, current: Lease?) throws {
            guard binding.lease == current else { throw Problem("Expired network lease") }
            self.binding = binding
        }

        func activate(_ request: NetworkBinding) throws -> Active {
            guard binding == request else { throw Problem("Expired network attachment") }
            return Active(self)
        }
    }

    struct Active {
        let binding: NetworkBinding
        fileprivate init(_ link: Attached) { binding = link.binding }
    }

    struct Detached: ~Copyable {
        private let lease: Lease
        fileprivate init(_ lease: Lease) { self.lease = lease }

        consuming func release() -> Lease { lease }
    }

    static func detached(_ lease: Lease, current: NetworkAttachment?) throws -> Detached {
        if let current, current.binding.lease.id == lease.id, current.phase.decide(.release) != .allow {
            throw Problem("Lease still attached")
        }
        return Detached(lease)
    }
}


/// Changes to NIC state and service discovery share one actor turn.
struct NetworkAttachments {
    private var entries = [Owner: NetworkAttachment]()
    private var names = ServiceNames()
    private var sequence: UInt64 = 0

    subscript(owner: Owner) -> NetworkAttachment? { entries[owner] }
    var bindings: [Owner: NetworkBinding] { entries.mapValues(\.binding) }

    func publish(into snapshot: inout NetworkSnapshot) {
        // Names and their binding identities are one directory revision,
        // including replies to activate and detach.
        snapshot.bindings = bindings
        snapshot.sequence = sequence
        for (owner, attachment) in entries {
            if case .active = attachment { snapshot.names[owner] = names.addresses(for: owner) }
        }
    }

    mutating func apply(_ input: AttachmentLifecycle.Input, binding: NetworkBinding, current: Lease?) throws {
        let lease = binding.lease
        let owner = lease.owner
        let prior = entries[owner]
        let phase = prior?.phase ?? .detached
        let matches = prior == nil ? lease == current : prior?.binding == binding
        // A transfer may already have advanced the lease. Only the old
        // binding may detach, and it can no longer activate.
        let valid = matches && (input == .detach || lease == current)

        switch phase.decide(valid ? input : .stale) {
        case .reject: throw Problem("Expired network attachment")
        case .allow: return
        case .perform(.bind):
            entries[owner] = .attached(try .init(binding, current: current))
        case .perform(.publish):
            guard case .attached(let attached) = prior else { throw Problem("Missing attachment") }
            entries[owner] = .active(try attached.activate(binding))
            names.register(owner, links: lease.links)
            sequence += 1
        case .perform(.unbind):
            entries[owner] = nil
            if case .active = prior {
                names.remove(owner)
                sequence += 1
            }
        }
    }
}
