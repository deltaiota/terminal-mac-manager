import Darwin
import Foundation

package final class LeaseStore {
    package let workspace: Workspace
    private let db: Database
    private let now: () -> Date
    private static let queueTimeout = 900
    private static let columns = "id, kind, owner, reason, priority, requested_at, granted_at, expires_at, ttl, handoff"
    /// Waiting adds a priority level every five minutes. Ties at the ceiling go to the oldest ticket.
    private static let queueOrder = """
    min(2, CASE priority WHEN 'urgent' THEN 2 WHEN 'normal' THEN 1 ELSE 0 END
           + max(0, CAST((?1 - requested_at) / 300 AS INTEGER))) DESC, id
    """

    package init(workspace: Workspace, now: @escaping () -> Date = Date.init) throws {
        self.workspace = workspace
        self.now = now
        db = try Database(url: workspace.directory.appendingPathComponent("leases.sqlite3"))
        let fd = open(workspace.wakeFile.path, O_CREAT | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ManagerError("Cannot open wake file: \(String(cString: strerror(errno)))") }
        close(fd)
        try db.transaction {
            let version = try db.first("PRAGMA user_version") { $0.integer(0) }
            if version == 1 { return }
            guard version == 0 else { throw ManagerError("Unsupported lease database version.") }
            try db.script("""
            CREATE TABLE leases (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                token TEXT NOT NULL UNIQUE,
                kind TEXT NOT NULL CHECK(kind IN ('runtime', 'desktop')),
                owner TEXT NOT NULL, reason TEXT NOT NULL,
                priority TEXT NOT NULL CHECK(priority IN ('background', 'normal', 'urgent')),
                requested_at REAL NOT NULL, granted_at REAL, expires_at REAL NOT NULL,
                ttl INTEGER NOT NULL, handoff INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX by_expiry ON leases(expires_at);
            CREATE UNIQUE INDEX one_desktop ON leases(kind)
                WHERE kind = 'desktop' AND granted_at IS NOT NULL;
            CREATE TABLE power (
                id INTEGER PRIMARY KEY CHECK(id = 1), idle_since REAL, managed_pid TEXT,
                paused INTEGER NOT NULL DEFAULT 0, stopping INTEGER NOT NULL DEFAULT 0
            );
            PRAGMA user_version = 1;
            """)
            try db.execute("INSERT INTO power (id, idle_since) VALUES (1, ?)", [.date(now())])
        }
    }

    package func request(
        kind: LeaseKind, owner: String, reason: String, priority: Priority = .normal, ttl: Int = 900
    ) throws -> Ticket {
        let owner = try Self.label(owner, field: "owner", limit: 128)
        let reason = try Self.label(reason, field: "reason", limit: 1024)
        try Self.validate(ttl: ttl)
        return try transaction { time in
            let token = UUID().uuidString
            let runtime = kind == .runtime
            let deadline = time.addingTimeInterval(Double(runtime ? ttl : Self.queueTimeout))
            try db.execute("""
            INSERT INTO leases (token, kind, owner, reason, priority, requested_at, granted_at, expires_at, ttl)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [
                .text(token),
                .text(kind.rawValue),
                .text(owner),
                .text(reason),
                .text(priority.rawValue),
                .date(time),
                runtime ? .date(time) : .null,
                .date(deadline),
                .integer(Int64(ttl)),
            ])
            if !runtime { try grantNext(at: time) }
            try db.execute("UPDATE power SET idle_since = NULL WHERE idle_since IS NOT NULL")
            return try Ticket(token: token, lease: require(token))
        }
    }

    package func lookup(token: String) throws -> Lease? {
        try transaction { _ in try find(token) }
    }

    package func snapshot() throws -> [Lease] {
        try transaction { time in
            try db.all("""
            SELECT \(Self.columns) FROM leases
            ORDER BY granted_at IS NULL, granted_at, \(Self.queueOrder)
            """, [.date(time)], Self.lease)
        }
    }

    package func renew(token: String, ttl: Int? = nil) throws -> Lease {
        if let ttl { try Self.validate(ttl: ttl) }
        return try transaction { time in
            let lease = try require(token)
            let duration = ttl ?? lease.ttl
            let deadline = time.addingTimeInterval(Double(lease.isGranted ? duration : Self.queueTimeout))
            try db.execute(
                "UPDATE leases SET expires_at = ?, ttl = ? WHERE id = ?",
                [.date(deadline), .integer(Int64(duration)), .integer(lease.id)]
            )
            return try require(token)
        }
    }

    @discardableResult
    package func release(token: String) throws -> Bool {
        try transaction { time in
            guard try db.execute("DELETE FROM leases WHERE token = ?", [.text(token)]) != 0 else { return false }
            try afterRemoval(at: time)
            return true
        }
    }

    package func prioritize(id: Int64, priority: Priority) throws {
        try transaction { _ in
            guard try db.execute(
                "UPDATE leases SET priority = ? WHERE id = ? AND granted_at IS NULL",
                [.text(priority.rawValue), .integer(id)]
            ) == 1 else {
                throw ManagerError("Only queued desktop requests can be reprioritized.")
            }
        }
    }

    /// A handoff is a request to yield at a safe checkpoint, never a revocation.
    package func requestHandoff(id: Int64) throws {
        try transaction { _ in
            guard try db.execute("""
            UPDATE leases SET handoff = 1 WHERE id = ? AND kind = 'desktop' AND granted_at IS NOT NULL
            """, [.integer(id)]) == 1 else {
                throw ManagerError("The requested desktop lease is no longer active.")
            }
        }
    }

    /// Keep ownership stable through the upstream reply, including a screenshot requested with an action.
    package func withDesktop<T>(token: String, _ body: () throws -> T) throws -> T {
        try transaction { _ in
            let lease = try require(token)
            guard lease.kind == .desktop, lease.isGranted else {
                throw ManagerError("A granted desktop lease is required.")
            }
            return try workspace.withGuestLock(body)
        }
    }

    /// nil idleSince means at least one request needs this VM. Decisions and requests serialize together.
    package func withPowerState<T>(_ body: (inout PowerState, Date?, Date) throws -> T) throws -> T {
        try transaction { time in
            guard let row = try db.first("SELECT managed_pid, paused, stopping, idle_since FROM power", [], { row in
                var state = PowerState()
                if !row.isNull(0) { state.managedPID = row.text(0) }
                state.pausedByManager = row.integer(1) != 0
                state.stopRequested = row.integer(2) != 0
                return (state, row.isNull(3) ? nil : row.date(3))
            }) else { throw ManagerError("Missing VM power state.") }
            var state = row.0
            let result = try body(&state, row.1, time)
            if state != row.0 {
                try db.execute(
                    "UPDATE power SET managed_pid = ?, paused = ?, stopping = ?",
                    [
                        state.managedPID.map(Database.Value.text) ?? .null,
                        .integer(state.pausedByManager ? 1 : 0),
                        .integer(state.stopRequested ? 1 : 0),
                    ]
                )
            }
            return result
        }
    }

    private func transaction<T>(_ body: (Date) throws -> T) throws -> T {
        try db.transaction {
            let time = now()
            let changes = db.totalChanges
            if let expiredAt = try db.first(
                "SELECT expires_at FROM leases WHERE expires_at <= ? ORDER BY expires_at DESC LIMIT 1",
                [.date(time)],
                { $0.date(0) }
            ) {
                try db.execute("DELETE FROM leases WHERE expires_at <= ?", [.date(time)])
                try afterRemoval(at: time, idleSince: expiredAt)
            }
            let result = try body(time)
            // Signal while holding the writer lock. A waiter will see the committed grant or rollback.
            if db.totalChanges != changes, utimes(workspace.wakeFile.path, nil) != 0 {
                throw ManagerError("Cannot notify lease observers: \(String(cString: strerror(errno)))")
            }
            return result
        }
    }

    private func afterRemoval(at time: Date, idleSince: Date? = nil) throws {
        try grantNext(at: time)
        try db.execute(
            "UPDATE power SET idle_since = ? WHERE NOT EXISTS (SELECT 1 FROM leases)",
            [.date(idleSince ?? time)]
        )
    }

    private func grantNext(at time: Date) throws {
        try db.execute("""
        UPDATE leases SET granted_at = ?1, expires_at = ?1 + ttl
        WHERE NOT EXISTS (SELECT 1 FROM leases WHERE kind = 'desktop' AND granted_at IS NOT NULL)
          AND id = (SELECT id FROM leases WHERE kind = 'desktop' AND granted_at IS NULL
                    ORDER BY \(Self.queueOrder) LIMIT 1)
        """, [.date(time)])
    }

    private func find(_ token: String) throws -> Lease? {
        try db.first("SELECT \(Self.columns) FROM leases WHERE token = ?", [.text(token)], Self.lease)
    }

    private func require(_ token: String) throws -> Lease {
        guard let lease = try find(token) else { throw ManagerError("Unknown or expired lease.") }
        return lease
    }

    private static func lease(_ row: Database.Row) throws -> Lease {
        guard let kind = LeaseKind(rawValue: row.text(1)), let priority = Priority(rawValue: row.text(4)) else {
            throw ManagerError("Invalid lease in database.")
        }
        let queued = row.isNull(6)
        return Lease(
            state: queued ? .queued : .granted, id: row.integer(0), kind: kind,
            owner: row.text(2), reason: row.text(3), priority: priority, requestedAt: row.date(5),
            grantedAt: queued ? nil : row.date(6), expiresAt: row.date(7), ttl: Int(row.integer(8)),
            handoffRequested: row.integer(9) != 0
        )
    }

    private static func label(_ value: String, field: String, limit: Int) throws -> String {
        let label = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.utf8.count <= limit, !label.utf8.contains(0) else {
            throw ManagerError("Provide a nonempty \(field) of at most \(limit) UTF-8 bytes.")
        }
        return label
    }

    private static func validate(ttl: Int) throws {
        guard (1 ... 86400).contains(ttl) else { throw ManagerError("TTL must be 1–86400 seconds.") }
    }
}
