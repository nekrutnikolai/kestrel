import Foundation
import SQLite3

/// Represents an explicit update policy for nullable catalog fields during an upsert.
public enum CatalogFieldUpdate<Value: Sendable>: Sendable {
    /// Leave the existing persisted column value untouched.
    case unchanged
    /// Overwrite the persisted column with the given value (or `NULL` if `nil`).
    case set(Value?)
}

/// Persisted non-destructive metadata row for a single asset in `SidecarCatalog`.
public struct PersistedAssetState: Equatable, Sendable {
    public let pickState: PickState
    public let sharpnessScore: Double?
    public let speciesLabel: String?

    /// Creates a persisted asset state record.
    ///
    /// Args:
    ///   pickState: Saved pick/reject/undecided flag.
    ///   sharpnessScore: Optional saved subject sharpness score.
    ///   speciesLabel: Optional saved wildlife species label.
    public init(pickState: PickState, sharpnessScore: Double?, speciesLabel: String?) {
        self.pickState = pickState
        self.sharpnessScore = sharpnessScore
        self.speciesLabel = speciesLabel
    }
}

/// Non-destructive local SQLite catalog (ADR-006) storing pick/reject flags,
/// sharpness scores, and species labels without ever mutating original RAW files.
public actor SidecarCatalog {
    /// Errors thrown by `SidecarCatalog` when SQLite opening or queries fail.
    public enum CatalogError: Error, LocalizedError, Sendable {
        case openFailed(String)
        case statementFailed(String)

        public var errorDescription: String? {
            switch self {
            case let .openFailed(msg): return "Failed to open Kestrel catalog: \(msg)"
            case let .statementFailed(msg): return "SQLite statement error: \(msg)"
            }
        }
    }

    private nonisolated(unsafe) var db: OpaquePointer?
    public let databaseURL: URL

    /// Opens or creates the local SQLite catalog with WAL journaling and a 5-second busy timeout.
    ///
    /// Args:
    ///   databaseURL: File URL where the SQLite database should be stored.
    ///
    /// Throws:
    ///   `CatalogError.openFailed` if SQLite cannot open the database.
    ///   `CatalogError.statementFailed` if schema initialization fails.
    public init(databaseURL: URL) throws {
        self.databaseURL = databaseURL
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(databaseURL.path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close(handle) }
            throw CatalogError.openFailed(msg)
        }
        sqlite3_busy_timeout(handle, 5_000)
        self.db = handle
        try Self.bootstrapSchema(db: handle)
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    private static func bootstrapSchema(db: OpaquePointer) throws {
        let sql = """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;
        CREATE TABLE IF NOT EXISTS asset_state (
            asset_id TEXT PRIMARY KEY NOT NULL,
            pick_state TEXT NOT NULL DEFAULT 'undecided',
            sharpness_score REAL,
            species_label TEXT,
            updated_at REAL NOT NULL
        );
        """
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "code \(rc)"
            sqlite3_free(errMsg)
            throw CatalogError.statementFailed(msg)
        }
    }

    /// Persists triage flags, sharpness score, and species label for an asset.
    ///
    /// Convenience overload preserving existing `sharpnessScore` or `speciesLabel` when `nil` is passed.
    /// Use `saveState(assetID:pickState:sharpnessUpdate:speciesUpdate:)` to explicitly clear nullable fields.
    ///
    /// Args:
    ///   assetID: Stable asset identifier (`PhotoAsset.id`).
    ///   pickState: Updated pick/reject/undecided flag.
    ///   sharpnessScore: Optional subject sharpness score to set (or leave unchanged if `nil`).
    ///   speciesLabel: Optional species label to set (or leave unchanged if `nil`).
    ///
    /// Throws:
    ///   `CatalogError.statementFailed` if the SQLite upsert fails.
    public func saveState(
        assetID: String,
        pickState: PickState,
        sharpnessScore: Double? = nil,
        speciesLabel: String? = nil
    ) throws {
        try saveState(
            assetID: assetID,
            pickState: pickState,
            sharpnessUpdate: sharpnessScore.map { .set($0) } ?? .unchanged,
            speciesUpdate: speciesLabel.map { .set($0) } ?? .unchanged
        )
    }

    /// Persists triage state with explicit `.unchanged` vs `.set(nil)` semantics for nullable columns.
    ///
    /// Args:
    ///   assetID: Stable asset identifier (`PhotoAsset.id`).
    ///   pickState: Updated pick/reject/undecided flag.
    ///   sharpnessUpdate: Whether to preserve or overwrite/clear `sharpness_score`.
    ///   speciesUpdate: Whether to preserve or overwrite/clear `species_label`.
    ///
    /// Throws:
    ///   `CatalogError.statementFailed` if the SQLite upsert fails.
    public func saveState(
        assetID: String,
        pickState: PickState,
        sharpnessUpdate: CatalogFieldUpdate<Double>,
        speciesUpdate: CatalogFieldUpdate<String>
    ) throws {
        guard let db else { throw CatalogError.openFailed("Database handle is closed") }
        let sql = """
        INSERT INTO asset_state (asset_id, pick_state, sharpness_score, species_label, updated_at)
        VALUES (?1, ?2, ?3, ?4, ?5)
        ON CONFLICT(asset_id) DO UPDATE SET
            pick_state = excluded.pick_state,
            sharpness_score = CASE WHEN ?6 != 0 THEN excluded.sharpness_score ELSE asset_state.sharpness_score END,
            species_label = CASE WHEN ?7 != 0 THEN excluded.species_label ELSE asset_state.species_label END,
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, assetID, -1, transient)
        sqlite3_bind_text(stmt, 2, pickState.rawValue, -1, transient)

        switch sharpnessUpdate {
        case .unchanged:
            sqlite3_bind_null(stmt, 3)
            sqlite3_bind_int(stmt, 6, 0)
        case let .set(value):
            if let value {
                sqlite3_bind_double(stmt, 3, value)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            sqlite3_bind_int(stmt, 6, 1)
        }

        switch speciesUpdate {
        case .unchanged:
            sqlite3_bind_null(stmt, 4)
            sqlite3_bind_int(stmt, 7, 0)
        case let .set(value):
            if let value {
                sqlite3_bind_text(stmt, 4, value, -1, transient)
            } else {
                sqlite3_bind_null(stmt, 4)
            }
            sqlite3_bind_int(stmt, 7, 1)
        }

        sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)

        let stepRC = sqlite3_step(stmt)
        guard stepRC == SQLITE_DONE else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Loads persisted states for a specific batch of asset IDs, avoiding full-table scans.
    ///
    /// Args:
    ///   assetIDs: Identifiers to fetch from `asset_state`.
    ///
    /// Returns:
    ///   A dictionary mapping found `asset_id` keys to `PersistedAssetState`.
    ///
    /// Throws:
    ///   `CatalogError.statementFailed` if preparing or stepping any batch query fails.
    public func loadStates(for assetIDs: [String]) throws -> [String: PersistedAssetState] {
        guard let db else { throw CatalogError.openFailed("Database handle is closed") }
        guard !assetIDs.isEmpty else { return [:] }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var result: [String: PersistedAssetState] = [:]
        let chunkSize = 400

        var start = 0
        while start < assetIDs.count {
            let end = min(start + chunkSize, assetIDs.count)
            let slice = assetIDs[start..<end]
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            let sql = "SELECT asset_id, pick_state, sharpness_score, species_label FROM asset_state WHERE asset_id IN (\(placeholders));"

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }

            for (offset, id) in slice.enumerated() {
                sqlite3_bind_text(stmt, Int32(offset + 1), id, -1, transient)
            }

            try Self.readRows(from: stmt, db: db, into: &result)
            start = end
        }
        return result
    }

    /// Loads all persisted non-destructive asset states from the catalog.
    ///
    /// Returns:
    ///   A dictionary keyed by `asset_id` containing `PersistedAssetState`.
    ///
    /// Throws:
    ///   `CatalogError.statementFailed` if the query fails or terminates before `SQLITE_DONE`.
    public func loadAllStates() throws -> [String: PersistedAssetState] {
        guard let db else { throw CatalogError.openFailed("Database handle is closed") }
        let sql = "SELECT asset_id, pick_state, sharpness_score, species_label FROM asset_state;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var result: [String: PersistedAssetState] = [:]
        try Self.readRows(from: stmt, db: db, into: &result)
        return result
    }

    private static func readRows(
        from stmt: OpaquePointer,
        db: OpaquePointer,
        into result: inout [String: PersistedAssetState]
    ) throws {
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                guard let idPtr = sqlite3_column_text(stmt, 0),
                      let pickPtr = sqlite3_column_text(stmt, 1) else { continue }
                let id = String(cString: idPtr)
                let pick = PickState(rawValue: String(cString: pickPtr)) ?? .undecided
                let sharpness: Double? = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 2)
                let species: String? = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
                result[id] = PersistedAssetState(
                    pickState: pick,
                    sharpnessScore: sharpness,
                    speciesLabel: species
                )
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }
}
