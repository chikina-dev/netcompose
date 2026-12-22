import Darwin
import Foundation
import Networking

/// macOS omits learned addresses from "ifconfig -a". Read only the bridges
/// containing the requested gateways, and never cache vmenet numbers.
public enum HostInterfaces {
    public static func snapshot(gateways: Set<String>) async -> BridgeSnapshot {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let text = bridges(gateways: gateways).map(readBridge).joined(separator: "\n")
                continuation.resume(returning: BridgeSnapshot(text))
            }
        }
    }


    private static func bridges(gateways: Set<String>) -> Set<String> {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(first) }

        var result = Set<String>()
        for item in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let addr = item.pointee.ifa_addr, addr.pointee.sa_family == AF_INET else { continue }
            let name = String(cString: item.pointee.ifa_name)
            guard name.wholeMatch(of: /bridge[0-9]+/) != nil else { continue }

            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let size = socklen_t(buffer.count)
            let length = socklen_t(addr.pointee.sa_len)
            guard getnameinfo(addr, length, &buffer, size, nil, 0, NI_NUMERICHOST) == 0
            else { continue }

            let ip = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if gateways.contains(ip) { result.insert(name) }
        }

        return result
    }

    private static func readBridge(_ name: String) -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        process.arguments = [name]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            return process.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : ""
        } catch { return "" }
    }
}
