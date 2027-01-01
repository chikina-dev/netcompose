/// The key identifies a single generation. Facts about the subject come from
/// the fixture or the external service, never from the system's list of work.
package struct ObligationTracker<Key: Hashable, Holder: Equatable> {
    package enum Violation: Error, Equatable {
        case duplicateOrigin
        case unknownSubject
        case wrongOwner
        case duplicateResolution
    }

    package struct Assessment: Equatable {
        package let owned: Bool
        package let scheduled: Bool
        package let reported: Bool
    }

    private enum State {
        case open(Holder)
        case resolved
    }

    private var obligations: [Key: State] = [:]

    package init() {}

    package mutating func require(_ key: Key, by owner: Holder) throws {
        guard obligations[key] == nil else { throw Violation.duplicateOrigin }
        obligations[key] = .open(owner)
    }

    package mutating func transfer(_ key: Key, from owner: Holder, acceptedBy recipient: Holder) throws {
        try verify(key, owner: owner)
        obligations[key] = .open(recipient)
    }

    package mutating func resolve(_ key: Key, by owner: Holder) throws {
        try verify(key, owner: owner)
        obligations[key] = .resolved
    }

    package func verify(_ key: Key, owner: Holder) throws {
        switch obligations[key] {
        case nil: throw Violation.unknownSubject
        case .resolved: throw Violation.duplicateResolution
        case .open(let current):
            guard current == owner else { throw Violation.wrongOwner }
        }
    }

    package var outstanding: Set<Key> {
        Set(
            obligations.compactMap { key, state in
                if case .open = state { return key }
                return nil
            }
        )
    }

    /// Check a stable point with a valid retry budget and a known deadline.
    /// A later periodic scan must not conceal a dropped normal notification.
    package func assessRetry(
        _ key: Key,
        retained: Holder?,
        scheduled: Bool,
        reported: Bool
    ) throws -> Assessment {
        guard case .open(let owner) = obligations[key] else { throw Violation.unknownSubject }
        return Assessment(owned: owner == retained, scheduled: scheduled, reported: reported)
    }
}
