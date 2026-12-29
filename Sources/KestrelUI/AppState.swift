import AppKit
import CoreGraphics
import Foundation
import KestrelCompute
import KestrelCore
import KestrelML
import KestrelPhotos
import Metal
import SwiftUI

public enum SidebarSource: Hashable, Sendable {
    case photosAlbum(PhotosAlbum)
    case localFolder(URL)
}

public enum GroupFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All Groups"
    case bursts = "Bursts"
    case singles = "Singles"
    case picked = "Picked"

    public var id: String { rawValue }
}

@MainActor
@Observable
public final class KestrelAppState {
    public var photosAccess: PhotosAccessState = .notDetermined
    public var photosAlbums: [PhotosAlbum] = []
    public var recentFolders: [URL] = []
    public var activeSource: SidebarSource?

    public var assets: [PhotoAsset] = []
    public var groups: [PhotoGroup] = []
    public var groupFilter: GroupFilter = .all
    public var selectedGroupID: String?
    public var selectedAssetID: String?

    public var thumbnails: [String: CGImage] = [:]
    public var activeTexture: MTLTexture?
    public var activeFallbackImage: CGImage?

    public var isLoadingSource: Bool = false
    public var isDecodingFullImage: Bool = false
    public var statusMessage: String = "Select an Apple Photos album or open a RAW folder."
    public var errorMessage: String?

    // Viewport state
    public var showInspector: Bool = true
    public var zoomScale: Float = 1.0
    public var panOffset: SIMD2<Float> = .zero
    public var exposureEV: Float = 0.0
    public var showFocusPeaking: Bool = false

    public let metalContext: MetalContext?
    private let rawDecoder = AppleRAWDecoder()
    private let textureCache = TextureCache(maxBytes: 768 * 1024 * 1024)
    private let folderScanner = FolderScanner()
    private let grouper = TemporalGrouper()
    private let photosService = PhotosLibraryService()
    private let catalog: SidecarCatalog?

    private var decodeTask: Task<Void, Never>?
    private var thumbnailTasks: [String: Task<Void, Never>] = [:]

    public init() {
        self.metalContext = try? MetalContext()
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dbURL = appSupport.appendingPathComponent("Kestrel/catalog.sqlite")
        self.catalog = try? SidecarCatalog(databaseURL: dbURL)
        self.photosAccess = photosService.currentAccessState()
        if photosAccess.canRead {
            refreshPhotosAlbums()
        }
    }

    public var filteredGroups: [PhotoGroup] {
        switch groupFilter {
        case .all:
            return groups
        case .bursts:
            return groups.filter { $0.kind == .burst }
        case .singles:
            return groups.filter { $0.kind == .single }
        case .picked:
            let pickedSet = Set(assets.filter { $0.pickState == .picked }.map(\.id))
            return groups.filter { $0.assetIDs.contains(where: { pickedSet.contains($0) }) }
        }
    }

    public var selectedAsset: PhotoAsset? {
        guard let id = selectedAssetID else { return nil }
        return assets.first { $0.id == id }
    }

    public var selectedGroup: PhotoGroup? {
        guard let id = selectedGroupID else { return nil }
        return groups.first { $0.id == id }
    }

    public var displayedFilmstripAssets: [PhotoAsset] {
        if let group = selectedGroup {
            let lookup = Dictionary(uniqueKeysWithValues: assets.map { ($0.id, $0) })
            return group.assetIDs.compactMap { lookup[$0] }
        }
        return assets
    }

    // MARK: - Apple Photos Integration

    public func connectPhotosLibrary() async {
        let state = await photosService.requestAccess()
        self.photosAccess = state
        if state.canRead {
            refreshPhotosAlbums()
            if activeSource == nil, let preferred = photosAlbums.first(where: { $0.title == "RAW" }) ?? photosAlbums.first {
                await openPhotosAlbum(preferred)
            }
        } else {
            statusMessage = "Photos Library access denied. Enable Kestrel in System Settings → Privacy & Security → Photos."
        }
    }

    public func refreshPhotosAlbums() {
        do {
            photosAlbums = try photosService.fetchAlbums()
            if photosAlbums.isEmpty {
                statusMessage = "Apple Photos connected (no image albums found)."
            } else {
                statusMessage = "Apple Photos ready (\(photosAlbums.count) albums)."
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func openPhotosAlbum(_ album: PhotosAlbum) async {
        activeSource = .photosAlbum(album)
        isLoadingSource = true
        errorMessage = nil
        statusMessage = "Loading \"\(album.title)\" from Apple Photos…"
        clearCurrentImages()

        do {
            var loaded = try photosService.fetchAssets(inAlbumID: album.id, limit: 250)
            loaded = await mergeCatalogState(into: loaded)
            applyLoadedAssets(loaded, sourceLabel: album.title)
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = "Failed to load album."
        }
        isLoadingSource = false
    }

    // MARK: - Local Folder Staging

    public func promptOpenFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Shoot Folder"
        if panel.runModal() == .OK, let url = panel.url {
            Task { await openFolder(url) }
        }
    }

    public func openFolder(_ url: URL) async {
        if !recentFolders.contains(url) {
            recentFolders.insert(url, at: 0)
        }
        activeSource = .localFolder(url)
        isLoadingSource = true
        errorMessage = nil
        statusMessage = "Scanning \(url.lastPathComponent)…"
        clearCurrentImages()

        do {
            var loaded = try await folderScanner.scan(folderURL: url)
            loaded = await mergeCatalogState(into: loaded)
            applyLoadedAssets(loaded, sourceLabel: url.lastPathComponent)
        } catch {
            errorMessage = error.localizedDescription
            statusMessage = "Folder scan failed."
        }
        isLoadingSource = false
    }

    // MARK: - Selection & Triage

    public func selectGroup(_ group: PhotoGroup?) {
        selectedGroupID = group?.id
        if let targetID = group?.recommendedAssetID ?? group?.assetIDs.first {
            selectAsset(id: targetID)
        }
    }

    public func selectAsset(id: String) {
        guard selectedAssetID != id else { return }
        selectedAssetID = id
        resetViewportTransform()
        loadFullResolution(for: id)
    }

    public func selectAdjacentAsset(offset: Int) {
        let list = displayedFilmstripAssets
        guard !list.isEmpty else { return }
        guard let currentID = selectedAssetID,
              let idx = list.firstIndex(where: { $0.id == currentID }) else {
            selectAsset(id: list[0].id)
            return
        }
        let nextIdx = max(0, min(list.count - 1, idx + offset))
        selectAsset(id: list[nextIdx].id)
    }

    public func setPickState(_ state: PickState, advance: Bool = false) {
        guard let id = selectedAssetID,
              let idx = assets.firstIndex(where: { $0.id == id }) else { return }
        assets[idx].pickState = state
        let asset = assets[idx]
        Task {
            try? await catalog?.saveState(
                assetID: asset.id,
                pickState: state,
                sharpnessScore: asset.sharpnessScore,
                speciesLabel: asset.speciesLabel
            )
        }
        if advance {
            selectAdjacentAsset(offset: 1)
        }
    }

    public func resetViewportTransform() {
        zoomScale = 1.0
        panOffset = .zero
    }

    public func toggleZoom100() {
        if zoomScale > 1.05 {
            resetViewportTransform()
        } else {
            zoomScale = 2.5
            panOffset = .zero
        }
    }

    // MARK: - Thumbnail & Full GPU Decode Pipeline

    public func requestThumbnailIfNeeded(for asset: PhotoAsset) {
        guard thumbnails[asset.id] == nil, thumbnailTasks[asset.id] == nil else { return }
        let decoder = rawDecoder
        let service = photosService
        thumbnailTasks[asset.id] = Task {
            defer { thumbnailTasks[asset.id] = nil }
            do {
                let thumb: CGImage
                switch asset.origin {
                case let .localFile(url):
                    thumb = try await decoder.decodePreview(from: url, maxPixelSize: 320)
                case let .photoLibrary(localID):
                    thumb = try await service.loadThumbnail(localIdentifier: localID, targetSize: CGSize(width: 320, height: 320))
                }
                if !Task.isCancelled {
                    thumbnails[asset.id] = thumb
                }
            } catch {
                // Non-fatal for thumbnail strip; full decode reports errors if selected.
            }
        }
    }

    private func loadFullResolution(for assetID: String) {
        decodeTask?.cancel()
        guard let asset = assets.first(where: { $0.id == assetID }) else { return }

        if let thumb = thumbnails[assetID] {
            activeFallbackImage = thumb
        }

        isDecodingFullImage = true
        errorMessage = nil

        let decoder = rawDecoder
        let service = photosService
        let cache = textureCache
        let context = metalContext

        decodeTask = Task {
            do {
                if context != nil, let cached = cache.texture(for: assetID) {
                    if !Task.isCancelled {
                        activeTexture = cached.texture
                        isDecodingFullImage = false
                    }
                    return
                }

                switch asset.origin {
                case let .localFile(url):
                    if let context {
                        let texture = try await decoder.decodeGPU(from: url, maxDimension: 4096, metalContext: context)
                        cache.insert(texture, for: assetID)
                        if !Task.isCancelled {
                            activeTexture = texture.texture
                            isDecodingFullImage = false
                        }
                    } else {
                        let preview = try await decoder.decodePreview(from: url, maxPixelSize: 2048)
                        if !Task.isCancelled {
                            activeFallbackImage = preview
                            isDecodingFullImage = false
                        }
                    }

                case let .photoLibrary(localID):
                    let payload = try await service.loadOriginalData(localIdentifier: localID)
                    if !Task.isCancelled, let idx = assets.firstIndex(where: { $0.id == assetID }) {
                        assets[idx].metadata = payload.metadata
                    }
                    if let context {
                        let texture = try await decoder.decodeGPU(
                            from: payload.data,
                            isRAW: payload.isRAW,
                            maxDimension: 4096,
                            metalContext: context
                        )
                        cache.insert(texture, for: assetID)
                        if !Task.isCancelled {
                            activeTexture = texture.texture
                            isDecodingFullImage = false
                        }
                    } else {
                        let preview = try await decoder.decodePreview(from: payload.data, maxPixelSize: 2048)
                        if !Task.isCancelled {
                            activeFallbackImage = preview
                            isDecodingFullImage = false
                        }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    errorMessage = error.localizedDescription
                    isDecodingFullImage = false
                }
            }
        }
    }

    private func applyLoadedAssets(_ loaded: [PhotoAsset], sourceLabel: String) {
        self.assets = loaded
        self.groups = grouper.group(assets: loaded)
        let burstCount = groups.filter { $0.kind == .burst }.count
        let rawCount = loaded.filter { $0.metadata.isRAW }.count
        statusMessage = "\(sourceLabel): \(loaded.count) photos (\(rawCount) RAW) in \(groups.count) groups (\(burstCount) bursts)"

        if let firstGroup = groups.first {
            selectedGroupID = firstGroup.id
            if let firstAsset = firstGroup.recommendedAssetID ?? firstGroup.assetIDs.first {
                selectAsset(id: firstAsset)
            }
        }
    }

    private func mergeCatalogState(into loaded: [PhotoAsset]) async -> [PhotoAsset] {
        guard let saved = try? await catalog?.loadAllStates(), !saved.isEmpty else {
            return loaded
        }
        return loaded.map { item in
            var copy = item
            if let state = saved[item.id] {
                copy.pickState = state.pickState
                copy.sharpnessScore = state.sharpness
                copy.speciesLabel = state.species
            }
            return copy
        }
    }

    private func clearCurrentImages() {
        decodeTask?.cancel()
        thumbnailTasks.values.forEach { $0.cancel() }
        thumbnailTasks.removeAll()
        thumbnails.removeAll()
        activeTexture = nil
        activeFallbackImage = nil
        selectedGroupID = nil
        selectedAssetID = nil
    }
}
