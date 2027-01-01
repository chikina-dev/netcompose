import Domain
import Lifecycle

struct ReservationPlan {
    let inherited: NetworkReservations
    let update: NetworkReservations?

    init(
        _ action: Action,
        anchor: (any ReservationReader)?,
        declaration: NetworkReservations?,
        selected: Set<String>
    ) throws {
        guard let anchor, action == .up || action == .start || action == .restart else {
            inherited = NetworkReservations()
            update = nil
            return
        }

        let subset = action != .up && !selected.isEmpty ? selected : nil
        let previous = try anchor.reservations(validating: subset)
        if action == .up, let declaration {
            inherited = NetworkReservations()
            update = previous == declaration ? nil : declaration
        } else {
            inherited = previous
            update = nil
        }
    }
}
