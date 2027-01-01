/// Three operations share one inspection. A second owner has an unrelated
/// deadline. Reading the next deadline observes both owners at once.
package enum NoticeEvent: String, CaseIterable, Sendable {
    case finish, replace, cancel, peer, inspect

    package enum Owner: CaseIterable, Sendable { case subject, sibling }

    package struct Access: Equatable, Sendable {
        package let reads: Set<Owner>
        package let writes: Set<Owner>

        package init(reads: Set<Owner>, writes: Set<Owner>) {
            self.reads = reads
            self.writes = writes
        }

        package func covers(_ measured: Self) -> Bool {
            measured.reads.isSubset(of: reads) && measured.writes.isSubset(of: writes)
        }

        package func independent(of other: Self) -> Bool {
            writes.isDisjoint(with: other.reads.union(other.writes))
                && other.writes.isDisjoint(with: reads)
        }
    }

    package var access: Access {
        switch self {
        case .finish, .replace, .cancel: Access(reads: [.subject], writes: [.subject])
        case .peer: Access(reads: [.sibling], writes: [.sibling])
        case .inspect: Access(reads: [.subject, .sibling], writes: [])
        }
    }

    package static var orders: [[Self]] {
        func expand(_ pending: [Self]) -> [[Self]] {
            if pending.isEmpty { return [[]] }
            return pending.flatMap { first in
                expand(pending.filter { $0 != first }).map { [first] + $0 }
            }
        }
        return expand(allCases)
    }

    package static func rule(_ order: [Self]) -> String {
        "boundary/executed/noticeOrder/" + order.map(\.rawValue).joined(separator: "/")
    }

    /// This partition is prescribed independently of the pairwise test.
    /// Preserve all six relative orders of the three competing operations.
    package static func representative(_ order: [Self]) -> [Self] {
        let beforeRead = order.prefix(while: { $0 != .inspect }).contains(.peer)
        var result = order.filter { $0 != .peer }
        result.insert(.peer, at: beforeRead ? 0 : result.endIndex)
        return result
    }
}
