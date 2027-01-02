import Foundation
import os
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
    public let manualGroupID: String?
    public let sceneTagsSchemaVersion: Int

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
    ///   manualGroupID: Optional persisted user-assigned group ID locking combined groups across refinement and restarts.
    ///   sceneTagsSchemaVersion: Schema version under which `sceneTags` was generated (`0` for legacy rows).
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
        groupKindOverride: GroupKind? = nil,
        manualGroupID: String? = nil,
        sceneTagsSchemaVersion: Int = 0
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
        self.manualGroupID = manualGroupID
        self.sceneTagsSchemaVersion = sceneTagsSchemaVersion
    }
}

/// Single-row upsert payload used by `SidecarCatalog.saveStatesBatch(_:)` for atomic single-transaction batch writes.
public struct CatalogBatchWrite: Sendable {
    public let assetID: String
    public let pickStateUpdate: CatalogFieldUpdate<PickState>
    public let sharpnessUpdate: CatalogFieldUpdate<Double>
    public let speciesUpdate: CatalogFieldUpdate<String>
    public let favoriteUpdate: CatalogFieldUpdate<Bool>
    public let familyUpdate: CatalogFieldUpdate<String>
    public let wildlifeScannedUpdate: CatalogFieldUpdate<Bool>
    public let sceneTagsUpdate: CatalogFieldUpdate<String>
    public let subjectBBoxUpdate: CatalogFieldUpdate<NormalizedBoundingBox>
    public let opticalEXIFUpdate: CatalogFieldUpdate<PersistedOpticalEXIF>
    public let groupKindOverrideUpdate: CatalogFieldUpdate<GroupKind>
    public let manualGroupIDUpdate: CatalogFieldUpdate<String>

    /// Creates an explicit batch-upsert item for `SidecarCatalog.saveStatesBatch(_:)`.
    ///
    /// Legacy `pick_state` rows in SQLite stay untouched whenever `pickStateUpdate` is `.unchanged`.
    public init(
        assetID: String,
        pickStateUpdate: CatalogFieldUpdate<PickState> = .unchanged,
        sharpnessUpdate: CatalogFieldUpdate<Double> = .unchanged,
        speciesUpdate: CatalogFieldUpdate<String> = .unchanged,
        favoriteUpdate: CatalogFieldUpdate<Bool> = .unchanged,
        familyUpdate: CatalogFieldUpdate<String> = .unchanged,
        wildlifeScannedUpdate: CatalogFieldUpdate<Bool> = .unchanged,
        sceneTagsUpdate: CatalogFieldUpdate<String> = .unchanged,
        subjectBBoxUpdate: CatalogFieldUpdate<NormalizedBoundingBox> = .unchanged,
        opticalEXIFUpdate: CatalogFieldUpdate<PersistedOpticalEXIF> = .unchanged,
        groupKindOverrideUpdate: CatalogFieldUpdate<GroupKind> = .unchanged,
        manualGroupIDUpdate: CatalogFieldUpdate<String> = .unchanged
    ) {
        self.assetID = assetID
        self.pickStateUpdate = pickStateUpdate
        self.sharpnessUpdate = sharpnessUpdate
        self.speciesUpdate = speciesUpdate
        self.favoriteUpdate = favoriteUpdate
        self.familyUpdate = familyUpdate
        self.wildlifeScannedUpdate = wildlifeScannedUpdate
        self.sceneTagsUpdate = sceneTagsUpdate
        self.subjectBBoxUpdate = subjectBBoxUpdate
        self.opticalEXIFUpdate = opticalEXIFUpdate
        self.groupKindOverrideUpdate = groupKindOverrideUpdate
        self.manualGroupIDUpdate = manualGroupIDUpdate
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

    private static let logger = Logger(subsystem: "com.nekrutnikolai.kestrel", category: "SidecarCatalog")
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
            scene_tags_version INTEGER NOT NULL DEFAULT 0,
            subject_bbox TEXT,
            optical_exif TEXT,
            group_kind_override TEXT,
            manual_group_id TEXT,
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
        CREATE TABLE IF NOT EXISTS merged_masters (
            master_id TEXT PRIMARY KEY NOT NULL,
            source_group_id TEXT NOT NULL,
            source_asset_ids_json TEXT NOT NULL,
            exported_asset_id TEXT,
            kind TEXT NOT NULL,
            projection TEXT,
            pixel_width INTEGER NOT NULL,
            pixel_height INTEGER NOT NULL,
            matched_feature_count INTEGER NOT NULL DEFAULT 0,
            fused_slice_count INTEGER NOT NULL DEFAULT 0,
            elapsed_seconds REAL NOT NULL DEFAULT 0,
            alignment_map_path TEXT,
            coverage_map_path TEXT,
            display_preview_path TEXT,
            tile_pyramid_dir TEXT,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_merged_masters_exported_asset_id
            ON merged_masters(exported_asset_id);
        CREATE INDEX IF NOT EXISTS idx_merged_masters_source_group_id
            ON merged_masters(source_group_id);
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
            ("group_kind_override", "ALTER TABLE asset_state ADD COLUMN group_kind_override TEXT;"),
            ("scene_tags_version", "ALTER TABLE asset_state ADD COLUMN scene_tags_version INTEGER NOT NULL DEFAULT 0;"),
            ("manual_group_id", "ALTER TABLE asset_state ADD COLUMN manual_group_id TEXT;")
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
                pickStateUpdate: .set(pickState),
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
            asset_id, pick_state, sharpness_score, species_label, is_favorite, species_family, wildlife_scanned, scene_tags, subject_bbox, optical_exif, group_kind_override, manual_group_id, scene_tags_version, updated_at
        )
        VALUES (?1, COALESCE(?2, 'undecided'), ?3, ?4, ?8, ?10, COALESCE(?12, 0), ?14, ?16, ?18, ?20, ?23, COALESCE(?25, 0), ?5)
        ON CONFLICT(asset_id) DO UPDATE SET
            pick_state = CASE WHEN ?22 != 0 THEN COALESCE(?2, 'undecided') ELSE asset_state.pick_state END,
            sharpness_score = CASE WHEN ?6 != 0 THEN excluded.sharpness_score ELSE asset_state.sharpness_score END,
            species_label = CASE WHEN ?7 != 0 THEN excluded.species_label ELSE asset_state.species_label END,
            is_favorite = CASE WHEN ?9 != 0 THEN excluded.is_favorite ELSE asset_state.is_favorite END,
            species_family = CASE WHEN ?11 != 0 THEN excluded.species_family ELSE asset_state.species_family END,
            wildlife_scanned = CASE WHEN ?13 != 0 THEN COALESCE(?12, 0) ELSE asset_state.wildlife_scanned END,
            scene_tags = CASE WHEN ?15 != 0 THEN excluded.scene_tags ELSE asset_state.scene_tags END,
            subject_bbox = CASE WHEN ?17 != 0 THEN excluded.subject_bbox ELSE asset_state.subject_bbox END,
            optical_exif = CASE WHEN ?19 != 0 THEN excluded.optical_exif ELSE asset_state.optical_exif END,
            group_kind_override = CASE WHEN ?21 != 0 THEN excluded.group_kind_override ELSE asset_state.group_kind_override END,
            manual_group_id = CASE WHEN ?24 != 0 THEN excluded.manual_group_id ELSE asset_state.manual_group_id END,
            scene_tags_version = CASE WHEN ?26 != 0 THEN COALESCE(?25, 0) ELSE asset_state.scene_tags_version END,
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
        let jsonEncoder = JSONEncoder()

        do {
            for item in writes {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)

                sqlite3_bind_text(stmt, 1, item.assetID, -1, transient)
                switch item.pickStateUpdate {
                case .unchanged:
                    sqlite3_bind_null(stmt, 2)
                    sqlite3_bind_int(stmt, 22, 0)
                case let .set(pick):
                    let raw = (pick ?? .undecided).rawValue
                    sqlite3_bind_text(stmt, 2, raw, -1, transient)
                    sqlite3_bind_int(stmt, 22, 1)
                }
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
                    sqlite3_bind_null(stmt, 25)
                    sqlite3_bind_int(stmt, 26, 0)
                case let .set(v):
                    if let v {
                        sqlite3_bind_text(stmt, 14, v, -1, transient)
                        sqlite3_bind_int(stmt, 25, Int32(PhotoAsset.currentSceneTagsSchemaVersion))
                    } else {
                        sqlite3_bind_null(stmt, 14)
                        sqlite3_bind_int(stmt, 25, 0)
                    }
                    sqlite3_bind_int(stmt, 15, 1)
                    sqlite3_bind_int(stmt, 26, 1)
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
                    if let optical, let encoded = Self.encodeOpticalEXIF(optical, encoder: jsonEncoder) {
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

                switch item.manualGroupIDUpdate {
                case .unchanged:
                    sqlite3_bind_null(stmt, 23)
                    sqlite3_bind_int(stmt, 24, 0)
                case let .set(groupID):
                    if let groupID, !groupID.isEmpty {
                        sqlite3_bind_text(stmt, 23, groupID, -1, transient)
                    } else {
                        sqlite3_bind_null(stmt, 23)
                    }
                    sqlite3_bind_int(stmt, 24, 1)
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

        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let chunkSize = 400
        var start = 0
        do {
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
            guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
                throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
            }
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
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
            let sql = "SELECT asset_id, pick_state, sharpness_score, species_label, is_favorite, species_family, wildlife_scanned, scene_tags, subject_bbox, optical_exif, group_kind_override, scene_tags_version, manual_group_id FROM asset_state;"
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
            let sql = "SELECT asset_id, pick_state, sharpness_score, species_label, is_favorite, species_family, wildlife_scanned, scene_tags, subject_bbox, optical_exif, group_kind_override, scene_tags_version, manual_group_id FROM asset_state WHERE asset_id IN (\(placeholders));"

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
        let sql = "SELECT asset_id, pick_state, sharpness_score, species_label, is_favorite, species_family, wildlife_scanned, scene_tags, subject_bbox, optical_exif, group_kind_override, scene_tags_version, manual_group_id FROM asset_state;"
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
        let jsonDecoder = JSONDecoder()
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
                let rawSceneTags: String? = sceneTagsColType != SQLITE_NULL ? sqlite3_column_text(stmt, 7).map { String(cString: $0) } : nil
                let sceneTags = decodeSceneTags(rawSceneTags)
                let rawBBox: String? = sqlite3_column_type(stmt, 8) == SQLITE_NULL
                    ? nil
                    : sqlite3_column_text(stmt, 8).map { String(cString: $0) }
                let subjectBBox = decodeBoundingBox(rawBBox)
                let opticalColType = sqlite3_column_type(stmt, 9)
                let opticalIndexed = opticalColType != SQLITE_NULL
                let rawOptical: String? = opticalIndexed ? sqlite3_column_text(stmt, 9).map { String(cString: $0) } : nil
                let opticalEXIF = decodeOpticalEXIF(rawOptical, decoder: jsonDecoder)
                let rawGroupOverride: String? = sqlite3_column_type(stmt, 10) == SQLITE_NULL
                    ? nil
                    : sqlite3_column_text(stmt, 10).map { String(cString: $0) }
                let groupKindOverride = rawGroupOverride.flatMap { GroupKind(rawValue: $0) }
                let sceneTagsVersion: Int = sqlite3_column_type(stmt, 11) == SQLITE_NULL ? 0 : Int(sqlite3_column_int(stmt, 11))
                // Legacy rows with scene_tags != NULL and version < current keep loaded tags searchable while reporting unindexed so background refresh runs.
                let sceneTagsIndexed = (sceneTagsColType != SQLITE_NULL) && (sceneTagsVersion >= PhotoAsset.currentSceneTagsSchemaVersion)
                let rawManualGroupID: String? = sqlite3_column_type(stmt, 12) == SQLITE_NULL
                    ? nil
                    : sqlite3_column_text(stmt, 12).map { String(cString: $0) }
                let manualGroupID = rawManualGroupID.flatMap { $0.isEmpty ? nil : $0 }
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
                    groupKindOverride: groupKindOverride,
                    manualGroupID: manualGroupID,
                    sceneTagsSchemaVersion: sceneTagsVersion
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

    private static func encodeOpticalEXIF(_ optical: PersistedOpticalEXIF, encoder: JSONEncoder = JSONEncoder()) -> String? {
        guard let data = try? encoder.encode(optical) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func decodeOpticalEXIF(_ raw: String?, decoder: JSONDecoder = JSONDecoder()) -> PersistedOpticalEXIF? {
        guard let raw, !raw.isEmpty, let data = raw.data(using: .utf8) else { return nil }
        return try? decoder.decode(PersistedOpticalEXIF.self, from: data)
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
        sqlite3_bind_int(stmt, 8, Int32(clamping: record.frameCount))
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
            Self.logger.error("Failed preparing loadStagedPhotoDeletions: \(String(cString: sqlite3_errmsg(db)), privacy: .public)")
            return []
        }
        defer { sqlite3_finalize(stmt) }

        var records: [StagedPhotoDeletionRecord] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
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
            } else if rc == SQLITE_DONE {
                break
            } else {
                Self.logger.error("Failed stepping loadStagedPhotoDeletions: \(String(cString: sqlite3_errmsg(db)), privacy: .public)")
                break
            }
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

        guard sqlite3_exec(db, "BEGIN IMMEDIATE TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let chunkSize = 400
        var start = 0
        do {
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
            guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
                throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
            }
        } catch {
            _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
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

    // MARK: - Merged Masters & Diagnostic Artifacts (Panoramas & Focus Stacks)

    /// Persists or replaces a `MergedMasterRecord` linking a generated Panorama or Focus Stack
    /// master to its originating group and optional exported Apple Photos / disk identifier.
    ///
    /// Args:
    ///   record: Metadata and local artifact paths to persist.
    ///
    /// Throws:
    ///   `CatalogError` if encoding or executing the upsert fails.
    public func saveMergedMasterRecord(_ record: MergedMasterRecord) throws {
        guard let db else { throw CatalogError.openFailed("Database handle is closed") }
        let assetIDsData = try JSONEncoder().encode(record.sourceAssetIDs)
        let assetIDsJSON = String(data: assetIDsData, encoding: .utf8) ?? "[]"

        let sql = """
        INSERT INTO merged_masters (
            master_id, source_group_id, source_asset_ids_json, exported_asset_id,
            kind, projection, pixel_width, pixel_height, matched_feature_count,
            fused_slice_count, elapsed_seconds, alignment_map_path, coverage_map_path,
            display_preview_path, tile_pyramid_dir, created_at
        ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16)
        ON CONFLICT(master_id) DO UPDATE SET
            source_group_id = excluded.source_group_id,
            source_asset_ids_json = excluded.source_asset_ids_json,
            exported_asset_id = COALESCE(excluded.exported_asset_id, merged_masters.exported_asset_id),
            kind = excluded.kind,
            projection = COALESCE(excluded.projection, merged_masters.projection),
            pixel_width = excluded.pixel_width,
            pixel_height = excluded.pixel_height,
            matched_feature_count = excluded.matched_feature_count,
            fused_slice_count = excluded.fused_slice_count,
            elapsed_seconds = excluded.elapsed_seconds,
            alignment_map_path = COALESCE(excluded.alignment_map_path, merged_masters.alignment_map_path),
            coverage_map_path = COALESCE(excluded.coverage_map_path, merged_masters.coverage_map_path),
            display_preview_path = COALESCE(excluded.display_preview_path, merged_masters.display_preview_path),
            tile_pyramid_dir = COALESCE(excluded.tile_pyramid_dir, merged_masters.tile_pyramid_dir),
            created_at = excluded.created_at;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, record.masterID, -1, transient)
        sqlite3_bind_text(stmt, 2, record.sourceGroupID, -1, transient)
        sqlite3_bind_text(stmt, 3, assetIDsJSON, -1, transient)
        Self.bindOptionalText(stmt, index: 4, value: record.exportedAssetID, transient: transient)
        sqlite3_bind_text(stmt, 5, record.kind.rawValue, -1, transient)
        Self.bindOptionalText(stmt, index: 6, value: record.projection?.rawValue, transient: transient)
        sqlite3_bind_int(stmt, 7, Int32(clamping: record.pixelWidth))
        sqlite3_bind_int(stmt, 8, Int32(clamping: record.pixelHeight))
        sqlite3_bind_int(stmt, 9, Int32(clamping: record.matchedFeatureCount))
        sqlite3_bind_int(stmt, 10, Int32(clamping: record.fusedSliceCount))
        sqlite3_bind_double(stmt, 11, record.elapsedSeconds)
        Self.bindOptionalText(stmt, index: 12, value: record.alignmentMapPath, transient: transient)
        Self.bindOptionalText(stmt, index: 13, value: record.coverageMapPath, transient: transient)
        Self.bindOptionalText(stmt, index: 14, value: record.displayPreviewPath, transient: transient)
        Self.bindOptionalText(stmt, index: 15, value: record.tilePyramidDir, transient: transient)
        sqlite3_bind_double(stmt, 16, record.createdAt.timeIntervalSince1970)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Updates `exported_asset_id` for an existing `merged_masters` entry after save/export completes.
    public func updateMergedMasterExportedAssetID(masterID: String, exportedAssetID: String) throws {
        guard let db else { throw CatalogError.openFailed("Database handle is closed") }
        let sql = "UPDATE merged_masters SET exported_asset_id = ?1 WHERE master_id = ?2;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, exportedAssetID, -1, transient)
        sqlite3_bind_text(stmt, 2, masterID, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Looks up the most recent `MergedMasterRecord` linked to an exported Apple Photos or disk identifier.
    public func loadMergedMaster(exportedAssetID: String) -> MergedMasterRecord? {
        guard let db, !exportedAssetID.isEmpty else { return nil }
        let sql = """
        SELECT master_id, source_group_id, source_asset_ids_json, exported_asset_id,
               kind, projection, pixel_width, pixel_height, matched_feature_count,
               fused_slice_count, elapsed_seconds, alignment_map_path, coverage_map_path,
               display_preview_path, tile_pyramid_dir, created_at
        FROM merged_masters
        WHERE exported_asset_id = ?1
        ORDER BY created_at DESC
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            Self.logger.error("Failed preparing loadMergedMaster(exportedAssetID:): \(String(cString: sqlite3_errmsg(db)), privacy: .public)")
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, exportedAssetID, -1, transient)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else {
            if rc != SQLITE_DONE {
                Self.logger.error("Failed stepping loadMergedMaster(exportedAssetID:): \(String(cString: sqlite3_errmsg(db)), privacy: .public)")
            }
            return nil
        }
        return Self.decodeMergedMasterRow(stmt, decoder: JSONDecoder())
    }

    /// Looks up the most recent `MergedMasterRecord` for `sourceGroupID` (and optional `kind`).
    public func loadMergedMaster(sourceGroupID: String, kind: GroupKind? = nil) -> MergedMasterRecord? {
        guard let db, !sourceGroupID.isEmpty else { return nil }
        let sql: String
        if kind != nil {
            sql = """
            SELECT master_id, source_group_id, source_asset_ids_json, exported_asset_id,
                   kind, projection, pixel_width, pixel_height, matched_feature_count,
                   fused_slice_count, elapsed_seconds, alignment_map_path, coverage_map_path,
                   display_preview_path, tile_pyramid_dir, created_at
            FROM merged_masters
            WHERE source_group_id = ?1 AND kind = ?2
            ORDER BY created_at DESC
            LIMIT 1;
            """
        } else {
            sql = """
            SELECT master_id, source_group_id, source_asset_ids_json, exported_asset_id,
                   kind, projection, pixel_width, pixel_height, matched_feature_count,
                   fused_slice_count, elapsed_seconds, alignment_map_path, coverage_map_path,
                   display_preview_path, tile_pyramid_dir, created_at
            FROM merged_masters
            WHERE source_group_id = ?1
            ORDER BY created_at DESC
            LIMIT 1;
            """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            Self.logger.error("Failed preparing loadMergedMaster(sourceGroupID:): \(String(cString: sqlite3_errmsg(db)), privacy: .public)")
            return nil
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, sourceGroupID, -1, transient)
        if let kind {
            sqlite3_bind_text(stmt, 2, kind.rawValue, -1, transient)
        }
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_ROW else {
            if rc != SQLITE_DONE {
                Self.logger.error("Failed stepping loadMergedMaster(sourceGroupID:): \(String(cString: sqlite3_errmsg(db)), privacy: .public)")
            }
            return nil
        }
        return Self.decodeMergedMasterRow(stmt, decoder: JSONDecoder())
    }

    /// Fallback lookup returning the newest `MergedMasterRecord` whose `sourceAssetIDs` overlaps `assetIDs`.
    /// Used when refinement re-partitions a group and changes its deterministic `sourceGroupID`.
    public func loadMergedMaster(
        containingAnySourceAssetIDs assetIDs: [String],
        kind: GroupKind? = nil
    ) -> MergedMasterRecord? {
        guard !assetIDs.isEmpty else { return nil }
        let targetSet = Set(assetIDs)
        for record in loadAllMergedMasters(limit: 5_000) {
            if let kind, record.kind != kind { continue }
            if record.sourceAssetIDs.contains(where: { targetSet.contains($0) }) {
                return record
            }
        }
        return nil
    }

    /// Loads all persisted `MergedMasterRecord` rows ordered newest-first.
    public func loadAllMergedMasters(limit: Int = 5_000) -> [MergedMasterRecord] {
        guard let db else { return [] }
        let sql = """
        SELECT master_id, source_group_id, source_asset_ids_json, exported_asset_id,
               kind, projection, pixel_width, pixel_height, matched_feature_count,
               fused_slice_count, elapsed_seconds, alignment_map_path, coverage_map_path,
               display_preview_path, tile_pyramid_dir, created_at
        FROM merged_masters
        ORDER BY created_at DESC
        LIMIT ?1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            Self.logger.error("Failed preparing loadAllMergedMasters: \(String(cString: sqlite3_errmsg(db)), privacy: .public)")
            return []
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(clamping: max(1, limit)))
        let jsonDecoder = JSONDecoder()
        var rows: [MergedMasterRecord] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW {
                if let rec = Self.decodeMergedMasterRow(stmt, decoder: jsonDecoder) {
                    rows.append(rec)
                }
            } else if rc == SQLITE_DONE {
                break
            } else {
                Self.logger.error("Failed stepping loadAllMergedMasters: \(String(cString: sqlite3_errmsg(db)), privacy: .public)")
                break
            }
        }
        return rows
    }

    /// Removes a single `merged_masters` entry by `master_id`.
    public func deleteMergedMaster(masterID: String) throws {
        guard let db else { throw CatalogError.openFailed("Database handle is closed") }
        let sql = "DELETE FROM merged_masters WHERE master_id = ?1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, masterID, -1, transient)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw CatalogError.statementFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    private static func bindOptionalText(
        _ stmt: OpaquePointer,
        index: Int32,
        value: String?,
        transient: sqlite3_destructor_type
    ) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, transient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private static func optionalColumnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: ptr)
    }

    private static func decodeMergedMasterRow(_ stmt: OpaquePointer, decoder: JSONDecoder = JSONDecoder()) -> MergedMasterRecord? {
        guard let masterID = optionalColumnText(stmt, 0),
              let sourceGroupID = optionalColumnText(stmt, 1),
              let idsJSON = optionalColumnText(stmt, 2),
              let kindRaw = optionalColumnText(stmt, 4),
              let kind = GroupKind(rawValue: kindRaw) else {
            return nil
        }
        let ids: [String] = idsJSON.data(using: .utf8)
            .flatMap { try? decoder.decode([String].self, from: $0) } ?? []
        let exportedID = optionalColumnText(stmt, 3)
        let proj = optionalColumnText(stmt, 5).flatMap { PanoramaProjection(rawValue: $0) }
        return MergedMasterRecord(
            masterID: masterID,
            sourceGroupID: sourceGroupID,
            sourceAssetIDs: ids,
            exportedAssetID: exportedID,
            kind: kind,
            projection: proj,
            pixelWidth: Int(sqlite3_column_int(stmt, 6)),
            pixelHeight: Int(sqlite3_column_int(stmt, 7)),
            matchedFeatureCount: Int(sqlite3_column_int(stmt, 8)),
            fusedSliceCount: Int(sqlite3_column_int(stmt, 9)),
            elapsedSeconds: sqlite3_column_double(stmt, 10),
            alignmentMapPath: optionalColumnText(stmt, 11),
            coverageMapPath: optionalColumnText(stmt, 12),
            displayPreviewPath: optionalColumnText(stmt, 13),
            tilePyramidDir: optionalColumnText(stmt, 14),
            createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 15))
        )
    }
}
