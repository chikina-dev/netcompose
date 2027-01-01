import Containerization
import Domain
import Synchronization

/// LinuxContainer retains terminal errors even if its VM was already stopped.
final class TrackedMachineManager: VirtualMachineManager {
    private let base: VZVirtualMachineManager
    private let instance = Mutex<(any VirtualMachineInstance)?>(nil)

    init(_ base: VZVirtualMachineManager) { self.base = base }

    func create(config: some VMCreationConfig) async throws -> any VirtualMachineInstance {
        let vm = try base.create(config: config)
        instance.withLock { $0 = vm }
        return vm
    }

    var isStopped: Bool {
        guard let vm = instance.withLock({ $0 }) else { return true }
        return vm.state == .stopped
    }

    func stop(_ container: LinuxContainer) async throws {
        // Container cleanup can return a cached result. The VM is authoritative.
        try? await container.stop()
        try await ensureStopped()
    }

    func ensureStopped() async throws {
        guard let vm = instance.withLock({ $0 }) else { return }
        if vm.state == .running {
            do { try await vm.stop() } catch { if !isStopped { throw error } }
        }
        guard isStopped else { throw Problem("Cannot confirm VM shutdown") }
    }
}
