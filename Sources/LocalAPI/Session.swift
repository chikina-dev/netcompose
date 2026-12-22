import Darwin
import Domain
import Foundation
import Synchronization

public typealias StreamHandler = @Sendable (Request, SessionIO) async -> Int32

private enum Packet: Codable {
    case output(Data, stderr: Bool)
    case exit(Int32)
}


// One serialized writer per direction so header and payload cannot interleave.
private final class Sender: Sendable {
    let file: FileHandle
    private let closed = Mutex(false)

    init(_ fd: Int32) throws {
        let copy = dup(fd)
        guard copy >= 0 else { throw socketError("dup") }
        file = FileHandle(fileDescriptor: copy, closeOnDealloc: true)
    }

    func send<T: Encodable>(_ value: T) throws {
        try closed.withLock { finished in
            guard !finished else { throw Problem("Stream closed") }
            try Frame.write(value, to: file)
        }
    }

    func finish() {
        shutdown(file.fileDescriptor, SHUT_RDWR)
        closed.withLock { $0 = true }
    }
}


func startSession(_ request: Request, file: FileHandle, handler: StreamHandler?) throws {
    let sender = try Sender(file.fileDescriptor)
    var unlimited = timeval()
    _ = setsockopt(
        file.fileDescriptor,
        SOL_SOCKET,
        SO_RCVTIMEO,
        &unlimited,
        socklen_t(MemoryLayout<timeval>.size)
    )

    let channel = SessionIO { data, error in
        for start in stride(from: 0, to: data.count, by: 65536) {
            try sender.send(Packet.output(data.dropFirst(start).prefix(65536), stderr: error))
        }
    }

    DispatchQueue.global().async {
        defer {
            channel.disconnect()
            sender.finish()
        }

        while let event = try? Frame.read(SessionInput.self, from: file) {
            if !channel.receive(event) { break }
        }
    }

    Task {
        let code: Int32
        if let handler, request.supported {
            code = await handler(request, channel)
        } else {
            code = 1
        }

        try? sender.send(Packet.exit(code))
        sender.finish()
    }
}


private func forwardInput(to sender: Sender) -> Bool {
    var bytes = [UInt8](repeating: 0, count: 16384)
    let count = Darwin.read(STDIN_FILENO, &bytes, bytes.count)
    if count < 0 && (errno == EINTR || errno == EAGAIN) { return true }

    do {
        if count > 0 {
            try sender.send(SessionInput.bytes(Data(bytes.prefix(count))))
            return true
        }
        try sender.send(SessionInput.eof)
    } catch {
        return false
    }
    return false
}


extension Transport {
    public static func stream(
        _ request: Request,
        home: URL,
        onOutput: (Data, Bool) throws -> Void
    ) throws -> Int32 {
        let fd = try makeSocket()
        defer { Darwin.close(fd) }
        try address(home) { connect(fd, $0, $1) }
        try verifyPeer(fd)

        let reader = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let sender = try Sender(fd)
        defer { sender.finish() }
        try sender.send(request)


        var sources = [any DispatchSourceProtocol]()
        let queue = DispatchQueue(label: "netcompose.stdin")
        var original = termios()
        var raw = false
        defer {
            for source in sources { source.cancel() }
            if raw { _ = tcsetattr(STDIN_FILENO, TCSANOW, &original) }
        }

        if case .execute(_, let interactive, let tty) = request.command {
            if tty {
                guard tcgetattr(STDIN_FILENO, &original) == 0 else {
                    throw Problem("exec -t requires a terminal")
                }

                var mode = original
                cfmakeraw(&mode)
                guard tcsetattr(STDIN_FILENO, TCSANOW, &mode) == 0 else { throw socketError("terminal") }
                raw = true

                let resize: @Sendable () -> Void = {
                    var size = winsize()
                    if ioctl(STDIN_FILENO, TIOCGWINSZ, &size) == 0 {
                        try? sender.send(SessionInput.resize(size.ws_col, size.ws_row))
                    }
                }
                resize()
                let signalSource = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: queue)
                signalSource.setEventHandler(handler: resize)
                signalSource.activate()
                sources.append(signalSource)
            }

            var info = stat()
            if interactive, fstat(STDIN_FILENO, &info) == 0, info.st_mode & S_IFMT == S_IFREG {
                // A regular file need not produce another readiness event at EOF.
                queue.async { while forwardInput(to: sender) {} }
            } else if interactive {
                let source = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: queue)
                source.setEventHandler {
                    if !forwardInput(to: sender) { source.cancel() }
                }
                source.activate()
                sources.append(source)
            }
        }


        while true {
            switch try Frame.read(Packet.self, from: reader) {
            case .output(let bytes, let stderr): try onOutput(bytes, stderr)
            case .exit(let code): return code
            }
        }
    }
}
