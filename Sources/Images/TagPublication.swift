import Containerization
import ContainerizationOCI
import Domain
import Foundation
import Synchronization

/// The daemon owns the home lock. All handles to one catalog within that
/// daemon share the same publication slot, including a reopened catalog.
final class CatalogAccess: Sendable {
    private struct Handle {
        weak var value: CatalogAccess?
    }

    private static let handles = Mutex([String: Handle]())
    let tags = Gate()
    let content = Gate()

    static func shared(at directory: URL) -> CatalogAccess {
        let key = directory.resolvingSymlinksInPath().standardizedFileURL.path
        return handles.withLock { entries in
            if let current = entries[key]?.value { return current }
            entries = entries.filter { $0.value.value != nil }
            let current = CatalogAccess()
            entries[key] = Handle(value: current)
            return current
        }
    }

    /// Hold the slot across suspension. Independent content users share
    /// their slot, but collection must wait for every untagged batch.
    actor Gate {
        private struct Waiter {
            let shared: Bool
            let ready: CheckedContinuation<Void, Never>
        }

        private var users = 0
        private var exclusive = false
        private var waiting = [Waiter]()

        func run<T: Sendable>(
            shared: Bool = false,
            _ body: @Sendable () async throws -> T
        ) async throws -> T {
            await withCheckedContinuation { ready in
                waiting.append(Waiter(shared: shared, ready: ready))
                admit()
            }
            defer {
                users -= 1
                exclusive = false
                admit()
            }
            try Task.checkCancellation()
            return try await body()
        }

        private func admit() {
            while let next = waiting.first, !exclusive, users == 0 || next.shared {
                users += 1
                exclusive = !next.shared
                waiting.removeFirst().ready.resume()
            }
        }
    }
}

/// Removing the undo record commits a batch.
struct TagPublication: Sendable {
    private let access: CatalogAccess
    let store: ImageStore

    init(store: ImageStore) {
        self.store = store
        access = .shared(at: store.path)
    }

    func read<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        try await access.tags.run {
            try await rollback()
            return try await body()
        }
    }

    func update<T: Sendable>(
        _ prepare: @Sendable () async throws -> ([Entry], T)
    ) async throws -> T {
        try await read {
            let (changes, result) = try await prepare()
            try await applyBatch(changes)
            return result
        }
    }

    func recover() async throws { try await read {} }

    func commit(_ changes: [Entry]) async throws {
        try await update { (changes, ()) }
    }

    var content: CatalogAccess.Gate { access.content }

    struct Entry: Codable, Sendable {
        let tag: String
        let descriptor: Descriptor?
    }

    var journal: URL { store.path.appendingPathComponent(".tag-rollback.json") }

    private func rollback() async throws {
        guard FileManager.default.fileExists(atPath: journal.path) else { return }
        let previous = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: journal))
        for entry in previous { try await apply(entry) }
        try FileManager.default.removeItem(at: journal)
    }


    private func applyBatch(_ changes: [Entry]) async throws {
        try Task.checkCancellation()
        guard !changes.isEmpty else { return }
        if changes.count == 1 {
            try await apply(changes[0])
            return
        }

        let prior = Dictionary(
            uniqueKeysWithValues: try await store.list().map { ($0.reference, $0.descriptor) }
        )
        let undo = changes.map { Entry(tag: $0.tag, descriptor: prior[$0.tag]) }
        try JSONEncoder().encode(undo).write(to: journal, options: .atomic)

        do {
            for entry in changes {
                try Task.checkCancellation()
                try await apply(entry)
            }
            try FileManager.default.removeItem(at: journal)
        } catch {
            let failure = error
            do {
                try await Task { try await rollback() }.value
            } catch {
                throw Problem("Tag update failed: \(failure). Recovery pending: \(error)")
            }
            throw failure
        }
    }

    private func apply(_ entry: Entry) async throws {
        if let descriptor = entry.descriptor {
            try await store.create(description: .init(reference: entry.tag, descriptor: descriptor))
        } else {
            try await store.delete(reference: entry.tag)
        }
    }
}
