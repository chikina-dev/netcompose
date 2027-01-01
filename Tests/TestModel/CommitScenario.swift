package struct CommitScenario: Codable, Hashable, Sendable {
    package enum Fault: String, Codable, CaseIterable, Sendable {
        case undelivered, lostReply
    }

    package enum Order: String, Codable, CaseIterable, Sendable {
        case deadlineFirst, confirmationFirst
    }

    package let fault: Fault
    package let order: Order
    package let exit: Int32
    package let foreground: Bool
    package private(set) var steps: [Step]
    package private(set) var seed: UInt64?

    package static let required = Fault.allCases.flatMap { fault in
        Order.allCases.flatMap { order in
            [Int32(0), 1].flatMap { code in
                [true, false].map {
                    Self(fault: fault, order: order, exit: code, foreground: $0)
                }
            }
        }
    }

    package enum Step: String, CaseIterable, Codable, Sendable {
        case launch, exitGuest, deliverDeadline, confirm
        case inspect, stop, repeatDecision, loseReply, staleDetach
    }

    package init(fault: Fault, foreground: Bool, path: [Step]) {
        self.fault = fault
        self.foreground = foreground
        self.steps = path
        self.exit = 1
        order =
            path.prefix { $0 != .confirm }.contains(.deliverDeadline)
            ? .deadlineFirst : .confirmationFirst
    }

    private init(fault: Fault, order: Order, exit: Int32, foreground: Bool) {
        self.fault = fault
        self.order = order
        self.exit = exit
        self.foreground = foreground
        steps = [.launch, .exitGuest]
        steps += order == .deadlineFirst ? [.deliverDeadline, .confirm] : [.confirm, .deliverDeadline]
    }

    package static func generate(seed: UInt64) -> Self {
        var random = seed
        func draw(_ count: Int) -> Int {
            random = random &* 6_364_136_223_846_793_005 &+ 1
            return Int((random >> 32) % UInt64(count))
        }
        var scenario = required[draw(required.count)]
        scenario.seed = seed
        for _ in 0..<draw(12) {
            let offset = 2 + draw(scenario.steps.count - 1)
            let confirmed = scenario.steps.prefix(offset).contains(.confirm)
            let choices: [Step] = confirmed ? [.inspect, .stop, .repeatDecision] : [.inspect, .stop]
            scenario.steps.insert(choices[draw(choices.count)], at: offset)
        }
        return scenario
    }

    package func shorterCandidates() -> [Self] {
        steps.indices.compactMap { index in
            guard [.inspect, .repeatDecision, .stop].contains(steps[index]) else { return nil }
            var candidate = self
            candidate.steps.remove(at: index)
            return candidate
        }
    }

    package func expectedLaunches(after steps: [Step]) -> Int {
        let beforeStop = steps.prefix { $0 != .stop }
        if !foreground && beforeStop.contains(.confirm) && beforeStop.contains(.deliverDeadline) { return 2 }
        return beforeStop.contains(.launch) ? 1 : 0
    }

    package func shouldStop(after steps: [Step]) -> Bool {
        steps.contains(.stop) || (foreground && steps.contains(.confirm))
    }
}
