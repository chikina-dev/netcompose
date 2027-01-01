import Domain
import Foundation
@_spi(Orchestration) import Lifecycle
import NetworkAPI

extension ProjectIntent {
    /// Each service keeps its own address claims, including siblings
    /// that have not yet had a chance to acquire an allocation.
    func protectedAddresses(for name: String, additional: [String: Set<String>]) -> [String: Set<String>] {
        let saved = NetworkReservations(members.compactMapValues { $0.boot?.spec })
        return additional.merging(saved.reserved(excluding: [name])) { $0.union($1) }
    }
}
