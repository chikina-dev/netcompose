/// Classify an enum without extracting or consuming its associated values.
@attached(member, names: named(Kind), named(kind))
package macro CaseKind() = #externalMacro(module: "CaseKindMacros", type: "CaseKindMacro")
