import Foundation
import SQLite3

/// Non-destructive local SQLite catalog (ADR-006) storing pick/reject flags,
/// sharpness scores, and species labels without ever mutating original RAW files.
public actor SidecarCatalog {
    public enum CatalogError: Error, LocalizedError {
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

    /// Opens or creates the local SQLite catalog and ensures the schema exists.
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
    /// Args:
    ///   assetID: Stable asset identifier (`PhotoAsset.id`).
    ///   pickState: Updated pick/reject/undecided flag.
    ///   sharpnessScore: Optional subject sharpness score to store or preserve.
    ///   speciesLabel: Optional species identification label to store or preserve.
    ///
    /// Throws:
    ///   `CatalogError.statementFailed` if the upsert statement fails.
    public func saveState(
        assetID: String,
        pickState: PickState,
        sharpnessScore: Double? = nil,
        speciesLabel: String? = nil
    ) throws {
        guard let db else { return }
        let sql = """
        INSERT INTO asset_state (asset_id, pick_state, sharpness_score, species_label, updated_at)
        VALUES (?1, ?2, ?3, ?4, ?5)
        ON CONFLICT(asset_id) DO UPDATE SET
            pick_state = excluded.pick_state,
            sharpness_score = COALESCE(excluded.sharpness_score, asset_state.sharpness_score),
            species_label = COALESCE(excluded.species_label, asset_state.species_label),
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
        if let sharpnessScore {
            sqlite3_bind_double(stmt, 3, sharpnessScore)
        } else {
            sqlite3_bind_null(stmt, 3)
        }
        if let speciesLabel {
            sqlite3_bind_text(stmt, 4, speciesLabel, -1, transient)
        } else {
            sqlite3_bind_null(stmt, 4)
        }
        sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Loads all persisted non-destructive asset states from the catalog.
    ///
    /// Returns:
    ///   A dictionary keyed by `asset_id` containing pick state, sharpness, and species label.
    ///
    /// Throws:
    ///   `CatalogError.statementFailed` if the query cannot be prepared.
    public func loadAllStates() throws -> [String: (pickState: PickState, sharpness: Double?, species: String?)] {
        guard let db else { return [:] }
        let sql = "SELECT asset_id, pick_state, sharpness_score, species_label FROM asset_state;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var result: [String: (PickState, Double?, String?)] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idPtr = sqlite3_column_text(stmt, 0),
                  let pickPtr = sqlite3_column_text(stmt, 1) else { continue }
            let id = String(cString: idPtr)
            let pick = PickState(rawValue: String(cString: pickPtr)) ?? .undecided
            let sharpness: Double? = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 2)
            let species: String? = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
            result[id] = (pick, sharpness, species)
        }
        return result
    }
}
