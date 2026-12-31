import Foundation
import SQLite3

/// Persisted record representing an Apple Photos library asset staged for single-batch deletion.
///
/// Follows Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines) by batching reversible
/// Photos deletions into a single confirmation prompt rather than interrupting triage on every frame.
public struct StagedPhotoDeletionRecord: Identifiable, Equatable, Sendable {
    public var id: String { assetID }
    public let assetID: String
    public let localIdentifier: String
    public let filename: String
    public let stagedAt: Date

    /// Creates a staged Apple Photos deletion record.
    ///
    /// Args:
    ///   assetID: Stable `PhotoAsset.id` tracked in Kestrel.
    ///   localIdentifier: Underlying `PHAsset.localIdentifier` in Apple Photos.
    ///   filename: User-facing filename for display in the Staged Trash review popover.
    ///   stagedAt: Timestamp when the photo was staged for deletion (defaults to `Date()`).
    public init(
        assetID: String,
        localIdentifier: String,
        filename: String,
        stagedAt: Date = Date()
    ) {
        self.assetID = assetID
        self.localIdentifier = localIdentifier
        self.filename = filename
        self.stagedAt = stagedAt
    }
}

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
    public let isFavorite: Bool?
    public let speciesFamily: String?
    public let wildlifeScanCompleted: Bool
    public let sceneTags: [String]
    public let sceneTagsIndexed: Bool
    public let subjectBoundingBox: NormalizedBoundingBox?
    public let opticalEXIF: PersistedOpticalEXIF?
    public let opticalMetadataIndexed: Bool
    public let groupKindOverride: GroupKind?

    /// Creates a persisted asset state record.
    ///
    /// Args:
    ///   pickState: Saved pick/reject/undecided flag.
    ///   sharpnessScore: Optional saved subject sharpness score.
    ///   speciesLabel: Optional saved wildlife species label.
    ///   isFavorite: Optional persisted favorite override (`nil` when never explicitly modified in catalog).
    ///   speciesFamily: Optional persisted taxonomic family name (e.g., `"Falconidae"`).
    ///   wildlifeScanCompleted: Whether wildlife auto-ID has already evaluated this asset.
    ///   sceneTags: Optional persisted coarse Apple Vision biological/scene tags for instant search.
    ///   sceneTagsIndexed: Whether coarse Apple Vision scene tagging has already evaluated this asset.
    ///   subjectBoundingBox: Optional persisted top-left normalized `[0, 1]` wildlife subject bounding box.
    ///   opticalEXIF: Optional persisted camera/lens/focal-length/exposure EXIF metadata.
    ///   opticalMetadataIndexed: Whether optical EXIF headers have already been evaluated for this asset.
    ///   groupKindOverride: Optional persisted user `GroupKind` override locking multi-signal refinement.
    public init(
        pickState: PickState,
        sharpnessScore: Double?,
        speciesLabel: String?,
        isFavorite: Bool? = nil,
        speciesFamily: String? = nil,
        wildlifeScanCompleted: Bool = false,
        sceneTags: [String] = [],
        sceneTagsIndexed: Bool? = nil,
        subjectBoundingBox: NormalizedBoundingBox? = nil,
        opticalEXIF: PersistedOpticalEXIF? = nil,
        opticalMetadataIndexed: Bool? = nil,
        groupKindOverride: GroupKind? = nil
    ) {
        self.pickState = pickState
        self.sharpnessScore = sharpnessScore
        self.speciesLabel = speciesLabel
        self.isFavorite = isFavorite
        self.speciesFamily = speciesFamily
        self.wildlifeScanCompleted = wildlifeScanCompleted
        self.sceneTags = sceneTags
        self.sceneTagsIndexed = sceneTagsIndexed ?? !sceneTags.isEmpty
        self.subjectBoundingBox = subjectBoundingBox
        self.opticalEXIF = opticalEXIF
        self.opticalMetadataIndexed = opticalMetadataIndexed ?? (opticalEXIF != nil)
        self.groupKindOverride = groupKindOverride
    }
}

/// Single-row upsert payload used by `SidecarCatalog.saveStatesBatch(_:)` for atomic single-transaction batch writes.
public struct CatalogBatchWrite: Sendable {
    public let assetID: String
    public let pickState: PickState
    public let sharpnessUpdate: CatalogFieldUpdate<Double>
    public let speciesUpdate: CatalogFieldUpdate<String>
    public let favoriteUpdate: CatalogFieldUpdate<Bool>
    public let familyUpdate: CatalogFieldUpdate<String>
    public let wildlifeScannedUpdate: CatalogFieldUpdate<Bool>
    public let sceneTagsUpdate: CatalogFieldUpdate<String>
    public let subjectBBoxUpdate: CatalogFieldUpdate<NormalizedBoundingBox>
    public let opticalEXIFUpdate: CatalogFieldUpdate<PersistedOpticalEXIF>
    public let groupKindOverrideUpdate: CatalogFieldUpdate<GroupKind>

    /// Creates an explicit batch-upsert item for `SidecarCatalog.saveStatesBatch(_:)`.
    public init(
        assetID: String,
        pickState: PickState,
        sharpnessUpdate: CatalogFieldUpdate<Double> = .unchanged,
        speciesUpdate: CatalogFieldUpdate<String> = .unchanged,
        favoriteUpdate: CatalogFieldUpdate<Bool> = .unchanged,
        familyUpdate: CatalogFieldUpdate<String> = .unchanged,
        wildlifeScannedUpdate: CatalogFieldUpdate<Bool> = .unchanged,
        sceneTagsUpdate: CatalogFieldUpdate<String> = .unchanged,
        subjectBBoxUpdate: CatalogFieldUpdate<NormalizedBoundingBox> = .unchanged,
        opticalEXIFUpdate: CatalogFieldUpdate<PersistedOpticalEXIF> = .unchanged,
        groupKindOverrideUpdate: CatalogFieldUpdate<GroupKind> = .unchanged
    ) {
        self.assetID = assetID
        self.pickState = pickState
        self.sharpnessUpdate = sharpnessUpdate
        self.speciesUpdate = speciesUpdate
        self.favoriteUpdate = favoriteUpdate
        self.familyUpdate = familyUpdate
        self.wildlifeScannedUpdate = wildlifeScannedUpdate
        self.sceneTagsUpdate = sceneTagsUpdate
        self.subjectBBoxUpdate = subjectBBoxUpdate
        self.opticalEXIFUpdate = opticalEXIFUpdate
        self.groupKindOverrideUpdate = groupKindOverrideUpdate
    }

    /// Convenience factory encoding `[String]` scene tags (`""` when empty so 0-tag assets mark `sceneTagsIndexed = true`).
    public static func makeSceneTagsUpdate(_ tags: [String]) -> CatalogFieldUpdate<String> {
        .set(SidecarCatalog.encodeSceneTagsString(tags))
    }
}

/// Non-destructive local SQLite catalog (ADR-006) storing pick/reject flags,
/// sharpness scores, favorites, and wildlife species/family labels without ever mutating original RAW files.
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
            is_favorite INTEGER,
            species_family TEXT,
            wildlife_scanned INTEGER NOT NULL DEFAULT 0,
            scene_tags TEXT,
            subject_bbox TEXT,
            optical_exif TEXT,
            group_kind_override TEXT,
            updated_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS classification_feedback (
            feedback_id TEXT PRIMARY KEY NOT NULL,
            created_at REAL NOT NULL,
            feedback_kind TEXT NOT NULL,
            asset_ids_json TEXT NOT NULL,
            predicted_value TEXT NOT NULL,
            corrected_value TEXT NOT NULL,
            focal_length_mm REAL,
            frame_count INTEGER NOT NULL DEFAULT 1,
            note TEXT
        );
        CREATE TABLE IF NOT EXISTS staged_photo_deletions (
            asset_id TEXT PRIMARY KEY NOT NULL,
            local_identifier TEXT NOT NULL,
            filename TEXT NOT NULL,
            staged_at REAL NOT NULL
        );
        """
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "code \(rc)"
            sqlite3_free(errMsg)
            throw CatalogError.statementFailed(msg)
        }

        // Idempotent column migration for existing Phase 0/1 catalog.sqlite files.
        let existingColumns = try readExistingColumns(db: db, table: "asset_state")
        let migrations: [(column: String, ddl: String)] = [
            ("is_favorite", "ALTER TABLE asset_state ADD COLUMN is_favorite INTEGER;"),
            ("species_family", "ALTER TABLE asset_state ADD COLUMN species_family TEXT;"),
            ("wildlife_scanned", "ALTER TABLE asset_state ADD COLUMN wildlife_scanned INTEGER NOT NULL DEFAULT 0;"),
            ("scene_tags", "ALTER TABLE asset_state ADD COLUMN scene_tags TEXT;"),
            ("subject_bbox", "ALTER TABLE asset_state ADD COLUMN subject_bbox TEXT;"),
            ("optical_exif", "ALTER TABLE asset_state ADD COLUMN optical_exif TEXT;"),
            ("group_kind_override", "ALTER TABLE asset_state ADD COLUMN group_kind_override TEXT;")
        ]
        for migration in migrations where !existingColumns.contains(migration.column) {
            var migErr: UnsafeMutablePointer<CChar>?
            let mrc = sqlite3_exec(db, migration.ddl, nil, nil, &migErr)
            if mrc != SQLITE_OK {
                let msg = migErr.map { String(cString: $0) } ?? "code \(mrc)"
                sqlite3_free(migErr)
                throw CatalogError.statementFailed(msg)
            }
        }
    }

    private static func readExistingColumns(db: OpaquePointer, table: String) throws -> Set<String> {
        var stmt: OpaquePointer?
        let sql = "PRAGMA table_info(\(table));"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var cols = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let namePtr = sqlite3_column_text(stmt, 1) {
                cols.insert(String(cString: namePtr))
            }
        }
        return cols
    }

    /// Persists triage flags, sharpness score, and species label for an asset.
    ///
    /// Convenience overload preserving existing nullable fields when `nil` is passed.
    ///
    /// Args:
    ///   assetID: Stable asset identifier (`PhotoAsset.id`).
    ///   pickState: Updated pick/reject/undecided flag.
    ///   sharpnessScore: Optional subject sharpness score to set (or leave unchanged if `nil`).
    ///   speciesLabel: Optional species label to set (or leave unchanged if `nil`).
    ///   isFavorite: Optional favorite flag to set (or leave unchanged if `nil`).
    ///   speciesFamily: Optional taxonomic family name to set (or leave unchanged if `nil`).
    ///   wildlifeScanCompleted: Optional scan-completion flag to set (or leave unchanged if `nil`).
    ///
    /// Throws:
    ///   `CatalogError.statementFailed` if the SQLite upsert fails.
    public func saveState(
        assetID: String,
        pickState: PickState,
        sharpnessScore: Double? = nil,
        speciesLabel: String? = nil,
        isFavorite: Bool? = nil,
        speciesFamily: String? = nil,
        wildlifeScanCompleted: Bool? = nil,
        sceneTags: [String]? = nil,
        subjectBoundingBox: NormalizedBoundingBox? = nil
    ) throws {
        try saveState(
            assetID: assetID,
            pickState: pickState,
            sharpnessUpdate: sharpnessScore.map { .set($0) } ?? .unchanged,
            speciesUpdate: speciesLabel.map { .set($0) } ?? .unchanged,
            favoriteUpdate: isFavorite.map { .set($0) } ?? .unchanged,
            familyUpdate: speciesFamily.map { .set($0) } ?? .unchanged,
            wildlifeScannedUpdate: wildlifeScanCompleted.map { .set($0) } ?? .unchanged,
            sceneTagsUpdate: sceneTags.map { tags in
                let encoded = Self.encodeSceneTags(tags)
                return .set(encoded)
            } ?? .unchanged,
            subjectBBoxUpdate: subjectBoundingBox.map { .set($0) } ?? .unchanged
        )
    }

    /// Persists triage state with explicit `.unchanged` vs `.set(nil)` semantics for nullable columns.
    ///
    /// Args:
    ///   assetID: Stable asset identifier (`PhotoAsset.id`).
    ///   pickState: Updated pick/reject/undecided flag.
    ///   sharpnessUpdate: Whether to preserve or overwrite/clear `sharpness_score`.
    ///   speciesUpdate: Whether to preserve or overwrite/clear `species_label`.
    ///   favoriteUpdate: Whether to preserve or overwrite/clear `is_favorite`.
    ///   familyUpdate: Whether to preserve or overwrite/clear `species_family`.
    ///   wildlifeScannedUpdate: Whether to preserve or overwrite `wildlife_scanned`.
    ///   sceneTagsUpdate: Whether to preserve or overwrite/clear comma-encoded `scene_tags`.
    ///   subjectBBoxUpdate: Whether to preserve or overwrite/clear `subject_bbox`.
    ///
    /// Throws:
    ///   `CatalogError.statementFailed` if the SQLite upsert fails.
    public func saveState(
        assetID: String,
        pickState: PickState,
        sharpnessUpdate: CatalogFieldUpdate<Double>,
        speciesUpdate: CatalogFieldUpdate<String>,
        favoriteUpdate: CatalogFieldUpdate<Bool> = .unchanged,
        familyUpdate: CatalogFieldUpdate<String> = .unchanged,
        wildlifeScannedUpdate: CatalogFieldUpdate<Bool> = .unchanged,
        sceneTagsUpdate: CatalogFieldUpdate<String> = .unchanged,
        subjectBBoxUpdate: CatalogFieldUpdate<NormalizedBoundingBox> = .unchanged
    ) throws {
        try saveStatesBatch([
            CatalogBatchWrite(
                assetID: assetID,
                pickState: pickState,
                sharpnessUpdate: sharpnessUpdate,
                speciesUpdate: speciesUpdate,
                favoriteUpdate: favoriteUpdate,
                familyUpdate: familyUpdate,
                wildlifeScannedUpdate: wildlifeScannedUpdate,
                sceneTagsUpdate: sceneTagsUpdate,
                subjectBBoxUpdate: subjectBBoxUpdate
            )
        ])
    }

    /// Atomically persists a batch of asset state updates inside a single `BEGIN IMMEDIATE ... COMMIT` WAL transaction
    /// reusing one prepared `sqlite3_stmt` (~100× faster than per-row autocommits on 1,000–100,000 photo libraries).
    ///
    /// Args:
    ///   writes: Batch of `CatalogBatchWrite` items to upsert.
    ///
    /// Throws:
    ///   `CatalogError` if opening the transaction or stepping any upsert fails (automatically rolling back).
    public func saveStatesBatch(_ writes: [CatalogBatchWrite]) throws {
        guard let db else { throw CatalogError.openFailed("Database handle is closed") }
        guard !writes.isEmpty else { return }

        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }

        let sql = """
        INSERT INTO asset_state (
            asset_id, pick_state, sharpness_score, species_label, is_favorite, species_family, wildlife_scanned, scene_tags, subject_bbox, optical_exif, group_kind_override, updated_at
        )
        VALUES (?1, ?2, ?3, ?4, ?8, ?10, COALESCE(?12, 0), ?14, ?16, ?18, ?20, ?5)
        ON CONFLICT(asset_id) DO UPDATE SET
            pick_state = excluded.pick_state,
            sharpness_score = CASE WHEN ?6 != 0 THEN excluded.sharpness_score ELSE asset_state.sharpness_score END,
            species_label = CASE WHEN ?7 != 0 THEN excluded.species_label ELSE asset_state.species_label END,
            is_favorite = CASE WHEN ?9 != 0 THEN excluded.is_favorite ELSE asset_state.is_favorite END,
            species_family = CASE WHEN ?11 != 0 THEN excluded.species_family ELSE asset_state.species_family END,
            wildlife_scanned = CASE WHEN ?13 != 0 THEN COALESCE(?12, 0) ELSE asset_state.wildlife_scanned END,
            scene_tags = CASE WHEN ?15 != 0 THEN excluded.scene_tags ELSE asset_state.scene_tags END,
            subject_bbox = CASE WHEN ?17 != 0 THEN excluded.subject_bbox ELSE asset_state.subject_bbox END,
            optical_exif = CASE WHEN ?19 != 0 THEN excluded.optical_exif ELSE asset_state.optical_exif END,
            group_kind_override = CASE WHEN ?21 != 0 THEN excluded.group_kind_override ELSE asset_state.group_kind_override END,
            updated_at = excluded.updated_at;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let now = Date().timeIntervalSince1970

        do {
            for item in writes {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)

                sqlite3_bind_text(stmt, 1, item.assetID, -1, transient)
                sqlite3_bind_text(stmt, 2, item.pickState.rawValue, -1, transient)
                sqlite3_bind_double(stmt, 5, now)

                switch item.sharpnessUpdate {
                case .unchanged:
                    sqlite3_bind_null(stmt, 3)
                    sqlite3_bind_int(stmt, 6, 0)
                case let .set(v):
                    if let v { sqlite3_bind_double(stmt, 3, v) } else { sqlite3_bind_null(stmt, 3) }
                    sqlite3_bind_int(stmt, 6, 1)
                }

                switch item.speciesUpdate {
                case .unchanged:
                    sqlite3_bind_null(stmt, 4)
                    sqlite3_bind_int(stmt, 7, 0)
                case let .set(v):
                    if let v { sqlite3_bind_text(stmt, 4, v, -1, transient) } else { sqlite3_bind_null(stmt, 4) }
                    sqlite3_bind_int(stmt, 7, 1)
                }

                switch item.favoriteUpdate {
                case .unchanged:
                    sqlite3_bind_null(stmt, 8)
                    sqlite3_bind_int(stmt, 9, 0)
                case let .set(v):
                    if let v { sqlite3_bind_int(stmt, 8, v ? 1 : 0) } else { sqlite3_bind_null(stmt, 8) }
                    sqlite3_bind_int(stmt, 9, 1)
                }

                switch item.familyUpdate {
                case .unchanged:
                    sqlite3_bind_null(stmt, 10)
                    sqlite3_bind_int(stmt, 11, 0)
                case let .set(v):
                    if let v { sqlite3_bind_text(stmt, 10, v, -1, transient) } else { sqlite3_bind_null(stmt, 10) }
                    sqlite3_bind_int(stmt, 11, 1)
                }

                switch item.wildlifeScannedUpdate {
                case .unchanged:
                    sqlite3_bind_null(stmt, 12)
                    sqlite3_bind_int(stmt, 13, 0)
                case let .set(v):
                    sqlite3_bind_int(stmt, 12, (v == true) ? 1 : 0)
                    sqlite3_bind_int(stmt, 13, 1)
                }

                switch item.sceneTagsUpdate {
                case .unchanged:
                    sqlite3_bind_null(stmt, 14)
                    sqlite3_bind_int(stmt, 15, 0)
                case let .set(v):
                    if let v { sqlite3_bind_text(stmt, 14, v, -1, transient) } else { sqlite3_bind_null(stmt, 14) }
                    sqlite3_bind_int(stmt, 15, 1)
                }

                switch item.subjectBBoxUpdate {
                case .unchanged:
                    sqlite3_bind_null(stmt, 16)
                    sqlite3_bind_int(stmt, 17, 0)
                case let .set(box):
                    if let box {
                        let encoded = Self.encodeBoundingBox(box)
                        sqlite3_bind_text(stmt, 16, encoded, -1, transient)
                    } else {
                        sqlite3_bind_null(stmt, 16)
                    }
                    sqlite3_bind_int(stmt, 17, 1)
                }

                switch item.opticalEXIFUpdate {
                case .unchanged:
                    sqlite3_bind_null(stmt, 18)
                    sqlite3_bind_int(stmt, 19, 0)
                case let .set(optical):
                    if let optical, let encoded = Self.encodeOpticalEXIF(optical) {
                        sqlite3_bind_text(stmt, 18, encoded, -1, transient)
                    } else {
                        sqlite3_bind_null(stmt, 18)
                    }
                    sqlite3_bind_int(stmt, 19, 1)
                }

                switch item.groupKindOverrideUpdate {
                case .unchanged:
                    sqlite3_bind_null(stmt, 20)
                    sqlite3_bind_int(stmt, 21, 0)
                case let .set(overrideKind):
                    if let overrideKind {
                        sqlite3_bind_text(stmt, 20, overrideKind.rawValue, -1, transient)
                    } else {
                        sqlite3_bind_null(stmt, 20)
                    }
                    sqlite3_bind_int(stmt, 21, 1)
                }

                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
                }
            }

            guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
                throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
            }
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    /// Removes persisted catalog state rows for deleted assets.
    ///
    /// Args:
    ///   assetIDs: Asset identifiers that were deleted from the library/folder.
    public func removeStates(for assetIDs: [String]) throws {
        guard let db else { throw CatalogError.openFailed("Database handle is closed") }
        guard !assetIDs.isEmpty else { return }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let chunkSize = 400
        var start = 0
        while start < assetIDs.count {
            let end = min(start + chunkSize, assetIDs.count)
            let slice = assetIDs[start..<end]
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            let sql = "DELETE FROM asset_state WHERE asset_id IN (\(placeholders));"

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }

            for (offset, id) in slice.enumerated() {
                sqlite3_bind_text(stmt, Int32(offset + 1), id, -1, transient)
            }
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_DONE else {
                throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
            }
            start = end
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

        // At >= 4,096 requested IDs (e.g., 10,000–100,000 photo libraries), a single sequential table scan
        // filtered by an in-memory Set is ~8–10× faster than compiling & probing hundreds of `IN (...)` B-tree queries.
        if assetIDs.count >= 4_096 {
            let requested = Set(assetIDs)
            let sql = "SELECT asset_id, pick_state, sharpness_score, species_label, is_favorite, species_family, wildlife_scanned, scene_tags, subject_bbox, optical_exif, group_kind_override FROM asset_state;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            var result: [String: PersistedAssetState] = [:]
            result.reserveCapacity(min(assetIDs.count, 16_384))
            try Self.readRows(from: stmt, db: db, into: &result, filterIDs: requested)
            return result
        }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var result: [String: PersistedAssetState] = [:]
        result.reserveCapacity(min(assetIDs.count, 4_096))
        let chunkSize = 400

        var start = 0
        while start < assetIDs.count {
            let end = min(start + chunkSize, assetIDs.count)
            let slice = assetIDs[start..<end]
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            let sql = "SELECT asset_id, pick_state, sharpness_score, species_label, is_favorite, species_family, wildlife_scanned, scene_tags, subject_bbox, optical_exif, group_kind_override FROM asset_state WHERE asset_id IN (\(placeholders));"

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }

            for (offset, id) in slice.enumerated() {
                sqlite3_bind_text(stmt, Int32(offset + 1), id, -1, transient)
            }

            try Self.readRows(from: stmt, db: db, into: &result, filterIDs: nil)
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
        let sql = "SELECT asset_id, pick_state, sharpness_score, species_label, is_favorite, species_family, wildlife_scanned, scene_tags, subject_bbox, optical_exif, group_kind_override FROM asset_state;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        var result: [String: PersistedAssetState] = [:]
        try Self.readRows(from: stmt, db: db, into: &result, filterIDs: nil)
        return result
    }

    private static func readRows(
        from stmt: OpaquePointer,
        db: OpaquePointer,
        into result: inout [String: PersistedAssetState],
        filterIDs: Set<String>?
    ) throws {
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                guard let idPtr = sqlite3_column_text(stmt, 0),
                      let pickPtr = sqlite3_column_text(stmt, 1) else { continue }
                let id = String(cString: idPtr)
                if let filterIDs, !filterIDs.contains(id) {
                    continue
                }
                let pick = PickState(rawValue: String(cString: pickPtr)) ?? .undecided
                let sharpness: Double? = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 2)
                let species: String? = sqlite3_column_text(stmt, 3).map { String(cString: $0) }
                let favorite: Bool? = sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : (sqlite3_column_int(stmt, 4) != 0)
                let family: String? = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
                let scanned: Bool = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? false : (sqlite3_column_int(stmt, 6) != 0)
                let sceneTagsColType = sqlite3_column_type(stmt, 7)
                let sceneTagsIndexed = sceneTagsColType != SQLITE_NULL
                let rawSceneTags: String? = sceneTagsIndexed ? sqlite3_column_text(stmt, 7).map { String(cString: $0) } : nil
                let sceneTags = decodeSceneTags(rawSceneTags)
                let rawBBox: String? = sqlite3_column_type(stmt, 8) == SQLITE_NULL
                    ? nil
                    : sqlite3_column_text(stmt, 8).map { String(cString: $0) }
                let subjectBBox = decodeBoundingBox(rawBBox)
                let opticalColType = sqlite3_column_type(stmt, 9)
                let opticalIndexed = opticalColType != SQLITE_NULL
                let rawOptical: String? = opticalIndexed ? sqlite3_column_text(stmt, 9).map { String(cString: $0) } : nil
                let opticalEXIF = decodeOpticalEXIF(rawOptical)
                let rawGroupOverride: String? = sqlite3_column_type(stmt, 10) == SQLITE_NULL
                    ? nil
                    : sqlite3_column_text(stmt, 10).map { String(cString: $0) }
                let groupKindOverride = rawGroupOverride.flatMap { GroupKind(rawValue: $0) }
                result[id] = PersistedAssetState(
                    pickState: pick,
                    sharpnessScore: sharpness,
                    speciesLabel: species,
                    isFavorite: favorite,
                    speciesFamily: family,
                    wildlifeScanCompleted: scanned,
                    sceneTags: sceneTags,
                    sceneTagsIndexed: sceneTagsIndexed,
                    subjectBoundingBox: subjectBBox,
                    opticalEXIF: opticalEXIF,
                    opticalMetadataIndexed: opticalIndexed,
                    groupKindOverride: groupKindOverride
                )
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    /// Encodes normalized scene tags into a comma-delimited string (`""` when empty so 0-tag scans persist as non-NULL).
    public static func encodeSceneTagsString(_ tags: [String]) -> String {
        var seen = Set<String>()
        var normalized: [String] = []
        for raw in tags {
            let clean = raw
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: ",", with: " ")
            guard !clean.isEmpty, seen.insert(clean).inserted else { continue }
            normalized.append(clean)
        }
        return normalized.joined(separator: ",")
    }

    private static func encodeSceneTags(_ tags: [String]) -> String? {
        encodeSceneTagsString(tags)
    }

    private static func decodeSceneTags(_ raw: String?) -> [String] {
        guard let raw, !raw.isEmpty else { return [] }
        return raw
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private static func encodeBoundingBox(_ box: NormalizedBoundingBox) -> String {
        String(format: "%.4f,%.4f,%.4f,%.4f", box.x, box.y, box.width, box.height)
    }

    private static func decodeBoundingBox(_ raw: String?) -> NormalizedBoundingBox? {
        guard let raw, !raw.isEmpty else { return nil }
        let parts = raw.split(separator: ",")
        guard parts.count == 4,
              let x = Double(parts[0]),
              let y = Double(parts[1]),
              let w = Double(parts[2]),
              let h = Double(parts[3]) else {
            return nil
        }
        return NormalizedBoundingBox(x: x, y: y, width: w, height: h)
    }

    private static func encodeOpticalEXIF(_ optical: PersistedOpticalEXIF) -> String? {
        guard let data = try? JSONEncoder().encode(optical) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decodeOpticalEXIF(_ raw: String?) -> PersistedOpticalEXIF? {
        guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PersistedOpticalEXIF.self, from: data)
    }

    // MARK: - User Classification Feedback Log (Misclassified Groups & Species)

    /// Appends a structured user misidentification feedback entry into `classification_feedback`.
    ///
    /// Args:
    ///   record: `ClassificationFeedbackRecord` capturing predicted vs. corrected classification.
    ///
    /// Throws:
    ///   `CatalogError` if the SQLite insert fails.
    public func recordClassificationFeedback(_ record: ClassificationFeedbackRecord) throws {
        guard let db else { throw CatalogError.openFailed("Database handle is closed") }
        let sql = """
        INSERT OR REPLACE INTO classification_feedback (
            feedback_id, created_at, feedback_kind, asset_ids_json, predicted_value, corrected_value, focal_length_mm, frame_count, note
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let idsJSON = (try? JSONEncoder().encode(record.assetIDs)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"

        sqlite3_bind_text(stmt, 1, record.id, -1, transient)
        sqlite3_bind_double(stmt, 2, record.createdAt.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 3, record.kind.rawValue, -1, transient)
        sqlite3_bind_text(stmt, 4, idsJSON, -1, transient)
        sqlite3_bind_text(stmt, 5, record.predictedValue, -1, transient)
        sqlite3_bind_text(stmt, 6, record.correctedValue, -1, transient)
        if let fl = record.focalLengthMM {
            sqlite3_bind_double(stmt, 7, fl)
        } else {
            sqlite3_bind_null(stmt, 7)
        }
        sqlite3_bind_int(stmt, 8, Int32(record.frameCount))
        if let note = record.note, !note.isEmpty {
            sqlite3_bind_text(stmt, 9, note, -1, transient)
        } else {
            sqlite3_bind_null(stmt, 9)
        }

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Loads recorded classification feedback entries ordered newest-first.
    ///
    /// Args:
    ///   limit: Maximum number of records to return (default `500`).
    ///
    /// Returns:
    ///   Ordered `[ClassificationFeedbackRecord]` list.
    ///
    /// Throws:
    ///   `CatalogError` if the SQLite query fails.
    public func loadClassificationFeedback(limit: Int = 500) throws -> [ClassificationFeedbackRecord] {
        guard let db else { throw CatalogError.openFailed("Database handle is closed") }
        let sql = """
        SELECT feedback_id, created_at, feedback_kind, asset_ids_json, predicted_value, corrected_value, focal_length_mm, frame_count, note
        FROM classification_feedback
        ORDER BY created_at DESC
        LIMIT ?1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(max(1, limit)))

        var records: [ClassificationFeedbackRecord] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                guard let idPtr = sqlite3_column_text(stmt, 0),
                      let kindPtr = sqlite3_column_text(stmt, 2),
                      let idsPtr = sqlite3_column_text(stmt, 3),
                      let predPtr = sqlite3_column_text(stmt, 4),
                      let corrPtr = sqlite3_column_text(stmt, 5) else {
                    continue
                }
                let id = String(cString: idPtr)
                let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 1))
                let kind = ClassificationFeedbackKind(rawValue: String(cString: kindPtr)) ?? .groupKind
                let idsJSON = String(cString: idsPtr)
                let assetIDs = (idsJSON.data(using: .utf8).flatMap { try? JSONDecoder().decode([String].self, from: $0) }) ?? []
                let predicted = String(cString: predPtr)
                let corrected = String(cString: corrPtr)
                let focal: Double? = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 6)
                let frameCount = Int(sqlite3_column_int(stmt, 7))
                let note: String? = sqlite3_column_type(stmt, 8) == SQLITE_NULL
                    ? nil
                    : sqlite3_column_text(stmt, 8).map { String(cString: $0) }
                records.append(
                    ClassificationFeedbackRecord(
                        id: id,
                        createdAt: createdAt,
                        kind: kind,
                        assetIDs: assetIDs,
                        predictedValue: predicted,
                        correctedValue: corrected,
                        focalLengthMM: focal,
                        frameCount: frameCount,
                        note: note
                    )
                )
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
            }
        }
        return records
    }

    /// Returns the total number of saved classification feedback entries.
    public func classificationFeedbackCount() throws -> Int {
        guard let db else { throw CatalogError.openFailed("Database handle is closed") }
        let sql = "SELECT COUNT(*) FROM classification_feedback;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        if sqlite3_step(stmt) == SQLITE_ROW {
            return Int(sqlite3_column_int(stmt, 0))
        }
        return 0
    }

    /// Exports all recorded classification feedback entries as pretty-printed JSON to `destinationURL`.
    ///
    /// Args:
    ///   destinationURL: Local file URL to write.
    ///
    /// Returns:
    ///   Number of feedback records written.
    @discardableResult
    public func exportClassificationFeedbackJSON(to destinationURL: URL) throws -> Int {
        let records = try loadClassificationFeedback(limit: 10_000)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(records)
        try data.write(to: destinationURL, options: .atomic)
        return records.count
    }

    // MARK: - Staged Apple Photos Deletions (Single-Batch Confirmation Queue)

    /// Loads all persisted Apple Photos deletion records ordered most-recently-staged first.
    ///
    /// Returns:
    ///   Ordered `[StagedPhotoDeletionRecord]` entries (`[]` if none or if the catalog cannot be queried).
    ///
    /// Note:
    ///   Supports Apple's Human Interface Guidelines
    ///   (https://developer.apple.com/design/human-interface-guidelines) by persisting reversible
    ///   staged deletions across sessions until the user commits them in one confirmation batch.
    public func loadStagedPhotoDeletions() -> [StagedPhotoDeletionRecord] {
        guard let db else { return [] }
        let sql = """
        SELECT asset_id, local_identifier, filename, staged_at
        FROM staged_photo_deletions
        ORDER BY staged_at DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        var records: [StagedPhotoDeletionRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let idPtr = sqlite3_column_text(stmt, 0),
                  let localIDPtr = sqlite3_column_text(stmt, 1),
                  let filenamePtr = sqlite3_column_text(stmt, 2) else {
                continue
            }
            let assetID = String(cString: idPtr)
            let localIdentifier = String(cString: localIDPtr)
            let filename = String(cString: filenamePtr)
            let stagedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3))
            records.append(
                StagedPhotoDeletionRecord(
                    assetID: assetID,
                    localIdentifier: localIdentifier,
                    filename: filename,
                    stagedAt: stagedAt
                )
            )
        }
        return records
    }

    /// Atomically inserts or replaces staged Apple Photos deletion records inside a single SQLite transaction.
    ///
    /// Args:
    ///   records: Staged deletion records to persist.
    ///
    /// Throws:
    ///   `CatalogError` if opening the transaction or executing any upsert fails.
    public func addStagedPhotoDeletions(_ records: [StagedPhotoDeletionRecord]) throws {
        guard let db else { throw CatalogError.openFailed("Database handle is closed") }
        guard !records.isEmpty else { return }

        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }

        let sql = """
        INSERT OR REPLACE INTO staged_photo_deletions (
            asset_id, local_identifier, filename, staged_at
        ) VALUES (?1, ?2, ?3, ?4);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        do {
            for record in records {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, record.assetID, -1, transient)
                sqlite3_bind_text(stmt, 2, record.localIdentifier, -1, transient)
                sqlite3_bind_text(stmt, 3, record.filename, -1, transient)
                sqlite3_bind_double(stmt, 4, record.stagedAt.timeIntervalSince1970)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
                }
            }
            guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
                throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
            }
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    /// Removes specific staged Apple Photos deletion records by `asset_id`.
    ///
    /// Args:
    ///   assetIDs: Asset identifiers to unstage (e.g., after Undo or Restore).
    ///
    /// Throws:
    ///   `CatalogError` if preparing or executing any delete chunk fails.
    public func removeStagedPhotoDeletions(assetIDs: [String]) throws {
        guard let db else { throw CatalogError.openFailed("Database handle is closed") }
        guard !assetIDs.isEmpty else { return }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let chunkSize = 400
        var start = 0
        while start < assetIDs.count {
            let end = min(start + chunkSize, assetIDs.count)
            let slice = assetIDs[start..<end]
            let placeholders = Array(repeating: "?", count: slice.count).joined(separator: ",")
            let sql = "DELETE FROM staged_photo_deletions WHERE asset_id IN (\(placeholders));"

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }

            for (offset, id) in slice.enumerated() {
                sqlite3_bind_text(stmt, Int32(offset + 1), id, -1, transient)
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
            }
            start = end
        }
    }

    /// Clears every row in `staged_photo_deletions` after committing or resetting the queue.
    ///
    /// Throws:
    ///   `CatalogError` if executing the delete statement fails.
    public func clearAllStagedPhotoDeletions() throws {
        guard let db else { throw CatalogError.openFailed("Database handle is closed") }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, "DELETE FROM staged_photo_deletions;", nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "code \(rc)"
            sqlite3_free(errMsg)
            throw CatalogError.statementFailed(msg)
        }
    }
}
