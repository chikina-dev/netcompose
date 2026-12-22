import Darwin
import Domain
import Foundation
import Synchronization

private struct Response: Codable {
    let id: UUID
    let output: Output
}


func socketError(_ action: String) -> Problem {
    Problem("\(action): \(String(cString: strerror(errno)))")
}

func makeSocket() throws -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw socketError("socket") }
    return fd
}

func address(_ home: URL, perform: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws {
    let path = home.appendingPathComponent("daemon.sock").path.utf8CString
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    guard path.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
        throw Problem("Socket path too long")
    }

    withUnsafeMutableBytes(of: &addr.sun_path) { target in
        path.withUnsafeBytes { target.copyBytes(from: $0) }
    }

    let rc = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            perform($0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    guard rc == 0 else { throw socketError("daemon socket") }
}

func verifyPeer(_ fd: Int32) throws {
    var uid: uid_t = 0
    var gid: gid_t = 0
    guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid() else { throw Problem("Unexpected socket owner") }

    var enabled: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled)))
}


// One versioned request followed by a response or stream. Bound allocations
// before decoding input and tolerate short reads on stream sockets.
enum Frame {
    static let limit = 4 * 1024 * 1024

    static func write<T: Encodable>(_ value: T, to file: FileHandle) throws {
        let data = try JSONEncoder().encode(value)
        guard data.count <= limit else { throw Problem("IPC frame too large") }

        try withUnsafeBytes(of: UInt32(data.count).bigEndian) {
            try file.write(contentsOf: Data($0))
        }
        try file.write(contentsOf: data)
    }

    static func read<T: Decodable>(_ type: T.Type, from file: FileHandle) throws -> T {
        func exactly(_ count: Int) throws -> Data {
            var data = Data()
            while data.count < count {
                guard let chunk = try file.read(upToCount: count - data.count), !chunk.isEmpty else {
                    throw Problem("Incomplete IPC frame")
                }
                data.append(chunk)
            }
            return data
        }

        let n = try exactly(4).withUnsafeBytes { Int($0.loadUnaligned(as: UInt32.self).bigEndian) }
        guard n > 0, n <= limit else { throw Problem("Invalid IPC frame length") }
        return try JSONDecoder().decode(type, from: exactly(n))
    }
}


public enum Transport {
    public static var home: URL {
        if let path = ProcessInfo.processInfo.environment["NETCOMPOSE_HOME"], !path.isEmpty {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/netcompose")
    }

    public static func call(_ request: Request, home: URL) throws -> Output {
        let fd = try makeSocket()
        defer { Darwin.close(fd) }
        try address(home) { connect(fd, $0, $1) }
        try verifyPeer(fd)

        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try Frame.write(request, to: file)
        let reply = try Frame.read(Response.self, from: file)
        guard reply.id == request.id else { throw Problem("Unexpected response ID") }
        return reply.output
    }
}


public final class Listener: Sendable {
    private let lock: FileHandle
    private let socketPath: String
    private let fd: Int32
    private let source: any DispatchSourceRead
    private let closed = Mutex(false)

    public init(home: URL) throws {
        try FileManager.default.createDirectory(
            at: home,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        var info = stat()
        guard lstat(home.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
            info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else {
            throw Problem("Daemon home must be a private directory owned by this user (0700)")
        }

        let lockFD = open(
            home.appendingPathComponent("daemon.lock").path,
            O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW,
            0o600
        )
        guard lockFD >= 0 else { throw socketError("daemon.lock") }
        lock = FileHandle(fileDescriptor: lockFD, closeOnDealloc: true)
        guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw Problem("Daemon already running") }

        socketPath = home.appendingPathComponent("daemon.sock").path
        if lstat(socketPath, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK else { throw Problem("Unexpected file at socket path") }
            guard unlink(socketPath) == 0 else { throw socketError("remove stale socket") }
        }

        let server = try makeSocket()
        do {
            try address(home) { bind(server, $0, $1) }
            guard fcntl(server, F_SETFL, O_NONBLOCK) == 0, listen(server, 32) == 0 else {
                throw socketError("listen")
            }
        } catch {
            Darwin.close(server)
            throw error
        }

        fd = server
        source = DispatchSource.makeReadSource(
            fileDescriptor: server,
            queue: .init(label: "netcompose.accept")
        )
        source.setCancelHandler { Darwin.close(server) }
        source.activate()
    }


    public func serve(
        streaming: StreamHandler? = nil,
        _ handler: @escaping @Sendable (Request) async -> Output
    ) {
        source.setEventHandler { [fd] in
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }

            DispatchQueue.global().async {
                let file = FileHandle(fileDescriptor: client, closeOnDealloc: true)
                do {
                    try verifyPeer(client)
                    _ = fcntl(client, F_SETFL, 0)

                    var timeout = timeval(tv_sec: 10, tv_usec: 0)
                    _ = setsockopt(
                        client,
                        SOL_SOCKET,
                        SO_RCVTIMEO,
                        &timeout,
                        socklen_t(MemoryLayout<timeval>.size)
                    )
                    _ = setsockopt(
                        client,
                        SOL_SOCKET,
                        SO_SNDTIMEO,
                        &timeout,
                        socklen_t(MemoryLayout<timeval>.size)
                    )

                    let request = try Frame.read(Request.self, from: file)
                    if request.streams {
                        try startSession(request, file: file, handler: streaming)
                        return
                    }

                    Task {
                        let result =
                            request.supported
                            ? await handler(request)
                            : Output(code: 1, stderr: "Unsupported API version")

                        DispatchQueue.global().async {
                            try? Frame.write(Response(id: request.id, output: result), to: file)
                        }
                    }
                } catch { try? file.close() }
            }
        }
    }


    public func close() {
        closed.withLock {
            if !$0 {
                source.cancel()
                unlink(socketPath)
                $0 = true
            }
        }
    }

    deinit { close() }
}
