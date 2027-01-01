import Domain
import Foundation
import TestModel
import Testing

/// Compile a private copy. Neither the checkout nor SwiftPM's build cache
/// contains the deliberately invalid transitions.
@Test func lifecycleMutationsAreDetected() throws {
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Domain/Lifecycle.swift")
    let original = try String(contentsOf: source, encoding: .utf8)
    let mutant = original.replacingOccurrences(
        of: "case (.running, .exited): .exited",
        with: """
            case (.running, .exited): .stopped
                    case (.running, .starting): .starting
            """
    )
    try #require(mutant != original)
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let probes = LifecycleModel.inputs.map { input in
        "print(Lifecycle.reduce(.\(input.state), .\(input.event))?.rawValue ?? \"reject\")"
    }
    let script = directory.appendingPathComponent("Mutation.swift")
    try ([mutant] + probes).joined(separator: "\n").write(to: script, atomically: true, encoding: .utf8)

    let pipe = Pipe()
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    #if DEBUG
        let configuration = "debug"
    #else
        let configuration = "release"
    #endif
    let root = source.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let modules = root.appendingPathComponent(".build/\(configuration)")
    process.arguments = [
        "swift", "-swift-version", "6", "-package-name", root.lastPathComponent.lowercased(),
        "-I", modules.path, "-load-plugin-executable", "\(modules.path)/CaseKindMacros#CaseKindMacros",
        script.path,
    ]
    process.standardOutput = pipe
    try process.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)

    let outputs = String(decoding: data, as: UTF8.self).split(separator: "\n")
    try #require(outputs.count == LifecycleModel.inputs.count)
    let violations = zip(LifecycleModel.inputs, outputs).compactMap { input, actual -> String? in
        if actual == (input.destination?.rawValue ?? "reject") { return nil }
        return "\(input.state)/\(input.event)"
    }
    #expect(Set(violations) == ["running/starting", "running/exited"])
}


@Test func lifecycleMutationsAreDetectedAtRecoveryBoundaries() throws {
    let trial = try Evidence.Trial(Evidence.mutations)
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    func declaration(_ path: String, from: String, until: String? = nil) throws -> String {
        let source = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        let start = try #require(source.range(of: from)).lowerBound
        let tail = source[start...]
        if let until {
            let end = try #require(tail.range(of: until)).lowerBound
            return String(tail[..<end])
        }
        return String(tail)
    }

    let guards = [
        try declaration(
            "Sources/Orchestrator/ReconciliationScheduler.swift",
            from: "struct Schedule<Key:",
            until: "actor ReconciliationScheduler"
        ),
        try declaration("Sources/Networking/NetworkProject.swift", from: "struct NetworkProjects"),
        try declaration(
            "Sources/Lifecycle/Publication.swift",
            from: "final class ProjectPublications",
            until: "package struct PublicationProof"
        ),
        try declaration(
            "Sources/Lifecycle/ContainerRuntime.swift",
            from: "struct VMGeneration",
            until: "struct StoppedVM"
        ),
        try declaration(
            "Sources/Lifecycle/RestartHistory.swift",
            from: "package struct ExitUpdate",
            until: "struct RestartBackoff"
        ).replacingOccurrences(of: "package ", with: ""),
        try declaration("Sources/Lifecycle/Restart.swift", from: "enum RetryDelivery"),
        try declaration(
            "Sources/Networking/NetworkAttachment.swift",
            from: "enum NetworkAttachment",
            until: "struct NetworkAttachments"
        ),
        try declaration(
            "Sources/Persistence/StopProgress.swift",
            from: "struct DeletionTargets",
            until: "struct StopProgress"
        ),
        try declaration(
            "Sources/Persistence/RecoveryAttempts.swift",
            from: "struct RecoveryAttempts",
            until: "extension ContainerFiles"
        ),
    ]
    let mutations = [
        ("if awaitingCommit", "if false"),
        ("guard binding == request", "guard binding.lease == request.lease"),
        ("guard remaining.isEmpty", "guard true"),
        ("(0..<3).contains(started)", "(0..<4).contains(started)"),
        (
            "if manual || suppressRetry { next.cancel() }",
            "if manual || suppressRetry { next = RestartHistory() }"
        ),
        ("$0.revision == before.revision", "$0.revision >= before.revision"),
        ("current.id != owner", "current.id == owner"),
        (
            "case .replace(let newer): slots[ticket.key] = newer.map(Slot.waiting)",
            "case .replace: slots[ticket.key] = nil"
        ),
        (
            "slots[key] = deadline.map(Slot.waiting)",
            "if deadline == nil { slots.removeAll() } else { slots[key] = deadline.map(Slot.waiting) }"
        ),
    ]
    let probes = """
        var queue = Schedule<Int>()
        let now = ContinuousClock.now
        queue.request(1, at: now)
        let inspection = queue.takeDue(at: now)[0]
        queue.request(1, at: now)
        queue.finish(inspection, next: nil)
        if queue.next == nil { print("lost-notification") }
        queue.request(2, at: now)
        queue.replace(1, at: nil)
        if queue.takeDue(at: now).map({ $0.key }) != [2] { print("lost-sibling") }

        var projects = NetworkProjects()
        let current = NetworkDefinition(project: "demo", declaration: Declaration(), reservations: .init())
        projects.install(current)
        if (try? projects.release("demo", retiring: ProjectID())) != nil { print("foreign-release") }

        let publications = ProjectPublications()
        var scans = 0
        let rows = await publications.read {
            scans += 1
            if scans == 1 { publications.membershipChanged() }
            return []
        }
        if scans != 2 || !rows.isEmpty { print("mixed-publication") }

        if RetryDelivery.decide(awaitingCommit: true, published: true) != .waitForCommit {
            print("unconfirmed")
        }
        let owner = Owner(project: "demo", service: "app")
        let lease = Lease(instance: InstanceID(), owner: owner, links: [], requests: [])
        let attached = try NetworkAttachment.Attached(NetworkBinding(lease), current: lease)
        if (try? attached.activate(NetworkBinding(lease))) != nil { print("stale") }

        let targets = DeletionTargets(["app": ContainerID()])
        if (try? targets.verify()) != nil { print("unstopped") }
        var budget = RecoveryAttempts()
        for _ in 0..<3 { budget = try budget.reservingNext() }
        if (try? budget.reservingNext()) != nil { print("exhausted") }

        let exit = GuestExit(generation: UUID(), code: 7, error: nil, observedAt: Date(), endedAt: .now)
        for manual in [true, false] {
            let update = ExitUpdate(container: ContainerID(), exit: exit, prior: RestartHistory(), suppressRetry: !manual)
            let saved = try update.merging(with: RestartHistory(), manual: manual)
            if saved.lastExit != update.exit || saved.unconsumed != nil { print("lost-exit") }
        }
        """

    var source = "import Domain\nimport NetworkAPI\nimport Foundation\nimport Synchronization\n"
    source += try declaration("Sources/Networking/NetworkManager.swift", from: "extension Declaration")
    source += try declaration("Sources/Lifecycle/ControllerView.swift", from: "extension ContainerStatus")
    for variant in 0...mutations.count {
        var code = guards.joined(separator: "\n")
        if variant > 0 {
            let (pattern, replacement) = mutations[variant - 1]
            try #require(code.components(separatedBy: pattern).count == 2)
            code = code.replacingOccurrences(of: pattern, with: replacement)
        }
        source += """
            enum Trial\(variant) {
                \(code)
                static func check() async throws {
                    print("case-\(variant)")
                    \(probes)
                }
            }
            try await Trial\(variant).check()

            """
    }

    let main = directory.appendingPathComponent("main.swift")
    let binary = directory.appendingPathComponent("probe")
    try source.write(to: main, atomically: true, encoding: .utf8)
    #if DEBUG
        let modules = root.appendingPathComponent(".build/debug")
    #else
        let modules = root.appendingPathComponent(".build/release")
    #endif
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    compiler.arguments = [
        "swiftc", "-swift-version", "6", "-package-name", root.lastPathComponent.lowercased(),
        "-target", "arm64-apple-macos26.0", "-I", modules.path, main.path,
        modules.appendingPathComponent("Domain.o").path,
        modules.appendingPathComponent("NetworkAPI.o").path, "-o", binary.path,
    ]
    try compiler.run()
    compiler.waitUntilExit()
    try #require(compiler.terminationStatus == 0)

    let output = Pipe()
    let process = Process()
    process.executableURL = binary
    process.standardOutput = output
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
    let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
    try #require(
        lines == [
            "case-0", "case-1", "unconfirmed", "case-2", "stale", "case-3", "unstopped", "case-4",
            "exhausted", "case-5", "lost-exit", "lost-exit", "case-6", "mixed-publication",
            "case-7", "foreign-release", "case-8", "lost-notification", "case-9", "lost-sibling",
        ]
    )
    try trial.finish(.passed)
}


@Test func nodeMutationsInvalidateTheIndependentContracts() throws {
    let trial = try Evidence.Trial([
        SessionVerificationScope.mutation, AttachmentVerificationScope.mutation,
        LogVerificationScope.mutation, RemovalVerificationScope.mutation,
        CreationVerificationScope.mutation, PurgeVerificationScope.mutation,
        RuntimeVerificationScope.mutation, RestartVerificationScope.mutation,
        ActivationVerificationScope.mutation, StopVerificationScope.mutation,
        ProjectVerificationScope.mutation, DaemonVerificationScope.mutation,
    ])
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    func mutate(_ file: String, replacing pattern: String, by replacement: String) throws -> String {
        let source = root.appendingPathComponent("Sources/Domain/\(file).swift")
        let original = try String(contentsOf: source, encoding: .utf8)
        try #require(original.components(separatedBy: pattern).count == 2)
        return original.replacingOccurrences(of: pattern, with: replacement)
    }

    let logs = try mutate(
        "LogRecovery",
        replacing: "self == .clear ? .allow : .deny",
        by: "self == .clear || self == .streamsRestored ? .allow : .deny"
    )
    let removal = try mutate(
        "DiskRemoval",
        replacing: "case .conflict: .reject",
        by: "case .conflict: .perform(.moveDisk)"
    )
    let creation = try mutate(
        "DiskCreation",
        replacing: "case (.configured, .prepare): .perform(.register)",
        by: "case (.configured, .prepare): .perform(.publish)"
    )
    let purge = try mutate(
        "DiskPurge",
        replacing: "case (.conflict, _): .reject",
        by: "case (.conflict, _): .perform(.unlink)"
    )
    let session = try mutate(
        "NetworkReadiness",
        replacing: "case (_, .mutate): .reject",
        by: "case (_, .mutate): .allow"
    )
    let attachment = try mutate(
        "AttachmentLifecycle",
        replacing: "case (_, .stale), (.detached, _), (_, .release): .reject",
        by: "case (_, .stale): .perform(.publish)\n        case (.detached, _), (_, .release): .reject"
    )
    let daemon = try mutate(
        "DaemonLifecycle",
        replacing: "case (.serving, .request): .allow",
        by: "case (.serving, .request), (.draining, .request): .allow"
    )
    let membership = try mutate(
        "ProjectMembership",
        replacing: "case (.vacant, .reserve): .perform(.reserve)",
        by: "case (.vacant, .reserve), (.assigned, .reserve): .perform(.reserve)"
    )
    let names = try #require(membership.range(of: "package enum NameLifecycle:"))
    let stop = try mutate(
        "StopIntent",
        replacing: "case (_, .stale), (_, .acknowledge): .reject",
        by: "case (_, .stale): .perform(.confirm)\n        case (_, .acknowledge): .reject"
    )
    let activation = try mutate(
        "ActivationLifecycle",
        replacing: "case (.committed, .publish): .perform(.expose)",
        by: "case (.committed, .publish), (.undecided, .publish): .perform(.expose)"
    )
    let restart = try mutate(
        "RestartLifecycle",
        replacing: "case (.exited, .dispatch): .perform(.consumeExit)",
        by: "case (.exited, .dispatch), (.dispatched, .dispatch): .perform(.consumeExit)"
    ).replacingOccurrences(
        of: "(.exited, _), (.dispatched, .dispatch): .reject",
        with: "(.exited, _): .reject"
    )
    let runtime = try mutate(
        "RuntimeLifecycle",
        replacing: "case (.running, .execute): .allow",
        by: "case (.running, .execute), (.blocked, .execute): .allow"
    )
    let domain = root.appendingPathComponent("Sources/Domain/Lifecycle.swift")
    let lifecycle = try String(contentsOf: domain, encoding: .utf8)
    let problem = try #require(lifecycle.range(of: "public struct Problem:")).lowerBound

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let script = directory.appendingPathComponent("MutatedNodes.swift")
    let probe = """
        for state in LogRecovery.allCases {
            for input in LogRecovery.Input.allCases where state.decide(input) == .allow {
                print("log/" + state.rawValue + "/" + input.rawValue)
            }
        }
        for state in DiskRemoval.allCases {
            for input in DiskRemoval.Input.allCases where state.decide(input) != .reject {
                print("disk/" + state.rawValue + "/" + input.rawValue)
            }
        }
        for state in DiskCreation.allCases {
            for input in DiskCreation.Input.allCases where state.decide(input) == .perform(.publish) {
                print("create/" + state.rawValue + "/" + input.rawValue)
            }
        }
        for state in NetworkReadiness.allCases where state.decide(.mutate) == .allow {
            print("mutate/" + state.rawValue)
        }
        for state in AttachmentLifecycle.allCases where state.decide(.stale) == .perform(.publish) {
            print("stale/" + state.rawValue)
        }
        for state in DaemonLifecycle.allCases where state.decide(.request) == .allow {
            print("admit/" + state.rawValue)
        }
        for state in NameLifecycle.allCases where state.decide(.reserve) == .perform(.reserve) {
            print("reserve/" + state.rawValue)
        }
        for state in StopIntent.allCases where state.decide(.stale) == .perform(.confirm) {
            print("stop/" + state.rawValue)
        }
        for state in ActivationLifecycle.allCases where state.decide(.publish) == .perform(.expose) {
            print("publish/" + state.rawValue)
        }
        for state in RestartLifecycle.allCases where state.decide(.dispatch) == .perform(.consumeExit) {
            print("dispatch/" + state.rawValue)
        }
        for state in RuntimeLifecycle.allCases where state.decide(.execute) == .allow {
            print("exec/" + state.rawValue)
        }
        for state in DiskPurge.allCases {
            for input in DiskPurge.Input.allCases where state.decide(input) == .perform(.unlink) {
                print("purge/" + state.rawValue + "/" + input.rawValue)
            }
        }
        """
    try [
        String(lifecycle[problem...]), logs, removal, creation, purge, runtime, session, attachment, restart,
        activation, stop, String(membership[names.lowerBound...]), daemon, probe,
    ]
    .joined(
        separator: "\n"
    )
    .write(to: script, atomically: true, encoding: .utf8)

    let compiler = Process()
    let pipe = Pipe()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    compiler.arguments = ["swift", "-swift-version", "6", "-package-name", "probe", script.path]
    compiler.standardOutput = pipe
    try compiler.run()
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    compiler.waitUntilExit()
    try #require(compiler.terminationStatus == 0)

    var expected = Set<String>()
    for state in LogRecovery.allCases {
        for input in LogRecovery.Input.allCases {
            if case .allow = LogVerificationScope.expected(state, input) {
                expected.insert("log/\(state.rawValue)/\(input.rawValue)")
            }
        }
    }
    for state in DiskRemoval.allCases {
        for input in DiskRemoval.Input.allCases {
            if case .deny = RemovalVerificationScope.expected(state, input) { continue }
            expected.insert("disk/\(state.rawValue)/\(input.rawValue)")
        }
    }
    for state in DiskCreation.allCases {
        for input in DiskCreation.Input.allCases {
            if case .write(.publish, _) = CreationVerificationScope.expected(state, input) {
                expected.insert("create/\(state.rawValue)/\(input.rawValue)")
            }
        }
    }
    for state in DiskPurge.allCases {
        for input in DiskPurge.Input.allCases {
            if case .write(.unlink, _) = PurgeVerificationScope.expected(state, input) {
                expected.insert("purge/\(state.rawValue)/\(input.rawValue)")
            }
        }
    }
    for state in NetworkReadiness.allCases {
        if case .allow = SessionVerificationScope.expected(state, .mutate) {
            expected.insert("mutate/\(state.rawValue)")
        }
    }
    for state in AttachmentLifecycle.allCases {
        if case .write(.publish, _) = AttachmentVerificationScope.expected(state, .stale) {
            expected.insert("stale/\(state.rawValue)")
        }
    }
    for state in DaemonLifecycle.allCases {
        if case .allow = DaemonVerificationScope.expected(state, .request) {
            expected.insert("admit/" + state.rawValue)
        }
    }
    for state in NameLifecycle.allCases {
        if case .write(.reserve, _) = ProjectVerificationScope.expected(state, .reserve) {
            expected.insert("reserve/" + state.rawValue)
        }
    }
    for state in StopIntent.allCases {
        if case .write(.confirm, _) = StopVerificationScope.expected(state, .stale) {
            expected.insert("stop/" + state.rawValue)
        }
    }
    for state in ActivationLifecycle.allCases {
        if case .write(.expose, _) = ActivationVerificationScope.expected(state, .publish) {
            expected.insert("publish/" + state.rawValue)
        }
    }
    for state in RestartLifecycle.allCases {
        if case .write(.consumeExit, _) = RestartVerificationScope.expected(state, .dispatch) {
            expected.insert("dispatch/" + state.rawValue)
        }
    }
    for state in RuntimeLifecycle.allCases {
        if case .allow = RuntimeVerificationScope.expected(state, .execute) {
            expected.insert("exec/" + state.rawValue)
        }
    }
    let allowed = Set(String(decoding: output, as: UTF8.self).split(separator: "\n").map(String.init))
    try #require(
        allowed.symmetricDifference(expected) == [
            "admit/draining", "reserve/assigned", "stop/none", "stop/interrupting", "stop/interrupted",
            "stop/unsaved",
            "publish/undecided", "dispatch/dispatched", "mutate/unclaimed", "mutate/owned",
            "mutate/builderCleared",
            "stale/detached", "stale/attached", "stale/active",
            "exec/blocked", "log/streamsRestored/read", "log/streamsRestored/launch", "disk/conflict/remove",
            "disk/conflict/resume", "create/configured/prepare", "purge/conflict/inspect",
            "purge/conflict/resume",
        ]
    )
    try trial.finish(.passed)
}
