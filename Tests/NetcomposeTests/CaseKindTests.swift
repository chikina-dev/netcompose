import CaseKinds
import Foundation
import NetworkAPI
import Testing

struct CaseKindTests {
    private struct Permit: ~Copyable {}

    @CaseKind
    private enum Decision: ~Copyable {
        case keep
        case start(Permit)
        case resolve(UUID, retry: Bool = false)
        case `default`
    }

    @Test func classifyingDoesNotConsumeThePermit() {
        let decision = Decision.start(Permit())
        let first = decision.kind
        let second = decision.kind

        #expect(first == .start)
        #expect(second == .start)
        guard case .start = consume decision else {
            Issue.record("Expected a launch permit")
            return
        }
    }

    @Test func caseOrderAndNamesAreIndependentOfPayloads() {
        #expect(Decision.Kind.allCases.map(\.rawValue) == ["keep", "start", "resolve", "default"])
        #expect(Decision.keep.kind == .keep)
        #expect(Decision.resolve(UUID()).kind == .resolve)
        #expect(Decision.resolve(UUID(), retry: true).kind == .resolve)
        #expect(Decision.default.kind == .default)
    }

    @Test func publicKindsAreSendableAcrossModules() {
        func requireSendable<T: Sendable>(_ value: T) -> T { value }

        let kind = requireSendable(NetworkCommand.exclude(UUID(), nil).kind)
        #expect(kind == .exclude)
    }


    @Test func addingACaseInvalidatesIncompleteSwitches() throws {
        let original = """
            import CaseKinds

            @CaseKind package enum Step {
                case keep, release(Int)
            }

            package func isMutation(_ kind: Step.Kind) -> Bool {
                switch kind {
                case .keep: false
                case .release: true
                }
            }
            """
        try checkCompilation(original, plugins: ["CaseKindMacros"])

        let changed = original.replacingOccurrences(of: "release(Int)", with: "release(Int), acquire(Int)")
        try checkCompilation(
            changed,
            plugins: ["CaseKindMacros"],
            rejecting: ["switch must be exhaustive", "add missing case: '.acquire'"]
        )
    }

    @Test(arguments: [
        ("struct Invalid {}", "requires an enum"),
        ("enum Empty {}", "requires at least one case"),
        ("enum Overloaded { case start(id: Int), start(name: String) }", "found duplicate case 'start'"),
        (
            """
            enum Conditional {
                case keep
                #if os(macOS)
                case start
                #endif
            }
            """,
            "does not support conditional members"
        ),
    ])
    func rejectsAmbiguousOrIncompleteClassifications(declaration: String, reason: String) throws {
        try checkCompilation(
            "import CaseKinds\n@CaseKind \(declaration)",
            plugins: ["CaseKindMacros"],
            rejecting: ["@CaseKind \(reason)"]
        )
    }
}
