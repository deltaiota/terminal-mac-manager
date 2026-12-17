import Darwin
import Foundation

package extension LeaseStore {
    /// Watch the manager's signal file, never the SQLite file: an unrelated close on a database
    /// descriptor can cancel SQLite's POSIX locks. Expiration can also grant a lease without a write.
    func waitForGrant(id: Int64, timeout: Int) throws -> Lease {
        guard (1 ... 86400).contains(timeout) else { throw ManagerError("Timeout must be 1–86400 seconds.") }
        let fd = open(workspace.wakeFile.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw ManagerError("Cannot watch the lease queue.") }
        let signal = DispatchSemaphore(value: 0)
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.attrib, .write], queue: .global()
        )
        source.setRegistrationHandler { signal.signal() }
        source.setEventHandler { signal.signal() }
        source.setCancelHandler { close(fd) }
        source.activate()
        signal.wait()
        defer { source.cancel() }

        let deadline = DispatchTime.now() + .seconds(timeout)
        while true {
            let leases = try snapshot()
            guard let lease = leases.first(where: { $0.id == id }) else {
                throw ManagerError("The request expired or was released.")
            }
            if lease.isGranted || DispatchTime.now() >= deadline { return lease }
            let expiry = leases.lazy.map(\.expiresAt).min() ?? lease.expiresAt
            let wake = DispatchTime.now() + max(0, expiry.timeIntervalSinceNow)
            _ = signal.wait(timeout: min(wake, deadline))
        }
    }
}
