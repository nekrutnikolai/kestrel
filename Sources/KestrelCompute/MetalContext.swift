import CoreImage
import Foundation
import Metal
import simd

public struct ViewportUniforms: Sendable {
    public var scale: SIMD2<Float>
    public var pan: SIMD2<Float>
    public var exposureEV: Float
    public var focusPeaking: Float
    public var texelSize: SIMD2<Float>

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

public enum MetalContextError: Error, LocalizedError {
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

/// Shared Apple Silicon Metal + CoreImage Display P3 compute & rendering context.
public final class MetalContext: @unchecked Sendable {
    public let device: MTLDevice
    public let commandQueue: MTLCommandQueue
    public let ciContext: CIContext
    public let displayP3ColorSpace: CGColorSpace
    public let viewportPipeline: MTLRenderPipelineState

    /// Initializes the shared Metal device, command queue, Display P3 `CIContext`, and viewport pipeline.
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

        let p3 = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        let ciOptions: [CIContextOption: Any] = [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3) ?? p3,
            .outputColorSpace: p3,
            .cacheIntermediates: false
        ]
        let ciContext = CIContext(mtlCommandQueue: queue, options: ciOptions)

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
        self.ciContext = ciContext
        self.displayP3ColorSpace = p3
        self.viewportPipeline = pipeline
    }
}
