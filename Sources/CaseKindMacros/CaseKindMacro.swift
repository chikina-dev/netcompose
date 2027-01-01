import SwiftCompilerPlugin
import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

@main
struct CaseKindPlugin: CompilerPlugin {
    let providingMacros: [Macro.Type] = [CaseKindMacro.self, EvidenceMacro.self, WorkGroupMacro.self]
}


struct CaseKindMacro: MemberMacro {
    static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        guard let enumeration = declaration.as(EnumDeclSyntax.self) else {
            throw MacroExpansionErrorMessage("@CaseKind requires an enum")
        }

        let names = try caseNames(in: enumeration)
        let access = enumeration.modifiers.first { $0.name.text == "package" || $0.name.text == "public" }
        let visibility = access.map { $0.name.text + " " } ?? ""

        let cases = names.map { "case \($0)" }.joined(separator: "\n")
        let branches = names.map { "case .\($0): .\($0)" }.joined(separator: "\n")

        return [
            """
            \(raw: visibility)enum Kind: String, CaseIterable, Sendable {
                \(raw: cases)
            }
            """,
            """
            \(raw: visibility)var kind: Kind {
                switch self {
                \(raw: branches)
                }
            }
            """,
        ]
    }


    private static func caseNames(in enumeration: EnumDeclSyntax) throws -> [String] {
        var names: [String] = []
        var seen = Set<String>()

        for member in enumeration.memberBlock.members {
            if member.decl.is(IfConfigDeclSyntax.self) {
                throw MacroExpansionErrorMessage("@CaseKind does not support conditional members")
            }
            guard let declaration = member.decl.as(EnumCaseDeclSyntax.self) else { continue }

            for element in declaration.elements {
                let name = element.name.identifier?.name ?? element.name.text
                guard seen.insert(name).inserted else {
                    throw MacroExpansionErrorMessage("@CaseKind found duplicate case '\(name)'")
                }
                names.append(element.name.trimmedDescription)
            }
        }

        guard !names.isEmpty else { throw MacroExpansionErrorMessage("@CaseKind requires at least one case") }
        return names
    }
}
