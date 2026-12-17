import Darwin
import Foundation

package struct Workspace: Sendable {
    package let vm: String
    package let root: URL
    package let directory: URL
    package let machineDirectory: URL
    package var wakeFile: URL { directory.appendingPathComponent("wake") }

    package init(vm: String, root: URL? = nil) throws {
        guard vm.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9_-]{0,47}/#) != nil else {
            throw ManagerError(
                "Use 1–48 ASCII letters, digits, hyphens or underscores, starting with a letter or digit."
            )
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let custom = ProcessInfo.processInfo.environment["TERMINAL_MAC_HOME"]
        let base = root ?? custom.map { URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent("Library/Application Support/terminal-mac")
        self.vm = vm
        self.root = base.standardizedFileURL
        machineDirectory = self.root.appendingPathComponent("machines/\(vm)")
        // Never create the upstream VM directory: terminal-mac reserves it for a real installation.
        let relativePath = "manager/\(vm)"
        try FileManager.default.createDirectory(
            at: self.root.appendingPathComponent(relativePath),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // SQLite NOFOLLOW checks every component. Resolve the home (including /var on macOS),
        // not the manager directory or the database, which must not be symlinks.
        guard let path = realpath(self.root.path, nil) else {
            throw ManagerError("Cannot resolve terminal-mac home: \(String(cString: strerror(errno)))")
        }
        defer { free(path) }
        directory = URL(fileURLWithFileSystemRepresentation: path, isDirectory: true, relativeTo: nil)
            .appendingPathComponent(relativePath)
    }

    package func terminalMacURL() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        let candidates: [String]
        if let path = env["TERMINAL_MAC_BIN"] {
            candidates = [path]
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            candidates = [home.appendingPathComponent(".local/bin/terminal-mac").path]
                + (env["PATH"] ?? "").split(separator: ":").map { "\($0)/terminal-mac" }
        }
        guard let path = candidates
            .first(where: { $0.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: $0) })
        else {
            throw ManagerError("Install terminal-mac or set TERMINAL_MAC_BIN to its absolute path.")
        }
        return URL(fileURLWithPath: path)
    }

    /// Cooperate with tools that already hold terminal-mac's per-VM agent.lock. Never unlink it.
    package func withGuestLock<T>(_ body: () throws -> T) throws -> T {
        let path = machineDirectory.appendingPathComponent("agent.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ManagerError("Cannot open \(path): \(String(cString: strerror(errno)))") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw ManagerError("Cannot lock \(vm) for guest access: \(String(cString: strerror(errno)))")
        }
        return try body()
    }
}
