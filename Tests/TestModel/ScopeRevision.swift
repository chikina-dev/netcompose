/// Differences between a model and an intentionally mutated graph.
package struct ScopeRevision {
    package let added: [String]
    package let removed: [String]

    package init(previous: Set<String>, current: Set<String>) {
        added = current.subtracting(previous).sorted()
        removed = previous.subtracting(current).sorted()
    }
}
