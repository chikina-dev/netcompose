import CryptoKit
import Domain
import Foundation
import NetworkAPI
import Security
@preconcurrency import XPC

package struct Endpoint: Sendable {
    package let home: String
    package let label: String

    package init(home: URL) {
        self.home = Self.canonicalPath(home)
        let key = SHA256.hash(data: Data(self.home.utf8)).prefix(16).map { String(format: "%02x", $0) }
            .joined()
        label = "local.netcompose.\(key)"
    }

    // Resolve the existing prefix even on first start, before the home exists.
    private static func canonicalPath(_ home: URL) -> String {
        var path = home.standardizedFileURL
        var suffix = [String]()
        while path.path != "/" {
            if let resolved = realpath(path.path, nil) {
                defer { free(resolved) }
                return ([String(cString: resolved)] + suffix.reversed()).joined(separator: "/")
            }
            suffix.append(path.lastPathComponent)
            path.deleteLastPathComponent()
        }
        return "/" + suffix.reversed().joined(separator: "/")
    }

    package var service: String { label + ".network" }

    package static func requirement(for sibling: String) throws -> String {
        guard
            let path = Bundle.main.executableURL?.resolvingSymlinksInPath()
                .deletingLastPathComponent().appendingPathComponent(sibling)
        else { throw Problem("Cannot locate \(sibling)") }
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(path as CFURL, [], &code) == errSecSuccess, let code,
            SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
                == errSecSuccess,
            let digest = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data, !digest.isEmpty
        else { throw Problem("Cannot verify \(sibling) signature") }
        return "cdhash H\"" + digest.map { String(format: "%02x", $0) }.joined() + "\""
    }
}


struct Request: Codable {
    let home: String
    let instance: InstanceID?
    let session: Generation?
    let delivery: NetworkDelivery
    let command: NetworkCommand
}

enum Response: Codable {
    case success(NetworkSnapshot)
    case failure(String)
}

/// Native vmnet serializations never pass through a byte encoder.
package struct NativeObject: @unchecked Sendable {
    package let value: xpc_object_t
    package init(_ value: xpc_object_t) { self.value = value }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        var size = 0
        guard xpc_get_type(value) == XPC_TYPE_DICTIONARY,
            let bytes = xpc_dictionary_get_data(value, "body", &size), size <= 4 << 20
        else { throw Problem("Network service unavailable or incompatible") }
        return try JSONDecoder().decode(type, from: Data(bytes: bytes, count: size))
    }

    func encode<T: Encodable>(_ body: T) throws {
        let bytes = try JSONEncoder().encode(body)
        bytes.withUnsafeBytes { xpc_dictionary_set_data(value, "body", $0.baseAddress, $0.count) }
    }
}
