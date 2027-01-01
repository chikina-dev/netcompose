import Darwin
import Domain
import Foundation
import Session

/// All mutable state belongs to the stdin queue. A paused pipe has no
/// read source, leaving the queue available for terminal resize events.
final class StdinPump: @unchecked Sendable {
    private let queue: DispatchQueue
    private let sender: SessionSender
    private let regularFile: Bool

    private var credits = 0
    private var finished = false
    private var source: (any DispatchSourceRead)?

    init(queue: DispatchQueue, sender: SessionSender) throws {
        var info = stat()
        guard fstat(STDIN_FILENO, &info) == 0 else { throw socketError("stdin") }
        self.queue = queue
        self.sender = sender
        self.regularFile = info.st_mode & S_IFMT == S_IFREG
    }


    func grant(_ count: Int) throws {
        guard (1...SessionStdin.window).contains(count) else { throw Problem("Invalid stdin credit") }

        queue.async { [self] in
            guard !finished else { return }
            guard credits <= SessionStdin.window - count else {
                finish()
                sender.finish()
                return
            }
            credits += count
            if regularFile {
                while credits > 0 && !finished { forward() }
            } else if source == nil {
                watch()
            }
        }
    }

    func stop() {
        queue.sync { finish() }
    }


    private func watch() {
        let reader = DispatchSource.makeReadSource(fileDescriptor: STDIN_FILENO, queue: queue)
        reader.setEventHandler { [weak self] in
            guard let self, !finished, credits > 0 else { return }
            forward()
            if credits == 0 { pause() }
        }
        source = reader
        reader.activate()
    }

    private func pause() {
        source?.cancel()
        source = nil
    }

    private func finish() {
        finished = true
        pause()
    }

    private func forward() {
        var bytes = [UInt8](repeating: 0, count: SessionStdin.frameSize)
        let count = Darwin.read(STDIN_FILENO, &bytes, bytes.count)
        if count < 0 && (errno == EINTR || errno == EAGAIN) { return }

        do {
            if count > 0 {
                credits -= 1
                try sender.send(SessionInput.bytes(Data(bytes.prefix(count))))
            } else if count == 0 {
                finish()
                try sender.send(SessionInput.eof)
            } else {
                throw socketError("stdin")
            }
        } catch {
            finish()
            sender.finish()
        }
    }
}
