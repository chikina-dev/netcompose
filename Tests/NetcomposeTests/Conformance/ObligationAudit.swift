import TestModel
import Testing

/// The external subject has already been checked against the fixture's
/// container and lease. Each history has exactly one such generation.
struct ObligationAudit {
    private enum Holder { case sender, receiver }
    private enum Subject { case allocation }

    private var tracker = ObligationTracker<Subject, Holder>()
    private var holder = Holder.sender
    private var applications = 0

    mutating func check(_ step: ObligationRun.Step) throws {
        let current = step.observation
        guard !(current.runningSender && current.runningReceiver) else { throw ObligationInvariant.exclusive }

        switch step.action {
        case .begin: throw ObligationInvariant.complete
        case .accept:
            try tracker.require(.allocation, by: .sender)
        case .handoff:
            guard current.receiver, current.accepted else { throw ObligationInvariant.transferred }
            try tracker.transfer(.allocation, from: .sender, acceptedBy: .receiver)
            holder = .receiver
        case .forgetSender:
            guard holder == .receiver, current.receiver else { throw ObligationInvariant.transferred }
        case .apply:
            try tracker.verify(.allocation, owner: holder)
            applications += 1
        case .confirm:
            guard applications == 1 else { throw ObligationInvariant.retained }
            try tracker.resolve(.allocation, by: holder)
        case .cancel:
            guard applications == 0 else { throw ObligationInvariant.authorized }
            try tracker.resolve(.allocation, by: holder)
        case .start, .interrupt, .rescan, .read: break
        }

        guard current.effects == applications, applications <= 1 else { throw ObligationInvariant.exclusive }
        guard current.accepted == (holder == .receiver) else { throw ObligationInvariant.transferred }
        if tracker.outstanding.contains(.allocation) {
            guard current.outcome == .open, holder == .sender ? current.sender : current.receiver
            else { throw ObligationInvariant.retained }
            if current.runningSender && holder != .sender || current.runningReceiver && holder != .receiver {
                throw ObligationInvariant.authorized
            }
        } else if current.outcome == .open || current.sender || current.receiver {
            throw ObligationInvariant.retained
        }
    }
}


extension ModelConformance {
    /// Alter only an intermediate observation in a successful run. The
    /// terminal observation must remain identical and cannot hide the fault.
    func checkMutations(_ capture: ObligationCapture, graph: ModelGraph<ObligationNode>) throws {
        typealias Action = ObligationNode.Action
        let prefix: [Action] = [.accept, .handoff, .start, .forgetSender, .apply, .confirm]
        let original = try #require(capture.runs.first { $0.edge == nil && $0.actions == prefix })

        func reject(
            _ check: ObligationNode.Check,
            at action: Action,
            expecting violation: ObligationInvariant,
            change: (inout ObligationNode) -> Void
        ) throws {
            try self.check(check) {
                var run = original
                let offset = try #require(run.actions.firstIndex(of: action))
                change(&run.steps[offset].observation)
                try #require(run.current == original.current)
                var audit = ObligationAudit()
                for step in run.steps.prefix(offset) { try audit.check(step) }
                try #require(throws: violation) { try audit.check(run.steps[offset]) }
                try #require(throws: ModelViolation.self) { try graph.verifySteps(run) }
            }
        }

        try reject(.lostEvidence, at: .accept, expecting: .retained) { $0.sender = false }
        try reject(.prematureForgetting, at: .handoff, expecting: .transferred) {
            $0.sender = false
            $0.receiver = false
        }
        try reject(.concurrentExecution, at: .start, expecting: .exclusive) { $0.runningSender = true }
        try reject(.duplicateEffect, at: .apply, expecting: .exclusive) { $0.effects = 2 }
        try reject(.staleOwner, at: .start, expecting: .authorized) {
            $0.runningReceiver = false
            $0.runningSender = true
        }
        try check(.hiddenStep) {
            for index in original.steps.indices.dropLast() {
                var run = original
                run.steps.remove(at: index)
                try #require(throws: ModelViolation.self) { try graph.verifySteps(run) }
            }
        }
    }
}
