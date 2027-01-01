import ContainerizationArchive
import Darwin
import Domain
import Foundation

struct ContextArchive {
    let root: URL
    let dockerfile: URL

    init(_ recipe: BuildRecipe) throws {
        guard recipe.context.hasPrefix("/"), recipe.dockerfile.hasPrefix("/") else {
            throw Problem("Expected absolute build context and Dockerfile paths")
        }
        let folder = URL(fileURLWithPath: recipe.context, isDirectory: true).standardizedFileURL
        root = try Self.canonicalDirectory(folder)
        let file = URL(fileURLWithPath: recipe.dockerfile).standardizedFileURL
        if file.path.hasPrefix(folder.path + "/") {
            let relative = String(file.path.dropFirst(folder.path.count + 1))
            dockerfile = root.appendingPathComponent(relative)
        } else {
            let parent = try Self.canonicalDirectory(file.deletingLastPathComponent())
            dockerfile = parent.appendingPathComponent(file.lastPathComponent)
        }
        _ = try Self.openFile(dockerfile)
    }

    private func readIgnore() throws -> String {
        let candidates = [
            dockerfile.appendingPathExtension("dockerignore"), root.appendingPathComponent(".dockerignore"),
        ]
        guard let rules = try candidates.first(where: Self.exists) else { return "" }

        let input = try Self.openFile(rules)
        let data = try input.read(upToCount: 1024 * 1024 + 1) ?? Data()
        guard data.count <= 1024 * 1024, let text = String(data: data, encoding: .utf8) else {
            throw Problem("Invalid or oversized \(rules.lastPathComponent)")
        }
        return text
    }

    private static func exists(_ file: URL) throws -> Bool {
        var info = stat()
        if lstat(file.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw Problem("Cannot inspect \(file.path)")
    }

    // Foundation can shorten /private/tmp to the /tmp symlink. O_NOFOLLOW_ANY
    // needs the physical directory, including all of its ancestors.
    private static func canonicalDirectory(_ url: URL) throws -> URL {
        guard let resolved = realpath(url.path, nil) else { throw Problem("Missing directory: \(url.path)") }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    static func openFile(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Problem("Cannot open build input: \(url.path)") }

        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw Problem("Expected regular file: \(url.path)")
        }
        return file
    }

    /// Stage the external definition alongside the tar, without adding it to COPY's inputs.
    func snapshot(in directory: URL, output: URL) throws -> Transfers {
        let input = directory.appendingPathComponent("context.tar")
        let definitions = directory.appendingPathComponent("definition", isDirectory: true)
        try FileManager.default.createDirectory(at: definitions, withIntermediateDirectories: false)

        let staged = try Self.canonicalDirectory(definitions).appendingPathComponent(
            dockerfile.lastPathComponent
        )
        let file = try Self.openFile(dockerfile)
        let original = try Self.attributes(file)
        try Data().write(to: staged, options: .withoutOverwriting)
        let copy = try FileHandle(forWritingTo: staged)
        while let bytes = try file.read(upToCount: 256 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            try copy.write(contentsOf: bytes)
        }
        try copy.close()

        try write(to: input)
        try Self.verify(original, file: Self.openFile(dockerfile), path: dockerfile.path)

        return Transfers(input: input, output: output, dockerfile: staged)
    }


    func write(to url: URL) throws {
        let output = try Self.canonicalDirectory(url.deletingLastPathComponent())
        guard output.path != root.path, !output.path.hasPrefix(root.path + "/"), root.path != "/" else {
            throw Problem("Build context must not contain the build workspace")
        }
        let rules = try readIgnore()
        let ignore = try DockerIgnore(rules)
        let writer = try ArchiveWriter(format: .paxRestricted, filter: .none, file: url)
        let directory = WriteEntry(writer)
        var info = stat()
        guard lstat(root.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            throw Problem("Invalid build context: \(root.path)")
        }
        directory.modificationDate = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
        directory.path = "."
        directory.fileType = .directory
        directory.permissions = 0o755
        try writer.writeEntry(entry: directory, data: Data())
        try visit("", writer: writer, ignore: ignore)
        try writer.finishEncoding()

        guard try readIgnore().utf8.elementsEqual(rules.utf8) else {
            throw Problem(".dockerignore changed while preparing the build context")
        }
    }

    private func visit(_ parent: String, writer: ArchiveWriter, ignore: DockerIgnore) throws {
        let directory = root.appendingPathComponent(parent)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()

        for name in names {
            try Task.checkCancellation()
            let path = parent.isEmpty ? name : parent + "/" + name
            let selection = ignore.selection(for: path)
            if selection == .skip { continue }
            let url = directory.appendingPathComponent(name)
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw Problem("Cannot stat \(path)") }

            let isDirectory = info.st_mode & S_IFMT == S_IFDIR
            if selection == .include {
                try add(url, path: path, info: info, writer: writer)
            }

            if isDirectory {
                try visit(path, writer: writer, ignore: ignore)
            }
        }
    }

    private func add(_ url: URL, path: String, info: stat, writer: ArchiveWriter) throws {
        let entry = WriteEntry(writer)
        entry.pathUtf8 = path
        entry.modificationDate = Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))
        entry.permissions = info.st_mode & 0o777
        entry.size = 0
        let file: FileHandle?

        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            entry.fileType = .directory
            file = nil
        case S_IFLNK:
            entry.fileType = .symbolicLink
            entry.symlinkTarget = try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
            file = nil
        case S_IFREG:
            entry.fileType = .regular
            entry.size = info.st_size
            let opened = try Self.openFile(url)
            try Self.verify(info, file: opened, path: path)
            file = opened
        default:
            throw Problem("Unsupported build input: \(path)")
        }

        let transaction = writer.makeTransactionWriter()
        try transaction.writeHeader(entry: entry)
        if let file {
            var remaining = info.st_size
            while remaining > 0 {
                try Task.checkCancellation()
                guard let data = try file.read(upToCount: Int(min(remaining, 256 * 1024))), !data.isEmpty
                else {
                    throw Problem("File changed while archiving: \(path)")
                }
                try data.withUnsafeBytes { try transaction.writeChunk(data: $0) }
                remaining -= Int64(data.count)
            }
            try Self.verify(info, file: file, path: path)
        }
        try transaction.finish()
    }


    private static func attributes(_ file: FileHandle) throws -> stat {
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0 else { throw Problem("Cannot inspect build input") }
        return info
    }

    private static func verify(_ original: stat, file: FileHandle, path: String) throws {
        let current = try attributes(file)
        guard original.st_dev == current.st_dev, original.st_ino == current.st_ino,
            original.st_size == current.st_size,
            original.st_ctimespec.tv_sec == current.st_ctimespec.tv_sec,
            original.st_ctimespec.tv_nsec == current.st_ctimespec.tv_nsec
        else {
            throw Problem("File changed while archiving: \(path)")
        }
    }
}


struct DockerIgnore {
    private struct Rule {
        let include: Bool
        let pattern: [String]

        func matches(_ path: [String]) -> Bool {
            var positions: Set<Int> = [0]
            for (index, component) in pattern.enumerated() {
                if component == "**" {
                    guard let first = positions.min() else { return false }
                    // A trailing slash followed by ** selects descendants, not the parent.
                    if index == pattern.count - 1 { return first < path.count }
                    positions = Set(first...path.count)
                } else {
                    positions = Set(
                        positions.compactMap { i in
                            guard i < path.count, fnmatch(component, path[i], 0) == 0 else { return nil }
                            return i + 1
                        }
                    )
                }
            }
            return !positions.isEmpty
        }

        func canIncludeChild(of path: [String]) -> Bool {
            guard include else { return false }
            for (component, name) in zip(pattern, path) {
                if component == "**" { return true }
                if fnmatch(component, name, 0) != 0 { return false }
            }
            return pattern.count > path.count
        }
    }

    enum Selection { case include, traverse, skip }

    private let rules: [Rule]

    init(_ text: String) throws {
        let contents = text.dropFirst(text.first == "\u{feff}" ? 1 : 0)
        rules = try contents.split(whereSeparator: \.isNewline).compactMap { raw in
            if raw.hasPrefix("#") { return nil }
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line == "." { return nil }
            let include = line.hasPrefix("!")
            if include { line = String(line.dropFirst()).trimmingCharacters(in: .whitespaces) }
            let pattern = line.split(separator: "/").map(String.init).filter { $0 != "." }
            guard !pattern.isEmpty, !pattern.contains(".."), !line.contains("["), !line.contains("\\"),
                pattern.allSatisfy({ !$0.contains("**") || $0 == "**" })
            else {
                throw Problem("Unsupported .dockerignore pattern: \(raw)")
            }
            return Rule(include: include, pattern: pattern)
        }
    }

    func selection(for path: String) -> Selection {
        let components = path.split(separator: "/").map(String.init)
        var visitChildren = false
        for rule in rules.reversed() {
            if rule.matches(components) {
                if rule.include { return .include }
                return visitChildren ? .traverse : .skip
            }
            if rule.canIncludeChild(of: components) { visitChildren = true }
        }
        return .include
    }
}
