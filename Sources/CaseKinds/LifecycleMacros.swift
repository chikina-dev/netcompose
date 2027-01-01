/// Only code in the issuing file may construct a permit. Declare ~Copyable explicitly.
@attached(member, names: named(init))
package macro Permit() = #externalMacro(module: "CaseKindMacros", type: "EvidenceMacro")

/// Receipts shared between multiple checks may remain copyable.
@attached(member, names: named(init))
package macro Receipt() = #externalMacro(module: "CaseKindMacros", type: "EvidenceMacro")

/// Collect every declared source, preserving both its identity and its work type.
@attached(member, names: named(Work), named(pendingWork))
package macro WorkGroup() = #externalMacro(module: "CaseKindMacros", type: "WorkGroupMacro")
