import Darwin
import Domain
import Foundation
import Session
import Synchronization

public typealias StreamHandler = @Sendable (Request, SessionIO) async -> Int32

enum Packet: Codable {
    case inputCredit(Int)
    case output(Data, stderr: Bool)
    case exit(Int32)
}


// One serialized writer per direction so header and payload cannot interleave.
final class SessionSender: Sendable {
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
    let sender = try SessionSender(file.fileDescriptor)
    var unlimited = timeval()
    _ = setsockopt(
        file.fileDescriptor,
        SOL_SOCKET,
        SO_RCVTIMEO,
        &unlimited,
        socklen_t(MemoryLayout<timeval>.size)
    )

    let stdin: SessionStdin?
    if request.supported, case .execute(_, true, _) = request.command {
        stdin = SessionStdin { try sender.send(Packet.inputCredit($0)) }
    } else {
        stdin = nil
    }

    let channel = SessionIO(stdin: stdin) { data, error in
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
            try? channel.write(
                Data("Unsupported stream protocol. Update netcompose and restart netcomposed.\n".utf8),
                true
            )
            code = 1
        }

        try? sender.send(Packet.exit(code))
        sender.finish()
    }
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
        let sender = try SessionSender(fd)
        var pump: StdinPump?
        defer {
            sender.finish()
            pump?.stop()
        }


        let queue = DispatchQueue(label: "netcompose.stdin")
        var resizeSource: (any DispatchSourceSignal)?
        defer { resizeSource?.cancel() }

        if case .execute(_, true, _) = request.command {
            pump = try StdinPump(queue: queue, sender: sender)
        }
        try sender.send(request)

        if case .execute(_, _, true) = request.command {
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
            resizeSource = signalSource
        }


        while true {
            switch try Frame.read(Packet.self, from: reader) {
            case .inputCredit(let count):
                guard let pump else { throw Problem("Unexpected stdin credit") }
                try pump.grant(count)
            case .output(let bytes, let stderr): try onOutput(bytes, stderr)
            case .exit(let code): return code
            }
        }
    }
}
