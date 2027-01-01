import ContainerizationOCI
import Domain

public enum ImageName {
    public static func normalize(_ input: String) throws -> String {
        guard !input.isEmpty, !input.hasPrefix("/"), !input.contains("//"),
            !input.contains(where: { $0.isWhitespace })
        else { throw Problem("Invalid image reference") }

        let raw = try Reference.parse(input)
        let domain = raw.domain == "registry-1.docker.io" ? "docker.io" : raw.domain ?? "docker.io"
        let path = domain == "docker.io" && !raw.path.contains("/") ? "library/" + raw.path : raw.path
        let suffix = raw.digest.map { "@" + $0 } ?? ":" + (raw.tag ?? "latest")

        return try Reference.parse(domain + "/" + path + suffix).description
    }
}
