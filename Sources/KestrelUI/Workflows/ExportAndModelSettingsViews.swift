import AppKit
import CoreGraphics
import Foundation
import KestrelCore
import os
import SwiftUI

/// Per-window `@MainActor` store sharing opt-in online species verification credentials
/// and model-pack management state between Settings (`WildlifeModelSettingsSection`)
/// and the Info Inspector (`InspectorView`), without `@State` macros.
@MainActor
@Observable
public final class WildlifePreferencesStore {
    private static let store = NSMapTable<KestrelAppState, WildlifePreferencesStore>.weakToStrongObjects()

    /// Returns the shared preferences store associated with `state`.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    ///
    /// Returns:
    ///   A persistent `WildlifePreferencesStore` scoped to the lifetime of `state`.
    public static func shared(for state: KestrelAppState) -> WildlifePreferencesStore {
        if let existing = store.object(forKey: state) {
            return existing
        }
        let created = WildlifePreferencesStore()
        created.hydrateAPIKey(for: state.preferredOnlineVerifier, state: state)
        store.setObject(created, forKey: state)
        return created
    }

    /// API key for opt-in online species verification, synced with macOS Keychain via `SpeciesIDService`.
    public var onlineAPIKey: String = ""
    public var manifestURLString: String = ""
    public var isManagingModelPack: Bool = false
    public var isModelPackPromptPresented: Bool = false
    public var isRemoveModelConfirmPresented: Bool = false
    public var isAdvancedManifestExpanded: Bool = false
    public var lastAttemptedManifestURL: URL?
    public var lastDownloadFailed: Bool = false
    public var hasPendingDownloadCache: Bool = false
    public var downloadProgressFraction: Double = 0.0
    public var modelStatusMessage: String?

    private var lastHydratedProvider: OnlineVerifierKind?
    private var downloadTask: Task<Void, Never>?
    private var downloadOperationID = UUID()

    /// Hydrates `onlineAPIKey` from Keychain for the given online verification provider.
    ///
    /// Args:
    ///   provider: Target `OnlineVerifierKind`.
    ///   state: Shared `KestrelAppState` coordinator.
    public func hydrateAPIKey(for provider: OnlineVerifierKind, state: KestrelAppState) {
        let loaded = state.services.speciesID.loadAPIKey(for: provider) ?? ""
        if onlineAPIKey != loaded {
            onlineAPIKey = loaded
        }
        lastHydratedProvider = provider
    }

    /// Updates `onlineAPIKey` and persists or deletes it in macOS Keychain via `SpeciesIDService`.
    ///
    /// Args:
    ///   newValue: Updated API key string (empty string clears Keychain entry).
    ///   provider: Target `OnlineVerifierKind`.
    ///   state: Shared `KestrelAppState` coordinator.
    public func updateAPIKey(_ newValue: String, for provider: OnlineVerifierKind, state: KestrelAppState) {
        onlineAPIKey = newValue
        lastHydratedProvider = provider
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        try? state.services.speciesID.saveAPIKey(trimmed.isEmpty ? nil : trimmed, for: provider)
    }

    /// Returns the trimmed API key for `state.preferredOnlineVerifier`, hydrating from Keychain if needed.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    ///
    /// Returns:
    ///   The trimmed API key string, or `""` when no key is stored.
    public func resolvedAPIKey(for state: KestrelAppState) -> String {
        let provider = state.preferredOnlineVerifier
        if lastHydratedProvider != provider
            || onlineAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let stored = state.services.speciesID.loadAPIKey(for: provider), !stored.isEmpty {
                onlineAPIKey = stored
            } else if lastHydratedProvider != provider {
                onlineAPIKey = ""
            }
            lastHydratedProvider = provider
        }
        return onlineAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Prompts for a local BioCLIP 2.5 model pack directory and links it in place via `SpeciesIDService`.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    public func promptImportLocalModelPack(state: KestrelAppState) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Link Model Pack"
        panel.message = "Select a local BioCLIP 2.5 Core ML model pack folder to link in place."

        guard panel.runModal() == .OK, let folderURL = panel.url else { return }

        let opID = UUID()
        downloadOperationID = opID
        isManagingModelPack = true
        downloadProgressFraction = 0.25
        modelStatusMessage = nil
        state.modelPackStatus = .installing(stage: "Validating Local Model Pack", progress: 0.25)

        let speciesService = state.services.speciesID
        downloadTask?.cancel()
        downloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let status = try await speciesService.importLocalModelPack(from: folderURL)
                try Task.checkCancellation()
                guard self.downloadOperationID == opID else { return }
                state.modelPackStatus = status
                self.downloadProgressFraction = 1.0
                self.isManagingModelPack = false
                self.downloadTask = nil
                self.modelStatusMessage = "Local model pack linked in place."
            } catch is CancellationError {
                guard self.downloadOperationID == opID else { return }
                self.isManagingModelPack = false
                self.downloadProgressFraction = 0.0
                self.downloadTask = nil
                state.modelPackStatus = await speciesService.modelPackStatus()
            } catch {
                guard self.downloadOperationID == opID else { return }
                state.modelPackStatus = .failed(error.localizedDescription)
                self.isManagingModelPack = false
                self.downloadProgressFraction = 0.0
                self.downloadTask = nil
                self.modelStatusMessage = error.localizedDescription
            }
        }
    }

    /// Downloads the default GitHub-hosted offline BioCLIP 2.5 model pack with live progress updates.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    public func downloadDefaultModelPack(state: KestrelAppState) {
        downloadModelPack(from: KestrelReleaseDefaults.defaultModelPackManifestURL, state: state)
    }

    /// Downloads a BioCLIP 2.5 model pack from the custom HTTPS `manifestURLString` with live progress updates.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    public func downloadModelPackFromManifest(state: KestrelAppState) {
        let trimmed = manifestURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            modelStatusMessage = "Enter a valid HTTPS manifest URL (https://…)."
            return
        }

        downloadModelPack(from: url, state: state)
    }

    /// Downloads and installs a BioCLIP 2.5 model pack from `url`, throttling progress updates
    /// to monotonic `>= 1%` steps so `@MainActor` stays responsive during large downloads.
    ///
    /// Args:
    ///   url: HTTPS manifest URL for the model pack.
    ///   state: Shared `KestrelAppState` coordinator.
    public func downloadModelPack(from url: URL, state: KestrelAppState) {
        let opID = UUID()
        downloadOperationID = opID
        lastAttemptedManifestURL = url
        lastDownloadFailed = false
        isManagingModelPack = true
        downloadProgressFraction = 0.0
        modelStatusMessage = nil
        state.modelPackStatus = .installing(stage: "Downloading Wildlife Model (0%)", progress: 0.0)

        let lastReportedPercent = OSAllocatedUnfairLock(initialState: 0)
        let speciesService = state.services.speciesID
        downloadTask?.cancel()
        downloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let status = try await speciesService.downloadModelPack(from: url) { progress in
                    let clamped = min(1.0, max(0.0, progress))
                    let percent = Int((clamped * 100.0).rounded())
                    let shouldEmit = lastReportedPercent.withLock { last -> Bool in
                        guard percent > last else { return false }
                        last = percent
                        return true
                    }
                    guard shouldEmit else { return }
                    let stage = percent >= 85
                        ? "Installing Wildlife Model (\(percent)%)"
                        : "Downloading Wildlife Model (\(percent)%)"
                    Task { @MainActor [weak self] in
                        guard let self, self.isManagingModelPack, self.downloadOperationID == opID else { return }
                        self.downloadProgressFraction = clamped
                        state.modelPackStatus = .installing(stage: stage, progress: clamped)
                    }
                }
                try Task.checkCancellation()
                guard self.downloadOperationID == opID else { return }
                state.modelPackStatus = status
                self.downloadProgressFraction = 1.0
                self.lastDownloadFailed = false
                self.hasPendingDownloadCache = false
                self.isManagingModelPack = false
                self.downloadTask = nil
                self.modelStatusMessage = "Wildlife model pack ready."
            } catch is CancellationError {
                guard self.downloadOperationID == opID else { return }
                self.isManagingModelPack = false
                self.downloadProgressFraction = 0.0
                self.lastDownloadFailed = false
                self.downloadTask = nil
                state.modelPackStatus = await speciesService.modelPackStatus()
                self.hasPendingDownloadCache = await speciesService.hasPendingDownloadCache()
            } catch {
                guard self.downloadOperationID == opID else { return }
                state.modelPackStatus = .failed(error.localizedDescription)
                self.isManagingModelPack = false
                self.downloadProgressFraction = 0.0
                self.lastDownloadFailed = true
                self.downloadTask = nil
                self.modelStatusMessage = error.localizedDescription
                self.hasPendingDownloadCache = await speciesService.hasPendingDownloadCache()
            }
        }
    }

    /// Retries the most recently attempted model pack manifest URL, falling back to the default release URL.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    public func retryLastModelDownload(state: KestrelAppState) {
        downloadModelPack(
            from: lastAttemptedManifestURL ?? KestrelReleaseDefaults.defaultModelPackManifestURL,
            state: state
        )
    }

    /// Refreshes whether interrupted `.download-cache-*` files exist on disk.
    public func refreshPendingDownloadCache(state: KestrelAppState) {
        let speciesService = state.services.speciesID
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.hasPendingDownloadCache = await speciesService.hasPendingDownloadCache()
        }
    }

    /// Clears interrupted partial download staging files left by a failed or cancelled download.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    public func clearPendingModelDownloadCache(state: KestrelAppState) {
        let speciesService = state.services.speciesID
        Task { @MainActor [weak self] in
            guard let self else { return }
            await speciesService.clearPendingDownloadCache()
            self.downloadProgressFraction = 0.0
            self.lastDownloadFailed = false
            self.hasPendingDownloadCache = false
            self.modelStatusMessage = "Cleared partial download cache."
            if !self.isManagingModelPack {
                state.modelPackStatus = await speciesService.modelPackStatus()
            }
        }
    }

    /// Returns `true` when `path` points to a user-managed downloaded pack under Application Support
    /// (delegating to `KestrelReleaseDefaults.isManagedModelPath(_:)` so UI and backend always agree).
    public func isManagedUserModelPath(_ path: String) -> Bool {
        KestrelReleaseDefaults.isManagedModelPath(path)
    }

    /// Returns `true` when `path` points to a read-only bundled model pack inside `Kestrel.app`
    /// or a system-wide `/Library/Application Support/Kestrel/Models` installation.
    public func isEmbeddedOrSystemModelPath(_ path: String) -> Bool {
        KestrelReleaseDefaults.isEmbeddedOrSystemModelPath(path)
    }

    /// Removes a user-managed downloaded model pack or unlinks an externally linked local folder
    /// via `SpeciesIDService.removeInstalledModelPack()`.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    public func removeOrUnlinkModelPack(state: KestrelAppState) {
        let previousPath: String? = {
            if case let .ready(_, _, storagePath) = state.modelPackStatus {
                return storagePath
            }
            return nil
        }()
        let wasManaged = previousPath.map { isManagedUserModelPath($0) } ?? false

        let speciesService = state.services.speciesID
        isManagingModelPack = true
        modelStatusMessage = nil

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let updated = try await speciesService.removeInstalledModelPack()
                state.modelPackStatus = updated
                self.downloadProgressFraction = 0.0
                self.lastDownloadFailed = false
                self.isManagingModelPack = false
                self.modelStatusMessage = wasManaged
                    ? "Removed downloaded wildlife model pack."
                    : "Unlinked local model folder. Original files were not deleted."
            } catch {
                self.isManagingModelPack = false
                self.modelStatusMessage = error.localizedDescription
            }
        }
    }

    /// Cancels an active model-pack download or import task.
    public func cancelModelPackOperation() {
        downloadTask?.cancel()
        downloadTask = nil
        isManagingModelPack = false
        downloadProgressFraction = 0.0
    }
}

public enum ExportPicksValidationHelper {
    /// Returns counts of full-resolution exportable merged masters vs. compacted preview-only entries
    /// already auto-saved to `"Kestrel Masters"`.
    @MainActor
    public static func mergedMasterCounts(in state: KestrelAppState) -> (exportable: Int, alreadySavedCompacted: Int) {
        var exportable = 0
        var compacted = 0
        for (groupID, result) in state.focusStackResults {
            guard state.group(forID: groupID) != nil else { continue }
            if result.isCompactedForPreview { compacted += 1 } else { exportable += 1 }
        }
        for (groupID, result) in state.panoramaResults {
            guard state.group(forID: groupID) != nil else { continue }
            if result.isCompactedForPreview { compacted += 1 } else { exportable += 1 }
        }
        return (exportable, compacted)
    }
}

/// `@MainActor` observable controller backing `ExportPicksPopoverView` without `@State` macros.
@MainActor
@Observable
final class ExportPicksController {
    private static let store = NSMapTable<KestrelAppState, ExportPicksController>.weakToStrongObjects()

    static func shared(for state: KestrelAppState) -> ExportPicksController {
        if let existing = store.object(forKey: state) {
            return existing
        }
        let created = ExportPicksController()
        store.setObject(created, forKey: state)
        return created
    }

    enum DestinationMode: String, CaseIterable, Identifiable {
        case applePhotos = "Apple Photos Album"
        case localFolder = "Local Folder"

        var id: String { rawValue }
    }

    var destinationMode: DestinationMode = .applePhotos
    var albumName: String = ""
    var selectedFolderURL: URL?
    var syncFavoritesToExistingPhotos: Bool = true
    var isExporting: Bool = false
    var exportProgress: Double = 0.0
    var lastExportResult: ExportResult?
    var exportErrorMessage: String?

    private var exportTask: Task<Void, Never>?

    /// Populates a sensible default album title on first display.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    func seedDefaultAlbumNameIfNeeded(state: KestrelAppState) {
        if albumName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let base = state.windowTitle
            albumName = (base == "Kestrel" || base.isEmpty) ? "Kestrel Favorites" : "\(base) — Favorites"
        }
    }

    /// Presents a native `NSOpenPanel` to pick a local export destination folder.
    func chooseLocalFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Export Folder"
        if panel.runModal() == .OK, let url = panel.url {
            selectedFolderURL = url
            exportErrorMessage = nil
        }
    }

    /// Counts merged Focus Stack and Panorama results split into exportable full-resolution
    /// buffers vs. preview-compacted masters already auto-saved to `"Kestrel Masters"`.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    ///
    /// Returns:
    ///   Tuple `(exportable, alreadySavedInMasters)`.
    func countExportableAndCompactedMasters(from state: KestrelAppState) -> (exportable: Int, alreadySavedInMasters: Int) {
        var exportable = 0
        var alreadySaved = 0

        for (groupID, result) in state.focusStackResults where state.group(forID: groupID) != nil {
            if result.isCompactedForPreview {
                alreadySaved += 1
            } else {
                exportable += 1
            }
        }

        for (groupID, result) in state.panoramaResults where state.group(forID: groupID) != nil {
            if result.isCompactedForPreview {
                alreadySaved += 1
            } else {
                exportable += 1
            }
        }

        return (exportable, alreadySaved)
    }

    /// Builds `MergedMasterExportItem` payloads for all full-resolution (non-compacted) computed
    /// Focus Stacks and Panoramas, skipping preview-compacted buffers already saved in `"Kestrel Masters"`.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    ///
    /// Returns:
    ///   Array of full-resolution merged master items ready for export.
    func collectMergedMasters(from state: KestrelAppState) -> [MergedMasterExportItem] {
        var items: [MergedMasterExportItem] = []

        for (groupID, result) in state.focusStackResults {
            guard !result.isCompactedForPreview, let group = state.group(forID: groupID) else { continue }
            let refAsset = state.asset(forID: group.primaryAssetID)
            let baseName = refAsset.map { ($0.filename as NSString).deletingPathExtension } ?? groupID
            var keywords = ["Kestrel", "Focus Stack"]
            appendSpeciesKeywords(for: group, refAsset: refAsset, state: state, into: &keywords)
            items.append(
                MergedMasterExportItem(
                    title: "\(baseName)_FocusStack",
                    cgImage: result.fusedImage,
                    referenceAsset: refAsset,
                    keywords: keywords,
                    caption: "Merged from \(result.fusedSliceCount) focus slices in Kestrel"
                )
            )
        }

        for (groupID, result) in state.panoramaResults {
            guard !result.isCompactedForPreview, let group = state.group(forID: groupID) else { continue }
            let refAsset = state.asset(forID: group.primaryAssetID)
            let baseName = refAsset.map { ($0.filename as NSString).deletingPathExtension } ?? groupID
            var keywords = ["Kestrel", "Panorama"]
            appendSpeciesKeywords(for: group, refAsset: refAsset, state: state, into: &keywords)
            items.append(
                MergedMasterExportItem(
                    title: "\(baseName)_Panorama",
                    cgImage: result.stitchedImage,
                    referenceAsset: refAsset,
                    keywords: keywords,
                    caption: "Stitched \(result.resolvedProjection.rawValue) panorama in Kestrel"
                )
            )
        }

        return items.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func appendSpeciesKeywords(
        for group: PhotoGroup,
        refAsset: PhotoAsset?,
        state: KestrelAppState,
        into keywords: inout [String]
    ) {
        var seen = Set(keywords)
        let candidateIDs = [refAsset?.id].compactMap { $0 } + group.assetIDs

        for id in candidateIDs {
            if let prediction = state.speciesPredictions[id] {
                let common = prediction.primary.commonName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !common.isEmpty, seen.insert(common).inserted {
                    keywords.append(common)
                }
                let scientific = prediction.primary.scientificName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !scientific.isEmpty, seen.insert(scientific).inserted {
                    keywords.append(scientific)
                }
                return
            }
        }

        if let species = refAsset?.speciesLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
           !species.isEmpty,
           seen.insert(species).inserted {
            keywords.append(species)
        }
    }

    /// Runs `state.services.exporter.export` asynchronously with live progress updates.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    func startExport(state: KestrelAppState) {
        let favoriteAssets = state.assets.filter(\.isFavorite)
        let mergedMasters = collectMergedMasters(from: state)
        guard !favoriteAssets.isEmpty || !mergedMasters.isEmpty else {
            let counts = countExportableAndCompactedMasters(from: state)
            if counts.alreadySavedInMasters > 0 {
                exportErrorMessage = "Merged masters are already saved at full resolution in \"Kestrel Masters\" (skipped here to avoid exporting previews). Mark a photo as a Favorite (♥) to export additional photos."
            } else {
                exportErrorMessage = "Mark at least one photo as a Favorite (♥) or merge a Focus Stack/Panorama first."
            }
            return
        }

        let destination: ExportDestination
        switch destinationMode {
        case .applePhotos:
            let trimmed = albumName.trimmingCharacters(in: .whitespacesAndNewlines)
            destination = .applePhotosAlbum(albumTitle: trimmed.isEmpty ? "Kestrel Favorites" : trimmed)
        case .localFolder:
            guard let folderURL = selectedFolderURL else {
                exportErrorMessage = "Choose a destination folder first."
                return
            }
            destination = .localDirectory(folderURL)
        }

        let request = ExportRequest(
            pickedAssets: favoriteAssets,
            mergedMasters: mergedMasters,
            destination: destination,
            masterFormat: state.preferredExportFormat,
            syncFavoritesToExistingPhotos: syncFavoritesToExistingPhotos
        )

        isExporting = true
        exportProgress = 0.0
        exportErrorMessage = nil
        lastExportResult = nil

        let exporter = state.services.exporter
        exportTask?.cancel()
        exportTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await exporter.export(request) { progress in
                    Task { @MainActor in
                        self.exportProgress = progress
                    }
                }
                try Task.checkCancellation()
                self.isExporting = false
                self.exportProgress = 1.0
                self.lastExportResult = result
                state.showTransientHUD("Exported to \(result.destinationSummary)")
            } catch is CancellationError {
                self.isExporting = false
            } catch {
                self.isExporting = false
                self.exportErrorMessage = error.localizedDescription
            }
        }
    }

    /// Cancels any active export batch.
    ///
    /// Args:
    ///   state: Shared `KestrelAppState` coordinator.
    func cancelExport(state: KestrelAppState) {
        _ = state
        exportTask?.cancel()
        exportTask = nil
        isExporting = false
    }
}

/// Compact Apple-native popover/sheet (`⌘⇧E`) for sending Favorite photos and merged masters
/// to an Apple Photos album or exporting to a local folder.
///
/// Adheres to Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines)
/// with clear batch counts, non-destructive master encoding choices, and live progress feedback.
public struct ExportPicksPopoverView: View {
    @Bindable var state: KestrelAppState
    private let controller: ExportPicksController
    private let onDismiss: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    /// Creates the Send to Photos / Export popover view.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    ///   onDismiss: Optional closure called when the user closes the popover/sheet.
    public init(state: KestrelAppState, onDismiss: (() -> Void)? = nil) {
        self.state = state
        self.controller = ExportPicksController.shared(for: state)
        self.onDismiss = onDismiss
    }

    public var body: some View {
        let favoriteCount = state.favoriteAssetCount
        let masterCounts = controller.countExportableAndCompactedMasters(from: state)
        let masterCount = masterCounts.exportable
        let alreadySavedMasterCount = masterCounts.alreadySavedInMasters
        let totalCount = favoriteCount + masterCount
        let canExport = totalCount > 0
            && !controller.isExporting
            && (controller.destinationMode == .applePhotos || controller.selectedFolderURL != nil)

        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Export Favorites & Merged Masters")
                    .font(.headline)
                Text(summaryLine(
                    favoriteCount: favoriteCount,
                    masterCount: masterCount,
                    alreadySavedMasterCount: alreadySavedMasterCount
                ))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle((totalCount > 0 || alreadySavedMasterCount > 0) ? Color.secondary : Color.orange)
                Text(
                    alreadySavedMasterCount > 0
                        ? "Full-resolution copies of \(alreadySavedMasterCount) compacted merged \(alreadySavedMasterCount == 1 ? "master are" : "masters are") already saved in \"Kestrel Masters\" and skipped here so previews are never exported."
                        : "Focus Stacks & Panoramas also save automatically to \"Kestrel Masters\"."
                )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Destination")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                Picker("Destination", selection: Binding(
                    get: { controller.destinationMode },
                    set: { controller.destinationMode = $0 }
                )) {
                    ForEach(ExportPicksController.DestinationMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)

                if controller.destinationMode == .applePhotos {
                    TextField("Album Name", text: Binding(
                        get: { controller.albumName },
                        set: { controller.albumName = $0 }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Apple Photos album name")
                } else {
                    HStack(spacing: 8) {
                        Text(controller.selectedFolderURL?.path ?? "No folder chosen")
                            .font(.caption)
                            .foregroundStyle(controller.selectedFolderURL == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Button("Choose Folder…") {
                            controller.chooseLocalFolder()
                        }
                        .controlSize(.small)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Master Format")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Picker("Master Format", selection: $state.preferredExportFormat) {
                    ForEach(ExportMasterFormat.allCases) { fmt in
                        Text(fmt.rawValue).tag(fmt)
                    }
                }
                .labelsHidden()
            }

            Toggle(
                "Sync Favorites to existing Apple Photos",
                isOn: Binding(
                    get: { controller.syncFavoritesToExistingPhotos },
                    set: { controller.syncFavoritesToExistingPhotos = $0 }
                )
            )
            .font(.subheadline)

            if controller.isExporting {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: controller.exportProgress)
                        .progressViewStyle(.linear)
                    HStack {
                        Text("Exporting…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int((controller.exportProgress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            } else if let result = controller.lastExportResult {
                Label(
                    "Exported \(result.exportedAssetCount) photos, \(result.exportedMasterCount) masters to \(result.destinationSummary)",
                    systemImage: "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(.green)
            }

            if let error = controller.exportErrorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Divider()

            HStack {
                if controller.isExporting {
                    Button("Cancel") {
                        controller.cancelExport(state: state)
                    }
                    .controlSize(.regular)
                } else {
                    Button("Close") {
                        closePopover()
                    }
                    .keyboardShortcut(.cancelAction)
                }

                Spacer()

                Button("Export") {
                    controller.startExport(state: state)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canExport)
            }
        }
        .padding(16)
        .frame(width: 360)
        .onAppear {
            controller.seedDefaultAlbumNameIfNeeded(state: state)
        }
    }

    private func summaryLine(favoriteCount: Int, masterCount: Int, alreadySavedMasterCount: Int) -> String {
        let photoWord = favoriteCount == 1 ? "Favorite Photo" : "Favorite Photos"
        let masterWord = masterCount == 1 ? "Merged Master" : "Merged Masters"
        var parts: [String] = []
        if masterCount > 0 {
            parts.append("Favorite Photos (\(favoriteCount))")
            parts.append("\(masterCount) \(masterWord)")
        } else {
            parts.append("\(favoriteCount) \(photoWord)")
        }
        if alreadySavedMasterCount > 0 {
            parts.append("\(alreadySavedMasterCount) in Kestrel Masters")
        }
        return parts.joined(separator: " · ")
    }

    private func closePopover() {
        if let onDismiss {
            onDismiss()
        } else {
            dismiss()
        }
    }
}

/// Reusable macOS Settings (`⌘,`) section configuring deletion confirmation and instant
/// Apple Photos deletion staging per Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines).
///
/// Designed to embed directly inside `KestrelSettingsView`'s grouped `Form` without `@State` macros.
public struct TriageDeletionSettingsSection: View {
    @Bindable var state: KestrelAppState

    /// Creates the Triage & Deletion settings section.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    public init(state: KestrelAppState) {
        self.state = state
    }

    public var body: some View {
        Section("Deletion & Trash") {
            Toggle(
                "Stage Apple Photos deletions into a single batch prompt",
                isOn: $state.stageApplePhotosDeletions
            )

            Text("Deletions hide immediately from Kestrel (with ⌘Z / ⌃Z Undo) and batch into one macOS Apple Photos confirmation when you click Trash · Empty… (⇧⌘⌫) or quit.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Toggle(
                "Confirm before moving local files to Trash",
                isOn: $state.confirmLocalTrashWithDialog
            )
        }
    }
}

/// Reusable macOS Settings section for managing offline BioCLIP 2.5 Core ML model packs
/// and opt-in online species verification credentials (ADR-005).
///
/// Designed to embed directly inside `KestrelSettingsView`'s grouped `Form`.
public struct WildlifeModelSettingsSection: View {
    @Bindable var state: KestrelAppState
    private let store: WildlifePreferencesStore

    /// Creates the Wildlife ID & Model Manager settings section.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    public init(state: KestrelAppState) {
        self.state = state
        self.store = WildlifePreferencesStore.shared(for: state)
    }

    public var body: some View {
        Group {
            Section("Offline Wildlife Model Pack (BioCLIP 2.5)") {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Model Status")
                            .font(.subheadline)
                        statusDetailText
                    }
                    Spacer()
                    statusBadge
                    KestrelContextualHelpButton(
                        topic: .wildlifeSpeciesID,
                        state: state,
                        tooltip: "Learn how Offline Neural Engine Wildlife & Plant ID works"
                    )
                }

                if isInstallingModelPack {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: activeInstallProgress)
                            .progressViewStyle(.linear)
                        HStack(spacing: 8) {
                            Text(installingStageCaption)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Text("\(Int((activeInstallProgress * 100.0).rounded()))%")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Button("Cancel") {
                                store.cancelModelPackOperation()
                            }
                            .controlSize(.small)
                        }
                    }
                }

                HStack(spacing: 8) {
                    if isFailedOrRetryableState && !store.isManagingModelPack && !isInstallingModelPack {
                        Button("Retry Download") {
                            store.retryLastModelDownload(state: state)
                        }
                        .buttonStyle(.borderedProminent)

                        Button("Clear Partial Download") {
                            store.clearPendingModelDownloadCache(state: state)
                        }
                    } else if !state.modelPackStatus.isReady {
                        Button("Download Wildlife Model (\(KestrelReleaseDefaults.defaultModelPackSizeLabel))") {
                            store.downloadDefaultModelPack(state: state)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isInstallingModelPack)

                        if store.hasPendingDownloadCache && !store.isManagingModelPack && !isInstallingModelPack {
                            Button("Clear Partial Download") {
                                store.clearPendingModelDownloadCache(state: state)
                            }
                        }
                    } else if case let .ready(_, _, storagePath) = state.modelPackStatus {
                        Button("Reveal in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: storagePath)])
                        }
                    }

                    Button("Link Local Folder…") {
                        store.promptImportLocalModelPack(state: state)
                    }
                    .disabled(isInstallingModelPack)

                    if case let .ready(_, _, storagePath) = state.modelPackStatus {
                        if store.isManagedUserModelPath(storagePath) {
                            Button("Remove Downloaded Model…", role: .destructive) {
                                store.isRemoveModelConfirmPresented = true
                            }
                            .disabled(isInstallingModelPack)
                        } else if !store.isEmbeddedOrSystemModelPath(storagePath) {
                            Button("Unlink Model Folder…") {
                                store.isRemoveModelConfirmPresented = true
                            }
                            .disabled(isInstallingModelPack)
                        }
                    }
                }

                if case let .ready(_, _, storagePath) = state.modelPackStatus,
                   store.isEmbeddedOrSystemModelPath(storagePath) {
                    Text(
                        storagePath.contains(".app/Contents/Resources/ModelPack")
                            ? "Bundled with Kestrel (read-only)."
                            : "Installed system-wide."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Text("Runs 100% offline on the Apple Neural Engine once downloaded. Culling, focus stacking, and panoramas work without it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle(
                    "Automatically identify wildlife when opening shoots",
                    isOn: $state.autoIdentifyWildlifeOnOpen
                )

                DisclosureGroup(
                    "Advanced: Custom Manifest URL",
                    isExpanded: Binding(
                        get: { store.isAdvancedManifestExpanded },
                        set: { store.isAdvancedManifestExpanded = $0 }
                    )
                ) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            TextField("Custom Manifest URL (https://…)", text: Binding(
                                get: { store.manifestURLString },
                                set: { store.manifestURLString = $0 }
                            ))
                            .textFieldStyle(.roundedBorder)
                            .disabled(isInstallingModelPack)

                            Button("Download Custom") {
                                store.downloadModelPackFromManifest(state: state)
                            }
                            .disabled(
                                isInstallingModelPack
                                    || store.manifestURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            )
                        }

                        if state.modelPackStatus.isReady {
                            Button("Check / Re-download Model") {
                                store.downloadDefaultModelPack(state: state)
                            }
                            .controlSize(.small)
                            .disabled(isInstallingModelPack)
                        }
                    }
                    .padding(.top, 4)
                }

                if let note = store.modelStatusMessage {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Opt-In Online Species Verification") {
                Toggle("Enable Online Species Verification", isOn: $state.enableOnlineSpeciesVerification)

                Text("Species identification runs 100% offline by default. Online verification is only invoked when you explicitly click Verify Online in the Inspector.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if state.enableOnlineSpeciesVerification {
                    Picker("Provider", selection: $state.preferredOnlineVerifier) {
                        ForEach(OnlineVerifierKind.allCases) { provider in
                            Text(provider.rawValue).tag(provider)
                        }
                    }

                    Toggle("Include coarse location (~10 km)", isOn: $state.includeCoarseLocationOnline)

                    HStack(spacing: 8) {
                        SecureField("Provider API Key", text: Binding(
                            get: { store.onlineAPIKey },
                            set: { store.updateAPIKey($0, for: state.preferredOnlineVerifier, state: state) }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel("Online verification provider API key")

                        if !store.onlineAPIKey.isEmpty {
                            Button("Clear") {
                                store.updateAPIKey("", for: state.preferredOnlineVerifier, state: state)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            Section("Classification Feedback") {
                HStack(spacing: 10) {
                    Text("Classification Feedback: \(state.savedFeedbackCount) \(state.savedFeedbackCount == 1 ? "report" : "reports") logged")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Export JSON…") {
                        state.promptExportClassificationFeedback()
                    }
                    .controlSize(.small)
                    .disabled(state.savedFeedbackCount == 0)
                }
            }
        }
        .onAppear {
            store.hydrateAPIKey(for: state.preferredOnlineVerifier, state: state)
            store.refreshPendingDownloadCache(state: state)
        }
        .onChange(of: state.preferredOnlineVerifier) { _, newProvider in
            store.hydrateAPIKey(for: newProvider, state: state)
        }
        .onChange(of: state.isBootstrapped) { _, bootstrapped in
            if bootstrapped {
                store.hydrateAPIKey(for: state.preferredOnlineVerifier, state: state)
            }
        }
        .confirmationDialog(
            removeConfirmTitle,
            isPresented: Binding(
                get: { store.isRemoveModelConfirmPresented },
                set: { store.isRemoveModelConfirmPresented = $0 }
            ),
            titleVisibility: .visible
        ) {
            if isCurrentModelManagedUserPath {
                Button("Remove Model", role: .destructive) {
                    store.removeOrUnlinkModelPack(state: state)
                }
            } else {
                Button("Unlink Folder") {
                    store.removeOrUnlinkModelPack(state: state)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(removeConfirmMessage)
        }
    }

    private var isFailedOrRetryableState: Bool {
        if case .failed = state.modelPackStatus { return true }
        return store.lastDownloadFailed
    }

    private var isCurrentModelManagedUserPath: Bool {
        if case let .ready(_, _, storagePath) = state.modelPackStatus {
            return store.isManagedUserModelPath(storagePath)
        }
        return false
    }

    private var removeConfirmTitle: String {
        isCurrentModelManagedUserPath
            ? "Remove Downloaded Wildlife Model?"
            : "Unlink Local Model Folder?"
    }

    private var removeConfirmMessage: String {
        isCurrentModelManagedUserPath
            ? "This deletes the downloaded BioCLIP 2.5 model pack from Application Support to reclaim approximately \(KestrelReleaseDefaults.defaultModelPackSizeLabel) of disk space. You can re-download it anytime."
            : "This disconnects the linked folder from Kestrel. Your original model files on disk will not be deleted."
    }

    private var isInstallingModelPack: Bool {
        if store.isManagingModelPack { return true }
        if case .installing = state.modelPackStatus { return true }
        return false
    }

    private var activeInstallProgress: Double {
        if case let .installing(_, progress) = state.modelPackStatus {
            return min(1.0, max(0.0, progress))
        }
        return min(1.0, max(0.0, store.downloadProgressFraction))
    }

    private var installingStageCaption: String {
        if case let .installing(stage, _) = state.modelPackStatus {
            return stage
        }
        return "Downloading Wildlife Model"
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch state.modelPackStatus {
        case .notInstalled:
            Text("Not Installed")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(.quaternary, in: Capsule())
        case let .installing(_, progress):
            Text("Installing \(Int((progress * 100).rounded()))%")
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.14), in: Capsule())
        case let .ready(_, aneFraction, _):
            Text("Ready · ANE \(Int((aneFraction * 100).rounded()))%")
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.green)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.green.opacity(0.14), in: Capsule())
        case .failed:
            Text("Error")
                .font(.caption.weight(.medium))
                .foregroundStyle(.red)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.red.opacity(0.14), in: Capsule())
        }
    }

    @ViewBuilder
    private var statusDetailText: some View {
        switch state.modelPackStatus {
        case .notInstalled:
            Text("Download the \(KestrelReleaseDefaults.defaultModelPackSizeLabel) BioCLIP 2.5 pack or link a local folder in place.")
                .font(.caption)
                .foregroundStyle(.secondary)
        case let .installing(stage, _):
            Text(stage)
                .font(.caption)
                .foregroundStyle(.secondary)
        case let .ready(version, _, storagePath):
            Text("\(version) · \(storagePath)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        case let .failed(message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(2)
        }
    }
}
