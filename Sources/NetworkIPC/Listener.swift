import Domain
import Foundation
import NetworkAPI
@preconcurrency import XPC

package final class NetworkListener: @unchecked Sendable {
    private let listener: xpc_connection_t

    package init(
        home: URL,
        instance: InstanceID,
        handle:
            @escaping @Sendable (NetworkCommand, Generation?, NetworkDelivery) async throws -> (
                NetworkSnapshot, [LeaseID: NativeObject]
            )
    ) throws {
        let endpoint = Endpoint(home: home)
        let requirement = try Endpoint.requirement(for: "netcomposed")
        listener = xpc_connection_create_mach_service(
            endpoint.service,
            nil,
            UInt64(XPC_CONNECTION_MACH_SERVICE_LISTENER)
        )
        xpc_connection_set_event_handler(listener) { peer in
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            guard xpc_connection_set_peer_code_signing_requirement(peer, requirement) == 0 else {
                xpc_connection_cancel(peer)
                return
            }
            xpc_connection_set_event_handler(peer) { message in
                guard xpc_get_type(message) == XPC_TYPE_DICTIONARY,
                    xpc_connection_get_euid(peer) == geteuid(),
                    let raw = xpc_dictionary_create_reply(message)
                else { return }
                let reply = NativeObject(raw)
                let request = NativeObject(message)
                let remote = NativeObject(peer)
                Task {
                    do {
                        let input = try request.decode(Request.self)
                        guard input.home == endpoint.home else { throw Problem("Unrecognized home") }
                        if input.instance != instance {
                            guard input.instance == nil, case .inspect = input.command else {
                                throw Problem("Network service restarted. Recovery required.")
                            }
                        }
                        let (output, attachments) = try await handle(
                            input.command,
                            input.session,
                            input.delivery
                        )
                        for (id, object) in attachments {
                            xpc_dictionary_set_value(reply.value, id.description, object.value)
                        }
                        try reply.encode(Response.success(output))
                    } catch {
                        try? reply.encode(Response.failure(String(describing: error)))
                    }
                    xpc_connection_send_message(remote.value, reply.value)
                }
            }
            xpc_connection_activate(peer)
        }
        xpc_connection_activate(listener)
    }
    deinit { xpc_connection_cancel(listener) }
}
