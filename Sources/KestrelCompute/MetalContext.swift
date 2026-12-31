import CoreImage
import Foundation
import Metal
import simd

/// Uniform buffer payload shared between `MetalImageViewport` and `ViewportShaders`.
///
/// Note: The binary layout of this struct must match `struct ViewportUniforms` in
/// `ViewportShaders.swift` (`32` bytes total: `float2` at offset 0, `float2` at 8,
/// `float` at 16, `float` at 20, `float2` at 24). Verified in `KestrelVerify`.
public struct ViewportUniforms: Sendable, Equatable {
    /// Expected C/MSL stride in bytes for `ViewportUniforms`.
    public static let expectedMetalStride: Int = 32

    public var scale: SIMD2<Float>
    public var pan: SIMD2<Float>
    public var exposureEV: Float
    public var focusPeaking: Float
    public var texelSize: SIMD2<Float>

    /// Creates a viewport uniform block.
    ///
    /// Args:
    ///   scale: Combined aspect-fit and zoom scale factor in NDC coordinates.
    ///   pan: Translation offset in NDC coordinates (`[-maxPan, +maxPan]`).
    ///   exposureEV: Linear exposure adjustment in EV stops.
    ///   focusPeaking: Focus-peaking overlay intensity (`0` disables peaking).
    ///   texelSize: Reciprocal texture resolution `(1 / width, 1 / height)`.
    public init(
        scale: SIMD2<Float> = SIMD2<Float>(1, 1),
        pan: SIMD2<Float> = SIMD2<Float>(0, 0),
        exposureEV: Float = 0,
        focusPeaking: Float = 0,
        texelSize: SIMD2<Float> = SIMD2<Float>(1.0 / 1024.0, 1.0 / 1024.0)
    ) {
        self.scale = scale
        self.pan = pan
        self.exposureEV = exposureEV
        self.focusPeaking = focusPeaking
        self.texelSize = texelSize
    }
}

/// Errors thrown when initializing the Apple Silicon Metal rendering and Core Image context.
public enum MetalContextError: Error, LocalizedError, Sendable {
    case noMetalDevice
    case commandQueueCreationFailed
    case shaderCompilationFailed(String)
    case pipelineCreationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noMetalDevice: return "No Apple Silicon Metal GPU device is available."
        case .commandQueueCreationFailed: return "Failed to create Metal command queue."
        case let .shaderCompilationFailed(msg): return "Metal shader compilation failed: \(msg)"
        case let .pipelineCreationFailed(msg): return "Metal render pipeline creation failed: \(msg)"
        }
    }
}

/// Shared Apple Silicon Metal and Display P3 Core Image compute/rendering context.
///
/// Note: Isolates interactive 120 Hz viewport presentation (`commandQueue`) from background
/// multi-pass `CIRAWFilter` demosaicing and mipmap blits (`decodeCommandQueue`) so heavy GPU
/// decodes never FIFO-stall interactive pan, zoom, or scrubbing frames.
public final class MetalContext: @unchecked Sendable {
    /// Shared Apple Silicon GPU device.
    public let device: MTLDevice

    /// Dedicated interactive command queue reserved for 120 Hz `MetalImageViewport` draws and lightweight UI renders.
    public let commandQueue: MTLCommandQueue

    /// Isolated background command queue dedicated to `CIContext` RAW demosaicing and mipmap generation blits.
    public let decodeCommandQueue: MTLCommandQueue

    /// Persistent Display P3 Core Image rendering context bound to `decodeCommandQueue`.
    ///
    /// Note: Instantiated once per `MetalContext` and flushed via `clearCoreImageCaches()` rather than
    /// recreating `CIContext` instances, preventing `CI::MetalContext` `MTLHeap` graphics-slab leaks and
    /// Metal LMDB shader-cache (`MDB_MAP_FULL`) overflow.
    public let ciContext: CIContext

    /// Standard Display P3 color space used across viewport and preview pipelines.
    public let displayP3ColorSpace: CGColorSpace

    /// Precompiled render pipeline state for `MetalImageViewport`.
    public let viewportPipeline: MTLRenderPipelineState

    /// Initializes the shared Metal device, dual isolated command queues, Display P3 `CIContext`, and viewport pipeline.
    ///
    /// Note: Call off `@MainActor` (e.g., via `MetalContext.createAsync()`) during app launch
    /// so `MTLCompilerService` shader compilation never stalls first window paint.
    ///
    /// Args:
    ///   pixelFormat: Color attachment pixel format for the viewport render pipeline (default `.rgba16Float`).
    ///
    /// Throws:
    ///   `MetalContextError` if no Metal GPU is present or shader/pipeline compilation fails.
    public init(pixelFormat: MTLPixelFormat = .rgba16Float) throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw MetalContextError.noMetalDevice
        }
        guard let queue = device.makeCommandQueue() else {
            throw MetalContextError.commandQueueCreationFailed
        }
        queue.label = "Kestrel.InteractiveViewportQueue"

        let decodeQueue = device.makeCommandQueue() ?? queue
        if decodeQueue !== queue {
            decodeQueue.label = "Kestrel.BackgroundDecodeQueue"
        }

        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let ciContext = Self.makeDisplayP3CIContext(commandQueue: decodeQueue, displayP3: p3)

        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: ViewportShaders.source, options: nil)
        } catch {
            throw MetalContextError.shaderCompilationFailed(error.localizedDescription)
        }

        guard let vert = library.makeFunction(name: "kestrelViewportVertex"),
              let frag = library.makeFunction(name: "kestrelViewportFragment") else {
            throw MetalContextError.pipelineCreationFailed("Missing viewport shader entry points")
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.label = "Kestrel.ViewportPipeline"
        desc.vertexFunction = vert
        desc.fragmentFunction = frag
        desc.colorAttachments[0].pixelFormat = pixelFormat

        let pipeline: MTLRenderPipelineState
        do {
            pipeline = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            throw MetalContextError.pipelineCreationFailed(error.localizedDescription)
        }

        self.device = device
        self.commandQueue = queue
        self.decodeCommandQueue = decodeQueue
        self.ciContext = ciContext
        self.displayP3ColorSpace = p3
        self.viewportPipeline = pipeline
    }

    /// Flushes transient Core Image intermediate caches on the persistent Display P3 `CIContext`
    /// without instantiating a new `CIContext` or leaking `CI::MetalContext` `MTLHeap` slabs.
    ///
    /// Note: Keeps Unified Memory bounded and interactive 120 Hz navigation responsive per Apple's
    /// Human Interface Guidelines (`https://developer.apple.com/design/human-interface-guidelines`).
    public func clearCoreImageCaches() {
        ciContext.clearCaches()
    }

    private static func makeDisplayP3CIContext(
        commandQueue: MTLCommandQueue,
        displayP3: CGColorSpace
    ) -> CIContext {
        let ciOptions: [CIContextOption: Any] = [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? displayP3,
            .outputColorSpace: displayP3,
            .cacheIntermediates: false,
            .allowLowPower: false
        ]
        return CIContext(mtlCommandQueue: commandQueue, options: ciOptions)
    }

    /// Asynchronously initializes `MetalContext` on a background detached task so main-thread launch stays `< 100 ms`.
    ///
    /// Args:
    ///   pixelFormat: Color attachment pixel format for the viewport render pipeline (default `.rgba16Float`).
    ///
    /// Returns:
    ///   An initialized `MetalContext`.
    ///
    /// Throws:
    ///   `MetalContextError` if no Metal device exists or shader compilation fails.
    public static func createAsync(pixelFormat: MTLPixelFormat = .rgba16Float) async throws -> MetalContext {
        try await Task.detached(priority: .userInitiated) {
            try MetalContext(pixelFormat: pixelFormat)
        }.value
    }
}
