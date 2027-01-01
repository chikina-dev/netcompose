import CaseKinds
import Foundation

public struct ContainerStatus: Sendable {
    public let identity: UUID
    public let service: String
    public let state: State
    public let lastExit: Int32?
    public let restartPending: Bool
    private let awaitingExitWrite: Bool

    public var followsLogs: Bool {
        restartPending || awaitingExitWrite || [.starting, .running, .stopping].contains(state)
    }

    public init(
        identity: UUID,
        service: String,
        state: State,
        lastExit: Int32?,
        restartPending: Bool = false,
        awaitingExitWrite: Bool = false
    ) {
        self.identity = identity
        self.service = service
        self.state = state
        self.lastExit = lastExit
        self.restartPending = restartPending
        self.awaitingExitWrite = awaitingExitWrite
    }
}


public enum State: String, Codable, Sendable, CaseIterable {
    case absent
    case creating, created
    case starting, running
    case stopping, stopped, exited
    case removing, failed
}

public enum Action: String, Codable, Sendable, CaseIterable {
    case up, start, stop, restart, exec, down
}


public enum Step: Equatable, Sendable, CaseIterable { case prepare, start, stop, remove, exec }

@CaseKind
public enum Plan: Equatable, Sendable {
    case perform([Step])
    case reject, wait, reconcile
}


public enum Lifecycle {
    public static func plan(_ state: State, _ operation: Action) -> Plan {
        switch state {
        case .creating, .starting, .stopping, .removing:
            return operation == .exec ? .reject : .wait

        case .absent:
            switch operation {
            case .up: return .perform([.prepare, .start])
            case .stop, .down: return .perform([])
            default: return .reject
            }

        case .created, .stopped, .exited:
            switch operation {
            case .up, .start, .restart: return .perform([.start])
            case .stop: return .perform([])
            case .down: return .perform([.remove])
            case .exec: return .reject
            }

        case .running:
            switch operation {
            case .up, .start: return .perform([])
            case .stop: return .perform([.stop])
            case .restart: return .perform([.stop, .start])
            case .exec: return .perform([.exec])
            case .down: return .perform([.stop, .remove])
            }

        case .failed:
            switch operation {
            case .up, .stop, .down: return .reconcile
            default: return .reject
            }
        }
    }
}


public enum Event: Sendable, CaseIterable {
    case preparing, prepared
    case starting, started
    case stopping, stopped, exited
    case removing, removed
    case failed
}

extension Lifecycle {
    /// An exit event means both wait and VM cleanup completed.
    public static func reduce(_ state: State, _ event: Event) -> State? {
        switch (state, event) {
        case (.absent, .preparing): .creating
        case (.creating, .prepared): .created

        case (.created, .starting), (.stopped, .starting), (.exited, .starting): .starting
        case (.starting, .started): .running

        case (.running, .stopping): .stopping
        case (.stopping, .stopped): .stopped
        case (.running, .exited): .exited

        case (.created, .removing), (.stopped, .removing), (.exited, .removing): .removing
        case (.removing, .removed): .absent

        case (_, .failed): .failed
        default: nil
        }
    }
}


@CaseKind
public enum RestartPolicy: Sendable, Codable, Equatable {
    case no, always, unlessStopped
    case onFailure(Int?)

    public init(_ text: String) throws {
        switch text {
        case "no": self = .no
        case "always": self = .always
        case "unless-stopped": self = .unlessStopped
        case "on-failure": self = .onFailure(nil)
        default:
            guard text.hasPrefix("on-failure:"), let limit = Int(text.dropFirst("on-failure:".count)),
                limit >= 0
            else { throw Problem("Invalid restart policy") }

            self = .onFailure(limit == 0 ? nil : limit)
        }
    }

    public func shouldRetry(exit: Int32?, retries: Int) -> Bool {
        switch self {
        case .no: false
        case .always, .unlessStopped: true
        case .onFailure(let limit): exit.map { $0 != 0 } == true && retries < (limit ?? Int.max)
        }
    }

    public func restoreAfterDaemonRestart(manualStop: Bool) -> Bool {
        switch kind {
        case .always: true
        case .unlessStopped: !manualStop
        case .no, .onFailure: false
        }
    }
}


public struct Problem: Error, CustomStringConvertible {
    public let description: String

    public init(_ message: String) { description = message }
}
