import Darwin
import Dispatch
import Domain

/// Only the CLI owns the host terminal and the process-wide signal handlers.
struct TerminalSession: Sendable {
    private let original: termios

    init() throws {
        var settings = termios()
        guard tcgetattr(STDIN_FILENO, &settings) == 0 else {
            throw Problem("exec -t requires a terminal")
        }
        original = settings
    }


    func run(_ transfer: () throws -> Int32) throws -> Int32 {
        let queue = DispatchQueue(label: "netcompose.terminal")
        let signals = [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGPIPE]
        let handlers = signals.map { number in
            let previous = signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler {
                restore()
                signal(number, SIG_DFL)
                raise(number)
            }
            return (number, previous, source)
        }
        defer {
            restore()
            for (number, previous, source) in handlers {
                source.cancel()
                signal(number, previous)
            }
        }

        var raw = original
        cfmakeraw(&raw)
        let result = tcsetattr(STDIN_FILENO, TCSANOW, &raw)
        for (_, _, source) in handlers { source.activate() }
        guard result == 0 else { throw Problem("Cannot enable raw terminal mode") }
        return try transfer()
    }


    private func restore() {
        var settings = original
        while tcsetattr(STDIN_FILENO, TCSANOW, &settings) != 0 && errno == EINTR {}
    }
}
