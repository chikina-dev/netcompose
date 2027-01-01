import Domain
import NetworkAPI

/// All VM launches use the same delivery boundary. A missing input can
/// reject a dispatch, but cannot authorize acquiring or releasing a resource.
enum VMReconciliation {
    static func dispatch(
        _ request: Controller.VMDeclaration,
        attachment: Lease,
        on member: Controller,
        using permit: MutationPermit
    ) async throws {
        try await member.launches.run {
            try await member.dispatchVM(request, allocation: attachment, using: permit)
        }
    }
}
