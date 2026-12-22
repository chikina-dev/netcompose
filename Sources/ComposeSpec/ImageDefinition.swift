import Domain
import Foundation
import Images

struct ImageDefinition {
    let name: String
    let generated: Bool
    let source: ImageSource

    init(_ fields: ServiceFields, defaultName: String, base: URL) throws {
        let build = try fields[.build].map { try Self.recipe($0, base: base) }
        let explicitName = try fields[.image]?.string()
        let policy = try fields[.pullPolicy].map(Self.policy)

        name = try ImageName.normalize(explicitName ?? defaultName)
        generated = explicitName == nil
        source = ImageSource(build: build, policy: policy)

        guard !generated || build != nil else { throw Problem("image or build is required") }
        guard build == nil || !name.contains("@") else { throw Problem("Cannot build to a digest") }
        guard policy != .build || build != nil else { throw Problem("pull_policy build requires build") }
        guard !generated || policy != .always else { throw Problem("pull_policy always requires image") }
    }

    private static func policy(_ node: YAMLValue) throws -> PullPolicy {
        guard let value = PullPolicy(rawValue: try node.string()) else {
            throw Problem("\(node.location): expected pull_policy missing, always, never or build")
        }
        return value
    }


    private static func recipe(_ node: YAMLValue, base: URL) throws -> BuildRecipe {
        let fields = try node.isMapping ? node.fields(BuildKey.self) : [.context: node]

        let context = try fields[.context]?.string() ?? "."
        let file = try fields[.dockerfile]?.string() ?? "Dockerfile"
        guard !context.isEmpty, !context.contains("://"), !file.isEmpty else {
            throw Problem("build requires a local context and a Dockerfile path")
        }

        let folder = URL(fileURLWithPath: context, isDirectory: true, relativeTo: base).standardizedFileURL
        let dockerfile = URL(fileURLWithPath: file, relativeTo: folder).standardizedFileURL

        let args = try fields[.args]?.bindings() ?? Bindings()
        for name in args.unset.union(args.values.keys) {
            guard name.wholeMatch(of: /[a-zA-Z_][a-zA-Z_0-9]*/) != nil else {
                throw Problem("Invalid build argument name")
            }
        }

        let target = try fields[.target]?.string()
        if let target, target.isEmpty || target.hasPrefix("-") { throw Problem("Invalid build target") }

        return BuildRecipe(
            context: folder.path,
            dockerfile: dockerfile.path,
            args: args.values,
            target: target
        )
    }


    static func write(_ spec: Spec, source: ImageSource?, to fields: inout ServiceOutput) {
        if !spec.generatedTag { fields[.image] = spec.image }
        fields[.pullPolicy] = source?.policy?.rawValue

        guard let recipe = source?.build else { return }

        var build: [BuildKey: Any] = [.context: recipe.context, .dockerfile: recipe.dockerfile]
        if !recipe.args.isEmpty { build[.args] = recipe.args }
        build[.target] = recipe.target
        fields[.build] = build.yaml
    }
}
