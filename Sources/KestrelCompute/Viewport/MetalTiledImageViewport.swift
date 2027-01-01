import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import KestrelCore
import Metal
import MetalKit
import QuartzCore
import SwiftUI
import simd

/// 120 Hz Display P3 tiled `MTKView` viewport for deep-zoom ultra-wide panoramas and single-image
/// GPU inspection.
///
/// Streams disk-backed `PanoramaTilePyramidManifest` JPEG tiles into a bounded `128 MB` LRU
/// `MTLTexture` cache over an always-resident fallback preview layer so pan and zoom stay locked
/// at 120 Hz with zero black gaps and true `1:1` native resolution, following Apple's Human
/// Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines).
public struct MetalTiledImageViewport: NSViewRepresentable {
    public let metalContext: MetalContext
    public let pyramidDirectory: URL?
    public let manifest: PanoramaTilePyramidManifest?
    public let fallbackImage: CGImage?
    @Binding public var zoomScale: Float
    @Binding public var panOffset: SIMD2<Float>
    @Binding public var drawableSize: CGSize
    public let exposureEV: Float
    public let focusPeaking: Bool
    public let accessibilityDescription: String
    public let onDoubleClick: () -> Void

    /// Creates a 120 Hz Display P3 tiled Metal viewport.
    ///
    /// Args:
    ///   metalContext: Shared Apple Silicon `MetalContext` supplying device, command queue, and pipeline.
    ///   pyramidDirectory: Root directory containing `manifest.json` and `tiles/L<level>/<col>_<row>.jpg`,
    ///     or `nil` to render `fallbackImage` alone on the same 120 Hz GPU pipeline.
    ///   manifest: Parsed `PanoramaTilePyramidManifest` matching `pyramidDirectory`, or `nil` for single-image mode.
    ///   fallbackImage: CoreAnimation-safe base preview `CGImage` drawn underneath streaming tiles.
    ///   zoomScale: Two-way binding controlling viewport magnification (`1.0` = Aspect-Fit).
    ///   panOffset: Two-way binding controlling normalized `[-maxPan, maxPan]` NDC pan offset.
    ///   drawableSize: Two-way binding reporting physical backing-pixel dimensions of the `MTKView`.
    ///   exposureEV: Linear exposure adjustment in stops (`EV`).
    ///   focusPeaking: Whether to render the cyan mip-aware Sobel focus-peaking overlay.
    ///   accessibilityDescription: VoiceOver summary describing the active panorama or diagnostic map.
    ///   onDoubleClick: Optional callback notified when the user double-clicks the canvas (`Fit <-> 1:1`).
    public init(
        metalContext: MetalContext,
        pyramidDirectory: URL?,
        manifest: PanoramaTilePyramidManifest?,
        fallbackImage: CGImage?,
        zoomScale: Binding<Float>,
        panOffset: Binding<SIMD2<Float>>,
        drawableSize: Binding<CGSize>,
        exposureEV: Float,
        focusPeaking: Bool,
        accessibilityDescription: String,
        onDoubleClick: @escaping () -> Void
    ) {
        self.metalContext = metalContext
        self.pyramidDirectory = pyramidDirectory
        self.manifest = manifest
        self.fallbackImage = fallbackImage
        self._zoomScale = zoomScale
        self._panOffset = panOffset
        self._drawableSize = drawableSize
        self.exposureEV = exposureEV
        self.focusPeaking = focusPeaking
        self.accessibilityDescription = accessibilityDescription
        self.onDoubleClick = onDoubleClick
    }

    /// Creates the `MTKViewDelegate` coordinator managing zero-lag gestures, LRU caching, and tile streaming.
    public func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    /// Creates and configures the interactive 120 Hz Display P3 `MTKView`.
    public func makeNSView(context: Context) -> InteractiveTiledMTKView {
        let view = InteractiveTiledMTKView(frame: .zero, device: metalContext.device)
        view.colorPixelFormat = .rgba16Float
        view.colorspace = metalContext.displayP3ColorSpace
        view.framebufferOnly = true
        view.autoResizeDrawable = false
        view.clearColor = MTLClearColor(red: 0.118, green: 0.118, blue: 0.125, alpha: 1.0)
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.preferredFramesPerSecond = 120
        (view.layer as? CAMetalLayer)?.presentsWithTransaction = false
        view.delegate = context.coordinator
        view.coordinator = context.coordinator
        context.coordinator.currentView = view
        context.coordinator.applyParentConfiguration(self, view: view, forceInitialSync: true)
        view.setAccessibilityRole(.image)
        view.setAccessibilityLabel(accessibilityDescription)
        return view
    }

    /// Updates SwiftUI configuration while preserving uninterrupted 120 Hz gesture zoom and pan state.
    public func updateNSView(_ nsView: InteractiveTiledMTKView, context: Context) {
        context.coordinator.currentView = nsView
        context.coordinator.applyParentConfiguration(self, view: nsView, forceInitialSync: false)
        nsView.setAccessibilityLabel(accessibilityDescription)
        nsView.needsDisplay = true
    }

    /// Releases cached GPU tiles and cancels all pending background decode tasks when unmounted.
    public static func dismantleNSView(_ nsView: InteractiveTiledMTKView, coordinator: Coordinator) {
        nsView.delegate = nil
        nsView.coordinator = nil
        coordinator.tearDown()
    }

    /// Custom `MTKView` subclass implementing cursor-anchored exponential zoom, 120 Hz trackpad
    /// panning with inertial momentum, drag panning, and double-click `1:1` native resolution toggle.
    public final class InteractiveTiledMTKView: BaseInteractiveMTKView {
        weak var coordinator: Coordinator? {
            didSet { interactiveCoordinator = coordinator }
        }
    }

    /// `@MainActor` `MTKViewDelegate` owning authoritative gesture state, the bounded `128 MB` LRU
    /// tile cache, and the concurrent background JPEG tile decoder.
    @MainActor
    public final class Coordinator: NSObject, MTKViewDelegate, InteractiveViewportCoordinator {
        private struct TileKey: Hashable, Sendable {
            let level: Int
            let col: Int
            let row: Int
        }

        private struct CachedTile {
            let texture: MTLTexture
            let byteSize: Int
            var lastUsedTick: UInt64
        }

        private struct TileDrawEntry {
            let key: TileKey
            let texture: MTLTexture
            let tileScale: SIMD2<Float>
            let tileCenter: SIMD2<Float>
        }

        private struct PendingBindingSync {
            let generation: UInt64
            let zoom: Float
            let pan: SIMD2<Float>
        }

        private static let maxCacheBytes: Int = 128 * 1_024 * 1_024
        private static let maxConcurrentDecodes: Int = 4
        private static let bindingSyncIntervalSeconds: CFAbsoluteTime = 0.08
        private static let externalBindingEpsilon: Float = 0.002
        private nonisolated static var uncachedSourceOptions: CFDictionary {
            [kCGImageSourceShouldCache: false] as CFDictionary
        }

        var parent: MetalTiledImageViewport
        weak var currentView: InteractiveTiledMTKView?

        // Authoritative 120 Hz transform state decoupling gestures from SwiftUI re-renders.
        private(set) var currentZoom: Float = 1.0
        private(set) var currentPan: SIMD2<Float> = .zero
        private var lastSyncedZoom: Float = 1.0
        private var lastSyncedPan: SIMD2<Float> = .zero
        private var syncGeneration: UInt64 = 0
        private var unacknowledgedSyncs: [PendingBindingSync] = []
        private var lastSyncTime: CFAbsoluteTime = 0.0
        private var trailingSyncTask: Task<Void, Never>?
        private var lastReportedDrawableSize: CGSize = .zero

        // Resident mipmapped fallback overview texture rasterized off `@MainActor`.
        private var lastFallbackImage: CGImage?
        private var fallbackTexture: MTLTexture?
        private var fallbackUploadGeneration: UInt64 = 0
        private var fallbackUploadTask: Task<Void, Never>?

        // Offscreen `.rgba16Float` screen-space render target allocated only while `focusPeaking` is enabled
        // so Sobel peaking runs across the continuous stitched frame with zero tile-boundary grid lines.
        private var peakingRenderTarget: MTLTexture?

        // Disk-backed tile pyramid state and bounded 128 MB LRU cache.
        private var activePyramidDirectory: URL?
        private var activeManifest: PanoramaTilePyramidManifest?
        private var activeGeneration: UInt64 = 0
        private var accessTick: UInt64 = 0
        private var cacheBytes: Int = 0
        private var tileCache: [TileKey: CachedTile] = [:]
        private var lastVisibleKeys: Set<TileKey> = []
        private var pendingDecodeQueue: [(key: TileKey, distSq: Float)] = []
        private var inFlightTasks: [TileKey: Task<Void, Never>] = [:]
        private var failedKeys: Set<TileKey> = []

        var interactiveZoomScale: Float { currentZoom }

        init(parent: MetalTiledImageViewport) {
            self.parent = parent
            self.currentZoom = max(1.0, parent.zoomScale.isFinite ? parent.zoomScale : 1.0)
            self.currentPan = (parent.panOffset.x.isFinite && parent.panOffset.y.isFinite) ? parent.panOffset : .zero
            self.lastSyncedZoom = self.currentZoom
            self.lastSyncedPan = self.currentPan
            super.init()
        }

        /// Validates that a decoded `PanoramaTilePyramidManifest` has strictly positive geometry.
        private static func validatedManifest(_ manifest: PanoramaTilePyramidManifest?) -> PanoramaTilePyramidManifest? {
            guard let manifest,
                  manifest.tileSize > 0,
                  manifest.levelCount > 0,
                  manifest.width > 0,
                  manifest.height > 0 else {
                return nil
            }
            let l0 = manifest.levelDimensions(level: 0)
            guard l0.width > 0, l0.height > 0, l0.cols > 0, l0.rows > 0 else {
                return nil
            }
            return manifest
        }

        /// Applies updated SwiftUI configuration without overwriting active in-gesture transform state.
        func applyParentConfiguration(
            _ nextParent: MetalTiledImageViewport,
            view: MTKView,
            forceInitialSync: Bool
        ) {
            parent = nextParent

            let sanitizedManifest = Self.validatedManifest(nextParent.manifest)
            let pyramidChanged = activePyramidDirectory != nextParent.pyramidDirectory
                || activeManifest != sanitizedManifest
            if pyramidChanged || forceInitialSync {
                resetTileState()
                activePyramidDirectory = nextParent.pyramidDirectory
                activeManifest = sanitizedManifest
            }

            if !nextParent.focusPeaking {
                peakingRenderTarget = nil
            }

            if forceInitialSync || nextParent.fallbackImage !== lastFallbackImage {
                lastFallbackImage = nextParent.fallbackImage
                fallbackUploadTask?.cancel()
                fallbackUploadTask = nil
                fallbackUploadGeneration &+= 1
                let uploadGen = fallbackUploadGeneration

                if pyramidChanged || nextParent.fallbackImage == nil {
                    fallbackTexture = nil
                }

                if let img = nextParent.fallbackImage {
                    let metalContext = nextParent.metalContext
                    fallbackUploadTask = Task { @MainActor [weak self, weak view] in
                        let decoded = await Task.detached(priority: .userInitiated) { () -> SendableTexture? in
                            guard !Task.isCancelled else { return nil }
                            return autoreleasepool {
                                guard let tex = TextureUploadHelper.makeBGRA8Texture(
                                    from: img,
                                    metalContext: metalContext,
                                    interpolationQuality: .high,
                                    mipmapped: true
                                ) else {
                                    return nil
                                }
                                return SendableTexture(tex)
                            }
                        }.value
                        guard !Task.isCancelled,
                              let self,
                              uploadGen == self.fallbackUploadGeneration else {
                            return
                        }
                        self.fallbackUploadTask = nil
                        if let decoded {
                            self.fallbackTexture = decoded.texture
                            let targetView: MTKView? = view ?? self.currentView
                            targetView?.needsDisplay = true
                        }
                    }
                }
            }

            let incomingZoom = nextParent.zoomScale.isFinite ? nextParent.zoomScale : 1.0
            let incomingPan = (nextParent.panOffset.x.isFinite && nextParent.panOffset.y.isFinite)
                ? nextParent.panOffset
                : .zero

            let matchesLatestSync = abs(incomingZoom - lastSyncedZoom) <= Self.externalBindingEpsilon
                && simd_distance(incomingPan, lastSyncedPan) <= Self.externalBindingEpsilon
            if matchesLatestSync {
                unacknowledgedSyncs.removeAll(keepingCapacity: true)
            }

            // Ignore stale SwiftUI echoes of earlier gesture sync generations to prevent snap-back jitter.
            var isStaleEcho = false
            if !forceInitialSync && !matchesLatestSync {
                if let matchIdx = unacknowledgedSyncs.lastIndex(where: {
                    abs(incomingZoom - $0.zoom) <= Self.externalBindingEpsilon
                        && simd_distance(incomingPan, $0.pan) <= Self.externalBindingEpsilon
                }) {
                    let matchedGen = unacknowledgedSyncs[matchIdx].generation
                    unacknowledgedSyncs.removeAll { $0.generation <= matchedGen }
                    isStaleEcho = true
                }
            }

            if forceInitialSync || (!matchesLatestSync && !isStaleEcho) {
                trailingSyncTask?.cancel()
                trailingSyncTask = nil
                unacknowledgedSyncs.removeAll(keepingCapacity: true)

                let fitScale = computeFitScale(in: view)
                let maxZoom = maxZoomScale(in: view)
                let clampedZoom = max(1.0, min(maxZoom, incomingZoom))
                let clampedPan = (clampedZoom <= 1.005)
                    ? .zero
                    : clampPan(incomingPan, zoom: clampedZoom, fitScale: fitScale)
                currentZoom = clampedZoom
                currentPan = clampedPan
                lastSyncedZoom = clampedZoom
                lastSyncedPan = clampedPan
            }
        }

        /// Cancels all in-flight work and frees GPU textures on view teardown.
        func tearDown() {
            trailingSyncTask?.cancel()
            trailingSyncTask = nil
            fallbackUploadTask?.cancel()
            fallbackUploadTask = nil
            fallbackUploadGeneration &+= 1
            unacknowledgedSyncs.removeAll(keepingCapacity: false)
            peakingRenderTarget = nil
            resetTileState()
            activePyramidDirectory = nil
            activeManifest = nil
            fallbackTexture = nil
            lastFallbackImage = nil
            currentView = nil
        }

        private func resetTileState() {
            activeGeneration &+= 1
            for task in inFlightTasks.values {
                task.cancel()
            }
            inFlightTasks.removeAll(keepingCapacity: false)
            pendingDecodeQueue.removeAll(keepingCapacity: false)
            failedKeys.removeAll(keepingCapacity: false)
            tileCache.removeAll(keepingCapacity: false)
            lastVisibleKeys.removeAll(keepingCapacity: false)
            cacheBytes = 0
        }

        /// Returns authoritative native `(width, height)` preferring the pyramid manifest over `fallbackImage`.
        private func nativeImageDimensions() -> (width: Int, height: Int)? {
            if let manifest = activeManifest {
                return (manifest.width, manifest.height)
            }
            if let fallback = lastFallbackImage {
                return (fallback.width, fallback.height)
            }
            if let tex = fallbackTexture {
                return (tex.width, tex.height)
            }
            return nil
        }

        /// Computes aspect-fit NDC half-scale `(fitX, fitY)` for the active panorama inside `view`.
        func computeFitScale(in view: MTKView) -> SIMD2<Float> {
            guard let dims = nativeImageDimensions() else {
                return SIMD2<Float>(1.0, 1.0)
            }
            let viewW = max(Float(view.drawableSize.width), 1.0)
            let viewH = max(Float(view.drawableSize.height), 1.0)
            let viewAspect = viewW / viewH
            let imgAspect = Float(max(dims.width, 1)) / Float(max(dims.height, 1))

            var fitScale = SIMD2<Float>(1.0, 1.0)
            if imgAspect > viewAspect {
                fitScale.y = viewAspect / imgAspect
            } else {
                fitScale.x = imgAspect / viewAspect
            }
            return fitScale
        }

        /// Computes the magnification factor giving exact `1:1` physical backing-pixel resolution.
        func native100PercentZoom(in view: MTKView) -> Float {
            guard let dims = nativeImageDimensions() else { return 1.0 }
            let viewW = max(Float(view.drawableSize.width), 1.0)
            let fitScale = computeFitScale(in: view)
            let fittedPixelW = max(1.0, viewW * fitScale.x)
            return max(1.0, Float(dims.width) / fittedPixelW)
        }

        /// Computes the upper magnification ceiling allowing comfortable inspection past `1:1`.
        private func maxZoomScale(in view: MTKView) -> Float {
            max(16.0, native100PercentZoom(in: view) * 2.5)
        }

        /// Clamps NDC pan translation per axis so image bounds cannot pull past the viewport edge.
        func clampPan(_ pan: SIMD2<Float>, zoom: Float, fitScale: SIMD2<Float>) -> SIMD2<Float> {
            let halfExtent = fitScale * zoom
            let maxPanX = max(0.0, halfExtent.x - 1.0)
            let maxPanY = max(0.0, halfExtent.y - 1.0)
            return SIMD2<Float>(
                max(-maxPanX, min(maxPanX, pan.x)),
                max(-maxPanY, min(maxPanY, pan.y))
            )
        }

        /// Applies a cursor-anchored exponential zoom step synchronously at 120 Hz.
        func applyExponentialZoom(
            exponentDelta: Float,
            anchorNDC: SIMD2<Float> = .zero,
            in view: MTKView
        ) {
            let oldZoom = max(currentZoom, 1.0)
            let oldPan = currentPan
            let clampedDelta = max(-1.2, min(1.2, exponentDelta))
            let maxZoom = maxZoomScale(in: view)
            let nextZoom = max(1.0, min(maxZoom, oldZoom * exp(clampedDelta)))
            let fitScale = computeFitScale(in: view)
            let ratio = nextZoom / oldZoom
            let rawPan = anchorNDC - (anchorNDC - oldPan) * ratio

            currentZoom = nextZoom
            currentPan = (nextZoom <= 1.005)
                ? .zero
                : clampPan(rawPan, zoom: nextZoom, fitScale: fitScale)
            view.needsDisplay = true

            let crossedThreshold = (oldZoom <= 1.05) != (nextZoom <= 1.05)
            syncBindings(immediately: crossedThreshold)
        }

        /// Applies a clamped NDC pan delta synchronously at 120 Hz.
        func applyPanDelta(dx: Float, dy: Float, in view: MTKView) {
            guard currentZoom > 1.005 else {
                if currentPan != .zero {
                    currentPan = .zero
                    view.needsDisplay = true
                    syncBindings(immediately: false)
                }
                return
            }
            let fitScale = computeFitScale(in: view)
            let candidate = SIMD2<Float>(currentPan.x + dx, currentPan.y + dy)
            let clamped = clampPan(candidate, zoom: currentZoom, fitScale: fitScale)
            guard simd_distance(clamped, currentPan) > 1e-5 else { return }
            currentPan = clamped
            view.needsDisplay = true
            syncBindings(immediately: false)
        }

        /// Toggles cursor-anchored `Fit <-> true 1:1 native panorama resolution` and syncs bindings immediately.
        func handleDoubleClick(anchorNDC: SIMD2<Float> = .zero, in view: MTKView) {
            let oldZoom = max(currentZoom, 1.0)
            let oldPan = currentPan
            let fitScale = computeFitScale(in: view)
            let nextZoom: Float
            let nextPan: SIMD2<Float>

            if oldZoom > 1.05 {
                nextZoom = 1.0
                nextPan = .zero
            } else {
                let target100 = native100PercentZoom(in: view)
                nextZoom = (target100 > 1.05) ? min(maxZoomScale(in: view), target100) : min(maxZoomScale(in: view), 2.0)
                let ratio = nextZoom / oldZoom
                let anchored = anchorNDC - (anchorNDC - oldPan) * ratio
                nextPan = clampPan(anchored, zoom: nextZoom, fitScale: fitScale)
            }

            // Notify external callback first so a caller-side toggle cannot overwrite our exact
            // native 1:1 target and cursor-anchored pan offset.
            parent.onDoubleClick()

            currentZoom = nextZoom
            currentPan = nextPan
            syncBindings(immediately: true)
            view.needsDisplay = true
        }

        private func syncBindings(immediately: Bool) {
            let now = CFAbsoluteTimeGetCurrent()
            if immediately || (now - lastSyncTime) >= Self.bindingSyncIntervalSeconds {
                trailingSyncTask?.cancel()
                trailingSyncTask = nil
                commitBindingSync(at: now)
                return
            }

            guard trailingSyncTask == nil else { return }
            trailingSyncTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 85_000_000)
                guard !Task.isCancelled, let self else { return }
                self.trailingSyncTask = nil
                self.commitBindingSync(at: CFAbsoluteTimeGetCurrent())
            }
        }

        private func commitBindingSync(at timestamp: CFAbsoluteTime) {
            lastSyncTime = timestamp
            syncGeneration &+= 1
            lastSyncedZoom = currentZoom
            lastSyncedPan = currentPan
            unacknowledgedSyncs.append(
                PendingBindingSync(generation: syncGeneration, zoom: currentZoom, pan: currentPan)
            )
            if unacknowledgedSyncs.count > 16 {
                unacknowledgedSyncs.removeFirst(unacknowledgedSyncs.count - 16)
            }
            parent.zoomScale = currentZoom
            parent.panOffset = currentPan
        }

        /// Tracks backing drawable pixel size changes and re-clamps pan offsets to the new aspect ratio.
        public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            if size.width >= 1.0 && size.height >= 1.0,
               abs(size.width - lastReportedDrawableSize.width) > 1.5 ||
               abs(size.height - lastReportedDrawableSize.height) > 1.5 {
                lastReportedDrawableSize = size
                let fit = computeFitScale(in: view)
                let clamped = clampPan(currentPan, zoom: currentZoom, fitScale: fit)
                if simd_distance(clamped, currentPan) > 0.0005 {
                    currentPan = clamped
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if abs(size.width - self.parent.drawableSize.width) > 1.5 ||
                       abs(size.height - self.parent.drawableSize.height) > 1.5 {
                        self.parent.drawableSize = size
                    }
                    self.syncBindings(immediately: false)
                }
            }
            view.needsDisplay = true
        }

        /// Returns a lazily allocated offscreen `.rgba16Float` render target matching `view.drawableSize`
        /// for seamless screen-space Sobel focus peaking across tile and mip boundaries.
        private func resolvePeakingRenderTarget(width: Int, height: Int) -> MTLTexture? {
            let clampedW = max(1, min(TextureUploadHelper.maxMetalTextureDimension, width))
            let clampedH = max(1, min(TextureUploadHelper.maxMetalTextureDimension, height))
            if let existing = peakingRenderTarget,
               existing.width == clampedW,
               existing.height == clampedH {
                return existing
            }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: clampedW,
                height: clampedH,
                mipmapped: false
            )
            desc.usage = [.renderTarget, .shaderRead]
            desc.storageMode = .private
            let created = parent.metalContext.device.makeTexture(descriptor: desc)
            peakingRenderTarget = created
            return created
        }

        /// Encodes a back-to-front Display P3 frame: fallback preview -> cached coarser mip tiles -> cached desired-level tiles.
        ///
        /// When `focusPeaking` is enabled, composites the tiled layers into an offscreen `.rgba16Float`
        /// target first and runs Sobel focus peaking in a single screen-space post-pass so tile and mip
        /// boundaries produce zero artificial grid lines.
        public func draw(in view: MTKView) {
            guard view.drawableSize.width >= 1.0, view.drawableSize.height >= 1.0 else { return }
            guard let drawable = view.currentDrawable,
                  let viewRPD = view.currentRenderPassDescriptor,
                  let commandBuffer = parent.metalContext.commandQueue.makeCommandBuffer() else {
                return
            }

            let drawableW = max(1, Int(view.drawableSize.width.rounded()))
            let drawableH = max(1, Int(view.drawableSize.height.rounded()))
            let useScreenSpacePeaking = parent.focusPeaking
            let offscreenTarget: MTLTexture? = useScreenSpacePeaking
                ? resolvePeakingRenderTarget(width: drawableW, height: drawableH)
                : nil
            if !useScreenSpacePeaking {
                peakingRenderTarget = nil
            }

            let sceneRPD: MTLRenderPassDescriptor
            if let target = offscreenTarget {
                let rpd = MTLRenderPassDescriptor()
                rpd.colorAttachments[0].texture = target
                rpd.colorAttachments[0].loadAction = .clear
                rpd.colorAttachments[0].storeAction = .store
                rpd.colorAttachments[0].clearColor = view.clearColor
                sceneRPD = rpd
            } else {
                sceneRPD = viewRPD
            }

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: sceneRPD) else {
                return
            }

            let fitScale = computeFitScale(in: view)
            let clampedPan = (currentZoom <= 1.005)
                ? .zero
                : clampPan(currentPan, zoom: currentZoom, fitScale: fitScale)
            let halfExtent = fitScale * currentZoom
            let exposureEV = parent.exposureEV
            let tilePassFocusPeaking: Float = (offscreenTarget != nil) ? 0.0 : (parent.focusPeaking ? 0.85 : 0.0)
            let seamOverlapNDC = SIMD2<Float>(
                0.5 / max(Float(drawableW), 1.0),
                0.5 / max(Float(drawableH), 1.0)
            )

            encoder.setRenderPipelineState(parent.metalContext.viewportPipeline)

            // Pass 1: Full-image mipmapped fallback layer prevents blank or black gaps while high-res tiles stream in.
            if let fallbackTex = fallbackTexture {
                var uniforms = ViewportUniforms(
                    scale: halfExtent,
                    pan: clampedPan,
                    exposureEV: exposureEV,
                    focusPeaking: tilePassFocusPeaking,
                    texelSize: SIMD2<Float>(
                        1.0 / Float(max(fallbackTex.width, 1)),
                        1.0 / Float(max(fallbackTex.height, 1))
                    )
                )
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<ViewportUniforms>.stride, index: 0)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ViewportUniforms>.stride, index: 0)
                encoder.setFragmentTexture(fallbackTex, index: 0)
                encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            }

            // Pass 2 & 3: Cached coarser mip tiles followed by cached desired-level tiles.
            var visibleKeys = Set<TileKey>()
            var missingDesired: [(key: TileKey, distSq: Float)] = []

            if let manifest = activeManifest,
               activePyramidDirectory != nil,
               manifest.tileSize > 0,
               manifest.levelCount > 0,
               manifest.width > 0,
               manifest.height > 0,
               halfExtent.x > 1e-6,
               halfExtent.y > 1e-6,
               halfExtent.x.isFinite,
               halfExtent.y.isFinite {
                accessTick &+= 1
                let tick = accessTick
                let viewW = max(Float(view.drawableSize.width), 1.0)
                let fittedPixelW = max(1.0, Double(viewW * fitScale.x))
                let ratio = max(1.0, Double(manifest.width) / max(1.0, fittedPixelW * Double(currentZoom)))
                let desiredLevel = max(0, min(manifest.levelCount - 1, Int(floor(log2(ratio)))))

                // Inverse NDC [-1, 1] -> normalized top-left image UV [0, 1].
                let uMin = max(0.0, ((-1.0 - clampedPan.x) / halfExtent.x + 1.0) * 0.5)
                let uMax = min(1.0, (( 1.0 - clampedPan.x) / halfExtent.x + 1.0) * 0.5)
                let vMin = max(0.0, (1.0 - ( 1.0 - clampedPan.y) / halfExtent.y) * 0.5)
                let vMax = min(1.0, (1.0 - (-1.0 - clampedPan.y) / halfExtent.y) * 0.5)

                if uMin.isFinite && uMax.isFinite && vMin.isFinite && vMax.isFinite
                    && uMax > uMin && vMax > vMin {
                    // Draw any cached coarser levels from coarsest down to desiredLevel + 1.
                    if desiredLevel + 1 < manifest.levelCount {
                        for level in stride(from: manifest.levelCount - 1, through: desiredLevel + 1, by: -1) {
                            let entries = collectCachedVisibleTiles(
                                level: level,
                                manifest: manifest,
                                uMin: uMin, uMax: uMax,
                                vMin: vMin, vMax: vMax,
                                halfExtent: halfExtent,
                                clampedPan: clampedPan,
                                seamOverlapNDC: seamOverlapNDC,
                                tick: tick
                            )
                            for entry in entries {
                                visibleKeys.insert(entry.key)
                                encodeTileQuad(
                                    entry,
                                    encoder: encoder,
                                    exposureEV: exposureEV,
                                    focusPeaking: tilePassFocusPeaking
                                )
                            }
                        }
                    }

                    // Draw cached desired-level tiles and queue missing visible tiles closest to center first.
                    let dims = manifest.levelDimensions(level: desiredLevel)
                    if let bounds = visibleTileBounds(
                        dims: dims,
                        tileSize: manifest.tileSize,
                        uMin: uMin, uMax: uMax,
                        vMin: vMin, vMax: vMax
                    ) {
                        let centerPxX = ((uMin + uMax) * 0.5) * Float(dims.width)
                        let centerPxY = ((vMin + vMax) * 0.5) * Float(dims.height)

                        for row in bounds.rowStart...bounds.rowEnd {
                            for col in bounds.colStart...bounds.colEnd {
                                let key = TileKey(level: desiredLevel, col: col, row: row)
                                visibleKeys.insert(key)
                                if var cached = tileCache[key] {
                                    cached.lastUsedTick = tick
                                    tileCache[key] = cached
                                    let entry = makeTileDrawEntry(
                                        key: key,
                                        texture: cached.texture,
                                        dims: dims,
                                        tileSize: manifest.tileSize,
                                        halfExtent: halfExtent,
                                        clampedPan: clampedPan,
                                        seamOverlapNDC: seamOverlapNDC
                                    )
                                    encodeTileQuad(
                                        entry,
                                        encoder: encoder,
                                        exposureEV: exposureEV,
                                        focusPeaking: tilePassFocusPeaking
                                    )
                                } else if !failedKeys.contains(key) {
                                    let x0 = Float(col * manifest.tileSize)
                                    let x1 = Float(min(dims.width, (col + 1) * manifest.tileSize))
                                    let y0 = Float(row * manifest.tileSize)
                                    let y1 = Float(min(dims.height, (row + 1) * manifest.tileSize))
                                    let dx = ((x0 + x1) * 0.5) - centerPxX
                                    let dy = ((y0 + y1) * 0.5) - centerPxY
                                    missingDesired.append((key: key, distSq: dx * dx + dy * dy))
                                }
                            }
                        }
                    }
                }
            }

            encoder.endEncoding()

            // Screen-space focus-peaking post-pass across the continuous composited frame.
            if let target = offscreenTarget,
               let postEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: viewRPD) {
                var postUniforms = ViewportUniforms(
                    scale: SIMD2<Float>(1.0, 1.0),
                    pan: .zero,
                    exposureEV: 0.0,
                    focusPeaking: 0.85,
                    texelSize: SIMD2<Float>(
                        1.0 / Float(max(target.width, 1)),
                        1.0 / Float(max(target.height, 1))
                    )
                )
                postEncoder.setRenderPipelineState(parent.metalContext.viewportPipeline)
                postEncoder.setVertexBytes(&postUniforms, length: MemoryLayout<ViewportUniforms>.stride, index: 0)
                postEncoder.setFragmentBytes(&postUniforms, length: MemoryLayout<ViewportUniforms>.stride, index: 0)
                postEncoder.setFragmentTexture(target, index: 0)
                postEncoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                postEncoder.endEncoding()
            }

            lastVisibleKeys = visibleKeys
            commandBuffer.present(drawable)
            commandBuffer.commit()

            // Cancel any off-screen in-flight tile decodes immediately so visible tiles win decode slots on pan/zoom.
            if !inFlightTasks.isEmpty {
                let offscreenKeys = inFlightTasks.keys.filter { !visibleKeys.contains($0) }
                for staleKey in offscreenKeys {
                    inFlightTasks.removeValue(forKey: staleKey)?.cancel()
                }
            }

            if !missingDesired.isEmpty {
                missingDesired.sort { $0.distSq < $1.distSq }
                pendingDecodeQueue = missingDesired
                if let tiledView = view as? InteractiveTiledMTKView {
                    pumpDecodeQueue(for: tiledView)
                }
            } else {
                pendingDecodeQueue.removeAll(keepingCapacity: true)
            }
        }

        /// Computes clamped, non-empty visible tile index bounds, returning `nil` on degenerate inputs
        /// so `Range` bounds can never trap (`lowerBound <= upperBound`).
        private func visibleTileBounds(
            dims: (width: Int, height: Int, cols: Int, rows: Int),
            tileSize: Int,
            uMin: Float, uMax: Float,
            vMin: Float, vMax: Float
        ) -> (colStart: Int, colEnd: Int, rowStart: Int, rowEnd: Int)? {
            guard tileSize > 0,
                  dims.width > 0, dims.height > 0,
                  dims.cols > 0, dims.rows > 0,
                  uMin.isFinite, uMax.isFinite, vMin.isFinite, vMax.isFinite,
                  uMax > uMin, vMax > vMin else {
                return nil
            }
            let tileSizeF = Float(tileSize)
            let rawColStart = Int(floor((uMin * Float(dims.width)) / tileSizeF))
            let rawColEnd = Int(floor(max(0.0, uMax * Float(dims.width) - 1e-4) / tileSizeF))
            let rawRowStart = Int(floor((vMin * Float(dims.height)) / tileSizeF))
            let rawRowEnd = Int(floor(max(0.0, vMax * Float(dims.height) - 1e-4) / tileSizeF))

            let colStart = max(0, min(dims.cols - 1, rawColStart))
            let colEnd = max(colStart, min(dims.cols - 1, rawColEnd))
            let rowStart = max(0, min(dims.rows - 1, rawRowStart))
            let rowEnd = max(rowStart, min(dims.rows - 1, rawRowEnd))
            guard colStart <= colEnd, rowStart <= rowEnd else { return nil }
            return (colStart, colEnd, rowStart, rowEnd)
        }

        private func collectCachedVisibleTiles(
            level: Int,
            manifest: PanoramaTilePyramidManifest,
            uMin: Float, uMax: Float,
            vMin: Float, vMax: Float,
            halfExtent: SIMD2<Float>,
            clampedPan: SIMD2<Float>,
            seamOverlapNDC: SIMD2<Float>,
            tick: UInt64
        ) -> [TileDrawEntry] {
            let dims = manifest.levelDimensions(level: level)
            guard let bounds = visibleTileBounds(
                dims: dims,
                tileSize: manifest.tileSize,
                uMin: uMin, uMax: uMax,
                vMin: vMin, vMax: vMax
            ) else {
                return []
            }

            var entries: [TileDrawEntry] = []
            for row in bounds.rowStart...bounds.rowEnd {
                for col in bounds.colStart...bounds.colEnd {
                    let key = TileKey(level: level, col: col, row: row)
                    if var cached = tileCache[key] {
                        cached.lastUsedTick = tick
                        tileCache[key] = cached
                        entries.append(
                            makeTileDrawEntry(
                                key: key,
                                texture: cached.texture,
                                dims: dims,
                                tileSize: manifest.tileSize,
                                halfExtent: halfExtent,
                                clampedPan: clampedPan,
                                seamOverlapNDC: seamOverlapNDC
                            )
                        )
                    }
                }
            }
            return entries
        }

        private func makeTileDrawEntry(
            key: TileKey,
            texture: MTLTexture,
            dims: (width: Int, height: Int, cols: Int, rows: Int),
            tileSize: Int,
            halfExtent: SIMD2<Float>,
            clampedPan: SIMD2<Float>,
            seamOverlapNDC: SIMD2<Float>
        ) -> TileDrawEntry {
            let x0 = key.col * tileSize
            let x1 = min(dims.width, x0 + tileSize)
            let y0 = key.row * tileSize
            let y1 = min(dims.height, y0 + tileSize)

            let lwF = Float(max(dims.width, 1))
            let lhF = Float(max(dims.height, 1))
            let u0 = Float(x0) / lwF
            let u1 = Float(x1) / lwF
            let v0 = Float(y0) / lhF
            let v1 = Float(y1) / lhF

            let ndcLeft = (-1.0 + 2.0 * u0) * halfExtent.x + clampedPan.x
            var ndcRight = (-1.0 + 2.0 * u1) * halfExtent.x + clampedPan.x
            let ndcTop = (1.0 - 2.0 * v0) * halfExtent.y + clampedPan.y
            var ndcBottom = (1.0 - 2.0 * v1) * halfExtent.y + clampedPan.y

            // Overlap interior tile boundaries by ~0.25 screen pixel so floating-point rounding never
            // opens a 1-px seam crack between adjacent tile quads.
            if x1 < dims.width {
                ndcRight += seamOverlapNDC.x
            }
            if y1 < dims.height {
                ndcBottom -= seamOverlapNDC.y
            }

            return TileDrawEntry(
                key: key,
                texture: texture,
                tileScale: SIMD2<Float>((ndcRight - ndcLeft) * 0.5, (ndcTop - ndcBottom) * 0.5),
                tileCenter: SIMD2<Float>((ndcLeft + ndcRight) * 0.5, (ndcTop + ndcBottom) * 0.5)
            )
        }

        private func encodeTileQuad(
            _ entry: TileDrawEntry,
            encoder: MTLRenderCommandEncoder,
            exposureEV: Float,
            focusPeaking: Float
        ) {
            var uniforms = ViewportUniforms(
                scale: entry.tileScale,
                pan: entry.tileCenter,
                exposureEV: exposureEV,
                focusPeaking: focusPeaking,
                texelSize: SIMD2<Float>(
                    1.0 / Float(max(entry.texture.width, 1)),
                    1.0 / Float(max(entry.texture.height, 1))
                )
            )
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<ViewportUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ViewportUniforms>.stride, index: 0)
            encoder.setFragmentTexture(entry.texture, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }

        private func pumpDecodeQueue(for view: InteractiveTiledMTKView) {
            guard let directory = activePyramidDirectory,
                  let manifest = activeManifest else {
                pendingDecodeQueue.removeAll(keepingCapacity: false)
                return
            }

            let generation = activeGeneration
            let metalContext = parent.metalContext

            while inFlightTasks.count < Self.maxConcurrentDecodes, !pendingDecodeQueue.isEmpty {
                let candidate = pendingDecodeQueue.removeFirst().key
                guard tileCache[candidate] == nil,
                      inFlightTasks[candidate] == nil,
                      !failedKeys.contains(candidate) else {
                    continue
                }

                let tileURL = manifest.tileFileURL(
                    in: directory,
                    level: candidate.level,
                    col: candidate.col,
                    row: candidate.row
                )

                let task = Task.detached(priority: .userInitiated) { () -> SendableTexture? in
                    guard !Task.isCancelled else { return nil }
                    return autoreleasepool {
                        let options = Self.uncachedSourceOptions
                        guard let source = CGImageSourceCreateWithURL(tileURL as CFURL, options),
                              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, options),
                              !Task.isCancelled,
                              let tex = TextureUploadHelper.makeBGRA8Texture(
                                  from: cgImage,
                                  metalContext: metalContext,
                                  interpolationQuality: .none,
                                  mipmapped: false
                              ) else {
                            return nil
                        }
                        return SendableTexture(tex)
                    }
                }

                inFlightTasks[candidate] = Task { @MainActor [weak self, weak view] in
                    let decoded = await withTaskCancellationHandler {
                        await task.value
                    } onCancel: {
                        task.cancel()
                    }
                    guard let self else { return }
                    guard generation == self.activeGeneration else { return }
                    if !Task.isCancelled {
                        self.inFlightTasks.removeValue(forKey: candidate)
                    }

                    if let sendable = decoded {
                        let tex = sendable.texture
                        let byteSize = TextureCache.estimatedByteSize(for: tex)
                        self.accessTick &+= 1
                        if let existing = self.tileCache.removeValue(forKey: candidate) {
                            self.cacheBytes -= existing.byteSize
                        }
                        self.tileCache[candidate] = CachedTile(
                            texture: tex,
                            byteSize: byteSize,
                            lastUsedTick: self.accessTick
                        )
                        self.cacheBytes += byteSize
                        self.evictIfNeeded(protecting: self.lastVisibleKeys)
                        view?.needsDisplay = true
                    } else if !Task.isCancelled {
                        self.failedKeys.insert(candidate)
                    }

                    if !Task.isCancelled, let activeView = view ?? self.currentView {
                        self.pumpDecodeQueue(for: activeView)
                    }
                }
            }
        }

        private func evictIfNeeded(protecting visibleKeys: Set<TileKey>) {
            while cacheBytes > Self.maxCacheBytes, !tileCache.isEmpty {
                // Evict the oldest non-visible tile first to prevent thrashing visible tiles.
                var victimKey: TileKey?
                var victimTick: UInt64 = .max

                for (key, entry) in tileCache where !visibleKeys.contains(key) {
                    if entry.lastUsedTick < victimTick {
                        victimTick = entry.lastUsedTick
                        victimKey = key
                    }
                }

                // Fallback if every cached tile is simultaneously visible on an ultra-large display.
                if victimKey == nil {
                    for (key, entry) in tileCache {
                        if entry.lastUsedTick < victimTick {
                            victimTick = entry.lastUsedTick
                            victimKey = key
                        }
                    }
                }

                guard let keyToRemove = victimKey,
                      let removed = tileCache.removeValue(forKey: keyToRemove) else {
                    break
                }
                cacheBytes = max(0, cacheBytes - removed.byteSize)
            }
        }
    }
}
