extension RecoveryScenario.Effect {
    var observableInNormalRun: Bool {
        switch self {
        case .stopProgress, .stopConfirmed, .restartIntent, .resolveRestart, .activateRecord, .deletingRecord,
            .inventory, .reservations, .abortIntent, .abortConfirmed, .subnetConfirmed:
            false
        case .admission, .registerDisk, .stopIntent, .dispatch, .decide, .forgetDisk, .finish: false
        case .reset, .inspect, .prepare, .commit, .attach, .activate, .abort, .detach, .release, .restore,
            .declare, .unpack, .launch, .stop, .advance:
            true
        }
    }
}

/// Fault injection has a finer boundary than the inter-node Recovery model.
/// A site identifies an occurrence within one effect, not a global execution order.
package struct RecoveryFaultSites {
    package typealias Effect = RecoveryScenario.Effect

    package struct Site {
        package let effect: Effect
        package let ordinal: Int
    }

    package private(set) var sites = [Site]()
    private var counts = [Effect: Int]()
    private(set) var publicationRead: Int?

    package subscript(_ effect: Effect) -> Int { counts[effect, default: 0] }

    fileprivate mutating func include(_ effects: Effect...) {
        for effect in effects {
            counts[effect, default: 0] += 1
            sites.append(Site(effect: effect, ordinal: self[effect]))
        }
    }

    fileprivate mutating func publication() {
        include(.inspect, .finish)
        publicationRead = self[.inspect]
    }
}


extension RecoveryScenario {
    package var faultSites: RecoveryFaultSites {
        var sites = RecoveryFaultSites()
        if operation == .shutdown {
            sites.include(.reset, .inspect)
            if primary.effect == .release && primary.timing == .before { sites.include(.inspect, .release) }
            sites.include(.restore)
            return sites
        }

        sites.include(.inspect)
        includeStopAndDetach(in: &sites)
        includeDecision(in: &sites)
        includeRetainedResources(in: &sites)

        if resumesRestart {
            sites.include(.admission)
            if primary.effect == .stop { sites.include(.advance, .inspect) }
            sites.include(.dispatch, .launch, .attach, .activate, .activateRecord, .decide)
            sites.publication()
        }
        sites.include(.inspect)
        if secondary == nil && outcome != .running { sites.include(.reset) }
        return sites
    }


    private func includeStopAndDetach(in sites: inout RecoveryFaultSites) {
        let retry = operation == .stop && steps.contains(.repeatStop)
        switch primary.effect {
        case .stopIntent, .stopProgress: sites.include(.stopIntent, .stopProgress, .stopConfirmed)
        case .stopConfirmed: sites.include(.stopConfirmed)
        case .activateRecord where operation == .restart: sites.include(.resolveRestart)
        case .stop:
            sites.include(.stop)
            if primary.timing == .before {
                sites.include(.detach)
                if !retry { sites.include(.inspect) }
            }
            if operation != .restart { sites.include(.stopConfirmed) }
        default: break
        }

        let retainedStop = operation == .stop && !retry && primary.effect != .detach
        if retainedStop || (operation == .down && outcome == .stopped) {
            // The allocation owner verifies the last known binding before the first return.
            sites.include(.inspect)
        }
        if hasStaleAttachment {
            // A repeated stop verifies and detaches before its only release.
            sites.include(.inspect, .detach)
            // Automatic cleanup verifies the retained lease before reserving a retry.
            if !retry && [.start, .restart, .stop].contains(operation) { sites.include(.inspect) }
        }
    }

    private func includeDecision(in sites: inout RecoveryFaultSites) {
        let before = primary.timing == .before
        switch operation {
        case .up:
            if hasStaleAttachment { sites.include(.inspect, .abort) }
            if expectsCommit {
                if primary.effect == .commit && before { sites.include(.commit) }
                sites.include(.stopIntent, .stopProgress, .stop, .detach, .stopConfirmed, .finish)
            }
        case .rollback:
            if primary.effect == .abortIntent || (primary.effect == .abort && before) {
                sites.include(.abort)
            }
            if primary.effect == .abortIntent {
                sites.include(.finish)
            } else if [.abort, .abortConfirmed].contains(primary.effect) {
                sites.include(.abortConfirmed)
            }
        case .down:
            if before && [.commit, .detach].contains(primary.effect) { sites.include(.commit) }
            if outcome == .absent && (primary.effect != .detach || before) {
                sites.include(.forgetDisk)
                if primary.effect != .forgetDisk { sites.include(.finish) }
            }
        case .releaseSubnet: sites.include(.declare, .subnetConfirmed)
        case .restart, .start, .stop:
            if operation == .start && hasStaleAttachment { sites.include(.release) }
            if primary.effect == .finish { sites.publication() }
        case .shutdown: break
        }
    }

    private func includeRetainedResources(in sites: inout RecoveryFaultSites) {
        if outcome == .stopped {
            switch operation {
            case .stop where primary.effect == .detach && primary.timing == .after: break
            case .stop, .restart, .down: sites.include(.release)
            default: break
            }
        }
        if operation == .up && expectsCommit { sites.include(.release) }
        if outcome != .absent { sites.include(.restore) }
    }


    /// Retirement no longer waits for the network receipt. Both faults occur during down.
    package var interruptsIndependentRetirement: Bool {
        operation == .down && secondary?.effect == .forgetDisk && primary.effect != .forgetDisk
    }

    // With no surviving attachment, the replacement failure itself releases the lease.
    var releasesDuringRestart: Bool {
        operation == .restart && !hasStaleAttachment && [.launch, .attach].contains(primary.effect)
    }

    private var hasStaleAttachment: Bool {
        switch primary.effect {
        case .attach: primary.timing == .after
        case .activate: true
        case .detach: primary.timing == .before && operation != .restart
        default: false
        }
    }

    /// A publication read may be retried once. Other failed inspections
    /// still prevent the recovery pass from claiming success.
    package var retriesPublicationRead: Bool {
        guard let secondary, secondary.effect == .inspect else { return false }
        return secondary.ordinal == faultSites.publicationRead
    }

    private var resumesRestart: Bool {
        operation == .restart && (primary.effect == .stop || primary.effect == .dispatch)
    }

    func outcome(after effect: Effect) -> Outcome {
        // Once the replacement was dispatched, restart: no forbids replay.
        if resumesRestart && [.launch, .attach, .activate, .activateRecord, .decide].contains(effect) {
            return .stopped
        }
        return outcome
    }
}
