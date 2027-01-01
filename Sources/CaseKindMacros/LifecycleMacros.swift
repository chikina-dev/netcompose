import SwiftSyntax
import SwiftSyntaxBuilder
import SwiftSyntaxMacros

/// These declarations describe stored fields only. Reject unsupported syntax
/// rather than silently skipping a source or constructing partial evidence.
private struct Field {
    let name: String
    let type: String

    static func read(_ declaration: some DeclGroupSyntax, immutable: Bool) throws -> [Field] {
        guard let structure = declaration.as(StructDeclSyntax.self) else {
            throw MacroExpansionErrorMessage("Expected a struct")
        }

        var fields = [Field]()
        for member in structure.memberBlock.members {
            guard let variable = member.decl.as(VariableDeclSyntax.self),
                variable.attributes.isEmpty,
                !variable.modifiers.contains(where: { $0.name.text == "static" || $0.name.text == "lazy" }),
                variable.bindings.count == 1, let binding = variable.bindings.first,
                binding.initializer == nil, binding.accessorBlock == nil,
                let identifier = binding.pattern.as(IdentifierPatternSyntax.self),
                let type = binding.typeAnnotation?.type
            else {
                throw MacroExpansionErrorMessage("Declare one typed stored property per member")
            }
            if immutable && variable.bindingSpecifier.text != "let" {
                throw MacroExpansionErrorMessage("Evidence fields must be immutable")
            }
            fields.append(
                Field(name: identifier.identifier.trimmedDescription, type: type.trimmedDescription)
            )
        }

        guard !fields.isEmpty else { throw MacroExpansionErrorMessage("Expected at least one field") }
        return fields
    }
}


struct EvidenceMacro: MemberMacro {
    static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        let fields = try Field.read(declaration, immutable: true)
        let inheritance =
            declaration.inheritanceClause?.inheritedTypes.map { $0.type.trimmedDescription } ?? []
        if node.attributeName.trimmedDescription.split(separator: ".").last == "Permit",
            !inheritance.contains("~Copyable")
        {
            throw MacroExpansionErrorMessage("A permit must explicitly declare ~Copyable")
        }
        if inheritance.contains(where: {
            ["Codable", "Decodable"].contains(String($0.split(separator: ".").last ?? ""))
        }) {
            throw MacroExpansionErrorMessage("Evidence cannot be decoded")
        }

        let parameters = fields.map { "\($0.name): \($0.type)" }.joined(separator: ", ")
        let body = fields.map { "self.\($0.name) = \($0.name)" }.joined(separator: "\n")
        return [
            """
            fileprivate init(\(raw: parameters)) {
                \(raw: body)
            }
            """
        ]
    }
}


struct WorkGroupMacro: MemberMacro {
    static func expansion(
        of node: AttributeSyntax,
        providingMembersOf declaration: some DeclGroupSyntax,
        conformingTo protocols: [TypeSyntax],
        in context: some MacroExpansionContext
    ) throws -> [DeclSyntax] {
        let fields = try Field.read(declaration, immutable: false)
        let cases = fields.map { "case \($0.name)(\($0.type).Work)" }.joined(separator: "\n")
        let collect = fields.map {
            "items.append(contentsOf: self.\($0.name).pendingWork.map(Work.\($0.name)))"
        }.joined(separator: "\n")

        return [
            """
            enum Work: Sendable {
                \(raw: cases)
            }
            """,
            """
            var pendingWork: [Work] {
                var items = [Work]()
                \(raw: collect)
                return items
            }
            """,
        ]
    }
}
