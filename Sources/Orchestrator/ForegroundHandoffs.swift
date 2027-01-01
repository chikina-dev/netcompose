import Domain
import Foundation
import Session

struct ForegroundStop: CommandInput {
    let project: String
    let members: [String: UUID]
    var identities: [String: UUID]? { members }
    var service: String { "" }
    var command: ServiceCommand { .project(.stop, nil, members.keys.sorted()) }
}


/// Shutdown waits for ownership to transfer, never for a blocked log writer.
/// A stream either binds its published identities or exits without a guest.
struct ForegroundHandoffs {
    private var preparing = Set<ObjectIdentifier>()
    private var bound = [ObjectIdentifier: Task<Void, Error>]()
    private var waiting: CheckedContinuation<Void, Never>?

    var tasks: [Task<Void, Error>] { Array(bound.values) }

    mutating func begin(_ io: SessionIO) {
        preparing.insert(ObjectIdentifier(io))
    }

    mutating func bind(_ io: SessionIO, to task: Task<Void, Error>) {
        bound[ObjectIdentifier(io)] = task
        finishPreparation(io)
    }

    mutating func end(_ io: SessionIO) {
        bound[ObjectIdentifier(io)] = nil
        finishPreparation(io)
    }

    mutating func waitUntilBound(_ continuation: CheckedContinuation<Void, Never>) {
        if preparing.isEmpty { continuation.resume() } else { waiting = continuation }
    }

    private mutating func finishPreparation(_ io: SessionIO) {
        preparing.remove(ObjectIdentifier(io))
        if preparing.isEmpty {
            waiting?.resume()
            waiting = nil
        }
    }
}
