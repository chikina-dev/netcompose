import TestModel
import Testing

extension RecoveryContractTests {
    @Test(arguments: NetworkFailure.required)
    func networkFailureDuringLaunchAndRecovery(_ scenario: NetworkFailure) async throws {
        try await checkRecovery(RecoveryScenario(scenario), rule: Evidence.network(scenario))
    }
}
