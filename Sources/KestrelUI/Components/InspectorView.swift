import AppKit
import CoreGraphics
import KestrelCore
import SwiftUI

/// `@MainActor` observable controller managing wildlife species identification,
/// popover presentation, burst label propagation with Undo/Redo, and opt-in online verification
/// for `InspectorView` without `@State` macros.
@MainActor
@Observable
final class InspectorSpeciesController {
    private static let store = NSMapTable<KestrelAppState, InspectorSpeciesController>.weakToStrongObjects()

    static func shared(for state: KestrelAppState) -> InspectorSpeciesController {
        if let existing = store.object(forKey: state) {
            return existing
        }
        let created = InspectorSpeciesController()
        store.setObject(created, forKey: state)
        return created
    }

    var isSpeciesPopoverPresented: Bool = false
    var isIdentifying: Bool = false
    var isVerifyingOnline: Bool = false
    var speciesStatusNote: String?

    private struct AssetSpeciesSnapshot: Sendable {
        let label: String?
        let family: String?
        let scanned: Bool
        let prediction: SpeciesPrediction?
    }

    private var activeTask: Task<Void, Never>?
    private var activeTaskID: UUID?

    /// Cancels any in-flight species identification or online verification task and resets loading state.
    func cancelActiveTasks() {
        activeTaskID = nil
        activeTask?.cancel()
        activeTask = nil
        isIdentifying = false
        isVerifyingOnline = false
        speciesStatusNote = nil
    }

    private static func resolvedFamilyName(from candidate: SpeciesCandidate?) -> String? {
        guard let candidate, candidate.isWildlife else { return nil }
        if let fam = candidate.familyName, !fam.isEmpty {
            return fam
        }
        if candidate.rank == .family {
            let fam = candidate.scientificName.isEmpty ? candidate.commonName : candidate.scientificName
            return fam.isEmpty ? nil : fam
        }
        return nil
    }

    private func previewCandidates(for asset: PhotoAsset, state: KestrelAppState) -> (highRes: CGImage?, fallback: CGImage?) {
        var candidates: [CGImage] = []
        if state.activeFrameAssetID == asset.id, let frameImg = state.activeFrame?.previewCGImage {
            candidates.append(frameImg)
        }
        if state.selectedAssetID == asset.id, let fallback = state.activeFallbackImage {
            candidates.append(fallback)
        }
        if let thumb = state.thumbnails[asset.id] {
            candidates.append(thumb)
        }
        let largest = candidates.max { max($0.width, $0.height) < max($1.width, $1.height) }
        if let largest, max(largest.width, largest.height) >= 1024 {
            return (largest, largest)
        }
        return (nil, largest)
    }

    /// Runs offline `state.services.speciesID.identifySpecies` for the given asset and persists the label.
    ///
    /// Args:
    ///   asset: Currently inspected `PhotoAsset`.
    ///   state: Shared `KestrelAppState` coordinator.
    func identifySpecies(for asset: PhotoAsset, state: KestrelAppState) {
        activeTask?.cancel()
        let taskID = UUID()
        let gen = state.sourceGeneration
        activeTaskID = taskID
        isIdentifying = true
        speciesStatusNote = nil

        let speciesService = state.services.speciesID
        let photoSource = state.services.photoSource
        let existingPreviews = previewCandidates(for: asset, state: state)

        let neighborAssets: [PhotoAsset]
        if let group = state.selectedGroup, group.assetIDs.contains(asset.id) {
            let lookup = state.assetsByIDSnapshot
            neighborAssets = group.assetIDs.compactMap { $0 == asset.id ? nil : lookup[$0] }
        } else {
            neighborAssets = []
        }

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let preview: CGImage
                if let highRes = existingPreviews.highRes {
                    preview = highRes
                } else {
                    do {
                        preview = try await photoSource.loadThumbnail(for: asset, maxPixelSize: 1280, fastFormat: false)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if let fallback = existingPreviews.fallback {
                            preview = fallback
                        } else {
                            throw error
                        }
                    }
                }
                try Task.checkCancellation()
                guard self.activeTaskID == taskID, state.sourceGeneration == gen else {
                    if self.activeTaskID == taskID { self.isIdentifying = false }
                    return
                }

                let prediction = try await speciesService.identifySpecies(
                    for: asset,
                    preview: preview,
                    neighborAssets: neighborAssets
                )
                try Task.checkCancellation()
                guard self.activeTaskID == taskID, state.sourceGeneration == gen else {
                    if self.activeTaskID == taskID { self.isIdentifying = false }
                    return
                }

                if prediction.primary.isWildlife {
                    self.applySpeciesChange(
                        toAssetIDs: [asset.id],
                        label: prediction.primary.commonName,
                        family: Self.resolvedFamilyName(from: prediction.primary),
                        scanned: true,
                        prediction: prediction,
                        actionName: "Identify Species",
                        hudMessage: prediction.primary.commonName,
                        state: state
                    )
                } else {
                    self.speciesStatusNote = prediction.diagnosticNote ?? "No wildlife subject detected."
                    self.applySpeciesChange(
                        toAssetIDs: [asset.id],
                        label: nil,
                        family: nil,
                        scanned: true,
                        prediction: nil,
                        actionName: "Identify Species",
                        hudMessage: "No Wildlife Detected",
                        state: state
                    )
                }
                if self.activeTaskID == taskID {
                    self.isIdentifying = false
                    self.activeTaskID = nil
                }
            } catch is CancellationError {
                if self.activeTaskID == taskID {
                    self.isIdentifying = false
                    self.activeTaskID = nil
                }
            } catch {
                if self.activeTaskID == taskID {
                    self.isIdentifying = false
                    self.activeTaskID = nil
                    if state.sourceGeneration == gen {
                        self.speciesStatusNote = error.localizedDescription
                    }
                }
            }
        }
    }

    /// Runs offline wildlife identification on `keyAsset` and applies the resulting species & family
    /// across all member frames of `group` with Undo/Redo and `SidecarCatalog` persistence.
    ///
    /// Args:
    ///   group: Target `PhotoGroup` to classify.
    ///   keyAsset: Primary `PhotoAsset` keyframe representing `group`.
    ///   state: Shared `KestrelAppState` coordinator.
    func identifySpeciesForGroup(
        group: PhotoGroup,
        keyAsset: PhotoAsset,
        state: KestrelAppState
    ) {
        activeTask?.cancel()
        let taskID = UUID()
        let gen = state.sourceGeneration
        activeTaskID = taskID
        isIdentifying = true
        speciesStatusNote = nil

        let speciesService = state.services.speciesID
        let photoSource = state.services.photoSource
        let existingPreviews = previewCandidates(for: keyAsset, state: state)
        let lookup = state.assetsByIDSnapshot
        let neighborAssets = group.assetIDs.compactMap { $0 == keyAsset.id ? nil : lookup[$0] }
        let targetIDs = group.assetIDs

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let preview: CGImage
                if let highRes = existingPreviews.highRes {
                    preview = highRes
                } else {
                    do {
                        preview = try await photoSource.loadThumbnail(for: keyAsset, maxPixelSize: 1024, fastFormat: false)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if let fallback = existingPreviews.fallback {
                            preview = fallback
                        } else {
                            throw error
                        }
                    }
                }
                try Task.checkCancellation()
                guard self.activeTaskID == taskID, state.sourceGeneration == gen else {
                    if self.activeTaskID == taskID { self.isIdentifying = false }
                    return
                }

                let prediction = try await speciesService.identifySpecies(
                    for: keyAsset,
                    preview: preview,
                    neighborAssets: neighborAssets
                )
                try Task.checkCancellation()
                guard self.activeTaskID == taskID, state.sourceGeneration == gen else {
                    if self.activeTaskID == taskID { self.isIdentifying = false }
                    return
                }

                if prediction.primary.isWildlife {
                    self.applySpeciesChange(
                        toAssetIDs: targetIDs,
                        label: prediction.primary.commonName,
                        family: Self.resolvedFamilyName(from: prediction.primary),
                        scanned: true,
                        prediction: prediction,
                        actionName: "Identify Wildlife",
                        hudMessage: prediction.primary.commonName,
                        state: state
                    )
                } else {
                    self.applySpeciesChange(
                        toAssetIDs: targetIDs,
                        label: nil,
                        family: nil,
                        scanned: true,
                        prediction: nil,
                        actionName: "Identify Wildlife",
                        hudMessage: "No Wildlife Detected",
                        state: state
                    )
                }
                if self.activeTaskID == taskID {
                    self.isIdentifying = false
                    self.activeTaskID = nil
                }
            } catch is CancellationError {
                if self.activeTaskID == taskID {
                    self.isIdentifying = false
                    self.activeTaskID = nil
                }
            } catch {
                if self.activeTaskID == taskID {
                    self.isIdentifying = false
                    self.activeTaskID = nil
                    if state.sourceGeneration == gen {
                        self.speciesStatusNote = error.localizedDescription
                    }
                }
            }
        }
    }

    /// Promotes an alternative taxon candidate to be the primary identification for `asset`.
    ///
    /// Args:
    ///   candidate: Chosen `SpeciesCandidate` from `prediction.alternatives`.
    ///   currentPrediction: Existing `SpeciesPrediction`.
    ///   asset: Target `PhotoAsset`.
    ///   state: Shared `KestrelAppState` coordinator.
    func selectAlternative(
        _ candidate: SpeciesCandidate,
        from currentPrediction: SpeciesPrediction,
        for asset: PhotoAsset,
        state: KestrelAppState
    ) {
        var remaining = currentPrediction.alternatives.filter { $0.id != candidate.id }
        remaining.insert(currentPrediction.primary, at: 0)

        let updatedPrediction = SpeciesPrediction(
            primary: candidate,
            alternatives: remaining,
            hasOverconfidenceWarning: false,
            isOutOfRangeOrCaptiveWarning: currentPrediction.isOutOfRangeOrCaptiveWarning,
            diagnosticNote: "Selected manually from top candidates.",
            isOnlineVerified: currentPrediction.isOnlineVerified
        )

        applySpeciesChange(
            toAssetIDs: [asset.id],
            label: candidate.isWildlife ? candidate.commonName : nil,
            family: Self.resolvedFamilyName(from: candidate),
            scanned: true,
            prediction: candidate.isWildlife ? updatedPrediction : nil,
            actionName: "Set Species to \(candidate.commonName)",
            hudMessage: candidate.commonName,
            state: state
        )
    }

    /// Propagates the current species label, family, and prediction across every photo in the active burst/group,
    /// registering full Undo/Redo and persisting to `SidecarCatalog`.
    ///
    /// Args:
    ///   asset: Currently inspected `PhotoAsset`.
    ///   state: Shared `KestrelAppState` coordinator.
    func applySpeciesToWholeBurst(from asset: PhotoAsset, state: KestrelAppState) {
        guard let group = state.selectedGroup, !group.assetIDs.isEmpty else { return }
        let prediction = state.speciesPredictions[asset.id]
        guard let label = prediction?.primary.commonName ?? asset.speciesLabel else { return }
        let family = Self.resolvedFamilyName(from: prediction?.primary) ?? asset.speciesFamily

        applySpeciesChange(
            toAssetIDs: group.assetIDs,
            label: label,
            family: family,
            scanned: true,
            prediction: prediction,
            actionName: "Apply Species to Burst",
            hudMessage: "Applied \(label) to \(group.count) Photos",
            state: state
        )
        isSpeciesPopoverPresented = false
        state.refreshModalPopoverState()
    }

    /// Invokes opt-in online species verification via `state.services.speciesID.verifyOnline`.
    ///
    /// Args:
    ///   asset: Target `PhotoAsset`.
    ///   prediction: Offline `SpeciesPrediction` to ground online verification.
    ///   state: Shared `KestrelAppState` coordinator.
    func verifyOnline(asset: PhotoAsset, prediction: SpeciesPrediction, state: KestrelAppState) {
        guard state.enableOnlineSpeciesVerification else { return }
        let apiKey = WildlifePreferencesStore.shared(for: state).resolvedAPIKey(for: state)
        guard !apiKey.isEmpty else {
            speciesStatusNote = "Add an API key in Settings (⌘,) before verifying online."
            return
        }

        activeTask?.cancel()
        let taskID = UUID()
        let gen = state.sourceGeneration
        activeTaskID = taskID
        isVerifyingOnline = true
        speciesStatusNote = nil

        let speciesService = state.services.speciesID
        let photoSource = state.services.photoSource
        let provider = state.preferredOnlineVerifier
        let includeLocation = state.includeCoarseLocationOnline
        let existingPreviews = previewCandidates(for: asset, state: state)

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let crop: CGImage
                if let highRes = existingPreviews.highRes {
                    crop = highRes
                } else {
                    do {
                        crop = try await photoSource.loadThumbnail(for: asset, maxPixelSize: 1280, fastFormat: false)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if let fallback = existingPreviews.fallback {
                            crop = fallback
                        } else {
                            throw error
                        }
                    }
                }
                try Task.checkCancellation()
                guard self.activeTaskID == taskID, state.sourceGeneration == gen else {
                    if self.activeTaskID == taskID { self.isVerifyingOnline = false }
                    return
                }

                let verified = try await speciesService.verifyOnline(
                    asset: asset,
                    crop: crop,
                    offlinePrediction: prediction,
                    provider: provider,
                    apiKey: apiKey,
                    includeCoarseLocation: includeLocation
                )
                try Task.checkCancellation()
                guard self.activeTaskID == taskID, state.sourceGeneration == gen else {
                    if self.activeTaskID == taskID { self.isVerifyingOnline = false }
                    return
                }

                self.applySpeciesChange(
                    toAssetIDs: [asset.id],
                    label: verified.primary.isWildlife ? verified.primary.commonName : nil,
                    family: Self.resolvedFamilyName(from: verified.primary),
                    scanned: true,
                    prediction: verified.primary.isWildlife ? verified : nil,
                    actionName: "Verify Species Online",
                    hudMessage: "Verified: \(verified.primary.commonName)",
                    state: state
                )
                if self.activeTaskID == taskID {
                    self.isVerifyingOnline = false
                    self.activeTaskID = nil
                }
            } catch is CancellationError {
                if self.activeTaskID == taskID {
                    self.isVerifyingOnline = false
                    self.activeTaskID = nil
                }
            } catch {
                if self.activeTaskID == taskID {
                    self.isVerifyingOnline = false
                    self.activeTaskID = nil
                    if state.sourceGeneration == gen {
                        self.speciesStatusNote = error.localizedDescription
                    }
                }
            }
        }
    }

    private func applySpeciesChange(
        toAssetIDs assetIDs: [String],
        label: String?,
        family: String?,
        scanned: Bool,
        prediction: SpeciesPrediction?,
        actionName: String,
        hudMessage: String,
        state: KestrelAppState
    ) {
        var previousSnapshots: [String: AssetSpeciesSnapshot] = [:]
        var nextSnapshots: [String: AssetSpeciesSnapshot] = [:]
        for id in assetIDs {
            let existing = state.asset(forID: id)
            previousSnapshots[id] = AssetSpeciesSnapshot(
                label: existing?.speciesLabel,
                family: existing?.speciesFamily,
                scanned: existing?.wildlifeScanCompleted ?? false,
                prediction: state.speciesPredictions[id]
            )
            nextSnapshots[id] = AssetSpeciesSnapshot(
                label: label,
                family: family,
                scanned: scanned,
                prediction: prediction
            )
        }

        commitSpeciesSnapshots(
            next: nextSnapshots,
            previous: previousSnapshots,
            actionName: actionName,
            hudMessage: hudMessage,
            state: state
        )
    }

    private func commitSpeciesSnapshots(
        next: [String: AssetSpeciesSnapshot],
        previous: [String: AssetSpeciesSnapshot],
        actionName: String,
        hudMessage: String,
        state: KestrelAppState
    ) {
        var batchWrites: [CatalogBatchWrite] = []
        batchWrites.reserveCapacity(next.count)

        state.mutateAssetsInPlace(ids: Array(next.keys), invalidatesFilters: true) { asset in
            guard let snap = next[asset.id] else { return }
            asset.speciesLabel = snap.label
            asset.speciesFamily = snap.family
            asset.wildlifeScanCompleted = snap.scanned
            batchWrites.append(
                CatalogBatchWrite(
                    assetID: asset.id,
                    pickState: asset.pickState,
                    speciesUpdate: .set(snap.label),
                    familyUpdate: .set(snap.family),
                    wildlifeScannedUpdate: .set(snap.scanned)
                )
            )
        }

        var predictionUpdates: [String: SpeciesPrediction?] = [:]
        predictionUpdates.reserveCapacity(next.count)
        for (id, snap) in next {
            predictionUpdates[id] = snap.prediction
        }
        state.applySpeciesPredictionUpdates(predictionUpdates)

        state.showTransientHUD(hudMessage)
        persistSpeciesUpdates(batchWrites, state: state)

        state.undoManager.setActionName(actionName)
        state.undoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                target.commitSpeciesSnapshots(
                    next: previous,
                    previous: next,
                    actionName: actionName,
                    hudMessage: "Undid \(actionName)",
                    state: state
                )
            }
        }
    }

    private func persistSpeciesUpdates(
        _ writes: [CatalogBatchWrite],
        state: KestrelAppState
    ) {
        guard !writes.isEmpty else { return }

        Task { [weak self] in
            guard let self else { return }
            do {
                let catalog = try await state.resolveCatalog()
                try await catalog.saveStatesBatch(writes)
            } catch {
                self.speciesStatusNote = "Failed to save species label: \(error.localizedDescription)"
            }
        }
    }
}

/// Compact Apple Photos–inspired Info & Triage Inspector (`I` / `⌥⌘I`).
///
/// Features a calm Wildlife Species header at the top (with interactive candidate popover,
/// burst propagation with Undo, iNaturalist reference links, and strict opt-in online verification),
/// paired with a clean file/date header, optical summary strip, triage flag control, and EV slider
/// per Apple's Human Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines).
public struct InspectorView: View {
    @Bindable var state: KestrelAppState
    private let speciesController: InspectorSpeciesController

    /// Creates the contextual Info Inspector view bound to `KestrelAppState`.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    public init(state: KestrelAppState) {
        self.state = state
        self.speciesController = InspectorSpeciesController.shared(for: state)
    }

    public var body: some View {
        ScrollView {
            if let asset = state.selectedAsset {
                VStack(alignment: .leading, spacing: 18) {
                    wildlifeSpeciesSection(for: asset)
                    Divider()
                    headerCard(for: asset)
                    Divider()
                    triageSection(for: asset)
                    opticsCard(for: asset)
                    exposureSection
                    if let lat = asset.metadata.latitude, let lon = asset.metadata.longitude {
                        locationCard(asset: asset, latitude: lat, longitude: lon)
                    }
                }
                .padding(16)
            } else {
                ContentUnavailableView(
                    "No Photo Selected",
                    systemImage: "photo",
                    description: Text("Select a photo to view camera settings and metadata.")
                )
                .padding(.top, 48)
            }
        }
    }

    // MARK: - Quiet Wildlife Species Header & Popover

    @ViewBuilder
    private func wildlifeSpeciesSection(for asset: PhotoAsset) -> some View {
        let prediction = state.speciesPredictions[asset.id]
        let commonName = prediction?.primary.commonName ?? asset.speciesLabel

        VStack(alignment: .leading, spacing: 6) {
            if let commonName, !commonName.isEmpty {
                let hasCaution = (prediction?.isOutOfRangeOrCaptiveWarning == true)
                    || (prediction?.hasOverconfidenceWarning == true)
                    || (prediction?.diagnosticNote != nil && prediction?.isOnlineVerified == false)

                Button {
                    speciesController.isSpeciesPopoverPresented.toggle()
                    state.refreshModalPopoverState()
                } label: {
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(commonName)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)

                                if prediction?.isOnlineVerified == true {
                                    Image(systemName: "checkmark.seal.fill")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                        .help("Verified online")
                                } else if hasCaution {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption2)
                                        .foregroundStyle(
                                            prediction?.isOutOfRangeOrCaptiveWarning == true ? .orange : .secondary
                                        )
                                        .help(
                                            prediction?.isOutOfRangeOrCaptiveWarning == true
                                                ? "Out-of-range or captive warning"
                                                : "Offline model caution — click to inspect candidates"
                                        )
                                }
                            }

                            let scientific = prediction?.primary.scientificName
                            let familyName = prediction?.primary.familyName ?? asset.speciesFamily
                            if let scientific, !scientific.isEmpty, let familyName, !familyName.isEmpty {
                                HStack(spacing: 4) {
                                    Text(scientific)
                                        .italic()
                                    Text("· Family: \(familyName)")
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            } else if let scientific, !scientific.isEmpty {
                                Text(scientific)
                                    .font(.caption)
                                    .italic()
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } else if let familyName, !familyName.isEmpty {
                                Text("Family: \(familyName)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }

                            if let primary = prediction?.primary {
                                Text(speciesCaption(for: primary, verified: prediction?.isOnlineVerified == true))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer(minLength: 4)

                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .popover(
                    isPresented: Binding(
                        get: { speciesController.isSpeciesPopoverPresented },
                        set: { newValue in
                            speciesController.isSpeciesPopoverPresented = newValue
                            state.refreshModalPopoverState()
                        }
                    ),
                    arrowEdge: .leading
                ) {
                    speciesPopoverContent(for: asset, commonName: commonName, prediction: prediction)
                }
                .accessibilityLabel("Wildlife species: \(commonName)")
                .accessibilityHint("Opens species candidates and burst options")
            } else {
                HStack(spacing: 8) {
                    Button {
                        speciesController.identifySpecies(for: asset, state: state)
                    } label: {
                        HStack(spacing: 6) {
                            if speciesController.isIdentifying {
                                ProgressView().controlSize(.small)
                                Text("Identifying…")
                            } else {
                                Image(systemName: "bird")
                                Text("Identify Species")
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .disabled(speciesController.isIdentifying)
                    .accessibilityLabel("Identify wildlife species offline")
                }
            }

            if let note = speciesController.speciesStatusNote {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }

    private func speciesPopoverContent(
        for asset: PhotoAsset,
        commonName: String,
        prediction: SpeciesPrediction?
    ) -> some View {
        let topAlternatives = Array((prediction?.alternatives ?? []).prefix(3))
        let burstCount = state.selectedGroup?.count ?? 1

        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(commonName)
                        .font(.headline)
                    if prediction?.isOnlineVerified == true {
                        Label("Verified", systemImage: "checkmark.seal.fill")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.green)
                    }
                }
                if let primary = prediction?.primary {
                    if let familyName = primary.familyName ?? asset.speciesFamily, !familyName.isEmpty {
                        HStack(spacing: 4) {
                            if !primary.scientificName.isEmpty {
                                Text(primary.scientificName)
                                    .italic()
                                Text("· Family: \(familyName)")
                            } else {
                                Text("Family: \(familyName)")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else if !primary.scientificName.isEmpty {
                        Text(primary.scientificName)
                            .font(.caption)
                            .italic()
                            .foregroundStyle(.secondary)
                    }
                    Text(speciesCaption(for: primary, verified: prediction?.isOnlineVerified == true))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else if let familyName = asset.speciesFamily, !familyName.isEmpty {
                    Text("Family: \(familyName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let prediction {
                if prediction.isOutOfRangeOrCaptiveWarning {
                    Label("Species appears out of expected regional range or may be captive.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if let note = prediction.diagnosticNote, !note.isEmpty {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if prediction.hasOverconfidenceWarning {
                    Label("Offline model confidence can be optimistic; check top alternatives.", systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let prediction, !topAlternatives.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Top Alternatives")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    ForEach(topAlternatives) { candidate in
                        Button {
                            speciesController.selectAlternative(
                                candidate,
                                from: prediction,
                                for: asset,
                                state: state
                            )
                        } label: {
                            HStack(alignment: .firstTextBaseline) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(candidate.commonName)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                    Text(candidate.scientificName)
                                        .font(.caption2)
                                        .italic()
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text("\(Int((candidate.confidence * 100).rounded()))%")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 3)
                            .padding(.horizontal, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                if burstCount > 1 {
                    Button {
                        speciesController.applySpeciesToWholeBurst(from: asset, state: state)
                    } label: {
                        Label("Apply to Whole Burst (\(burstCount))", systemImage: "square.stack.3d.down.right")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                HStack(spacing: 10) {
                    if let refURL = prediction?.primary.iNaturalistReferenceURL {
                        Link(destination: refURL) {
                            Label("iNaturalist", systemImage: "arrow.up.right.square")
                                .font(.caption)
                        }
                    }

                    Spacer()

                    if state.enableOnlineSpeciesVerification, let prediction {
                        Button {
                            speciesController.verifyOnline(asset: asset, prediction: prediction, state: state)
                        } label: {
                            if speciesController.isVerifyingOnline {
                                HStack(spacing: 4) {
                                    ProgressView().controlSize(.mini)
                                    Text("Verifying…")
                                        .font(.caption)
                                }
                            } else {
                                Text("Verify Online…")
                                    .font(.caption)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(speciesController.isVerifyingOnline)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 280)
    }

    private func speciesCaption(for candidate: SpeciesCandidate, verified: Bool) -> String {
        let rankTitle = candidate.rank.rawValue.capitalized
        let pct = Int((candidate.confidence * 100).rounded())
        var parts = ["\(rankTitle) · \(pct)%"]
        if let obs = candidate.localObservationCount, obs > 0 {
            parts.append("\(obs) local obs.")
        }
        if verified {
            parts.append("Online Verified")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Core Apple Photos–Style Metadata Sections

    private func headerCard(for asset: PhotoAsset) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(asset.filename)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if asset.metadata.isRAW {
                    Text("RAW")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
            }

            if let date = asset.metadata.captureDate {
                Text(date.formatted(date: .abbreviated, time: .standard))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let dims = asset.metadata.formattedDimensions {
                Text(dims)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let group = state.selectedGroup, group.recommendedAssetID == asset.id, group.count > 1 {
                Label("Sharpest in burst", systemImage: "crown.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                    .padding(.top, 2)
            }
        }
    }

    private func triageSection(for asset: PhotoAsset) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Flag")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)

            Picker("Flag", selection: Binding(
                get: { asset.pickState },
                set: { state.setPickState($0) }
            )) {
                Text("Pick").tag(PickState.picked)
                Text("None").tag(PickState.undecided)
                Text("Reject").tag(PickState.rejected)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .accessibilityLabel("Photo triage flag")
        }
    }

    private func opticsCard(for asset: PhotoAsset) -> some View {
        let cameraLine = [asset.metadata.cameraMake, asset.metadata.cameraModel]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let exposureStrip = [
            asset.metadata.formattedFocalLength,
            asset.metadata.formattedAperture,
            asset.metadata.formattedShutter,
            asset.metadata.iso.map { "ISO \($0)" }
        ].compactMap { $0 }.joined(separator: " · ")

        return Group {
            if !cameraLine.isEmpty || asset.metadata.lensModel != nil || !exposureStrip.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if !cameraLine.isEmpty {
                        Text(cameraLine)
                            .font(.subheadline.weight(.medium))
                    }
                    if let lens = asset.metadata.lensModel, !lens.isEmpty {
                        Text(lens)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if !exposureStrip.isEmpty {
                        Text(exposureStrip)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.primary)
                            .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(11)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private var exposureSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Exposure Preview")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .help("Double-click to reset EV to 0.0")
                    .onTapGesture(count: 2) {
                        state.exposureEV = 0
                    }
                Spacer()
                Text(String(format: "%+.1f EV", state.exposureEV))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(abs(state.exposureEV) > 0.01 ? .primary : .secondary)
                    .onTapGesture(count: 2) {
                        state.exposureEV = 0
                    }
            }
            Slider(value: $state.exposureEV, in: -2.0...2.0, step: 0.1)
                .accessibilityLabel("Exposure preview offset")
        }
    }

    private func locationCard(asset: PhotoAsset, latitude: Double, longitude: Double) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Location")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(String(format: "%.4f, %.4f", latitude, longitude))
                .font(.caption.monospacedDigit())
            if asset.metadata.hasLikelyStaleGPSFix {
                Label("GPS timestamp differs from capture time by >24h", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
    }
}
