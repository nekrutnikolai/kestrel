import CoreGraphics
import Darwin
import Foundation
import Metal
import simd

/// Shared Unified-Memory `.bgra8Unorm` texture upload helper for fast previews and tiled viewports.
internal enum TextureUploadHelper {
    /// Maximum Metal 2D texture dimension enforced across all Apple Silicon GPU families.
    static let maxMetalTextureDimension: Int = 16_384

    /// Rasterizes a `CGImage` into a Display P3 `.bgra8Unorm` `MTLTexture` in Unified Memory.
    ///
    /// When `mipmapped` is `false`, uses a zero-copy page-aligned `.storageModeShared` `MTLBuffer`
    /// wrapped via `buffer.makeTexture(...)` (with `texture.replace` fallback) for sub-millisecond
    /// uploads without GPU command buffers. When `mipmapped` is `true` and the texture is at least
    /// `4 × 4`, allocates a mipmapped texture and generates its full mipmap chain on
    /// `metalContext.decodeCommandQueue` to eliminate minification aliasing.
    ///
    /// Args:
    ///   cgImage: Source `CGImage` to rasterize.
    ///   metalContext: Shared Apple Silicon Metal context.
    ///   interpolationQuality: CoreGraphics resampling quality used if the image must be clamped
    ///     to `16_384 px`.
    ///   mipmapped: Whether to allocate and populate a full mipmap chain on GPU.
    ///
    /// Returns:
    ///   A Display P3 `.bgra8Unorm` `MTLTexture` ready for shader sampling, or `nil` on failure.
    static func makeBGRA8Texture(
        from cgImage: CGImage,
        metalContext: MetalContext,
        interpolationQuality: CGInterpolationQuality = .medium,
        mipmapped: Bool = false
    ) -> MTLTexture? {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW >= 1, srcH >= 1 else { return nil }

        let device = metalContext.device
        let maxSide = max(srcW, srcH)
        let dstW: Int
        let dstH: Int
        let scaled: Bool
        if maxSide > maxMetalTextureDimension {
            let scale = Double(maxMetalTextureDimension) / Double(maxSide)
            dstW = max(1, min(maxMetalTextureDimension, Int((Double(srcW) * scale).rounded())))
            dstH = max(1, min(maxMetalTextureDimension, Int((Double(srcH) * scale).rounded())))
            scaled = true
        } else {
            dstW = srcW
            dstH = srcH
            scaled = false
        }

        let wantMipmaps = mipmapped && dstW >= 4 && dstH >= 4
        let linearAlign = device.minimumLinearTextureAlignment(for: .bgra8Unorm)
        let bufferAlign = device.minimumTextureBufferAlignment(for: .bgra8Unorm)
        let rowAlignment = max(64, max(linearAlign, bufferAlign))
        let unalignedRowBytes = dstW * 4
        let rowBytes = ((unalignedRowBytes + rowAlignment - 1) / rowAlignment) * rowAlignment
        let imageBytes = rowBytes * dstH
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        let effectiveInterpolation: CGInterpolationQuality = scaled ? maxQuality(interpolationQuality) : interpolationQuality

        if wantMipmaps {
            let mipDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: dstW,
                height: dstH,
                mipmapped: true
            )
            mipDesc.usage = .shaderRead
            mipDesc.storageMode = .shared

            if let texture = device.makeTexture(descriptor: mipDesc) {
                var staging = [UInt8](repeating: 0, count: imageBytes)
                let uploaded: Bool = staging.withUnsafeMutableBytes { rawBuf in
                    guard let baseAddress = rawBuf.baseAddress,
                          let ctx = CGContext(
                              data: baseAddress,
                              width: dstW,
                              height: dstH,
                              bitsPerComponent: 8,
                              bytesPerRow: rowBytes,
                              space: metalContext.displayP3ColorSpace,
                              bitmapInfo: bitmapInfo
                          ) else {
                        return false
                    }
                    ctx.interpolationQuality = effectiveInterpolation
                    ctx.setBlendMode(.copy)
                    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
                    texture.replace(
                        region: MTLRegionMake2D(0, 0, dstW, dstH),
                        mipmapLevel: 0,
                        withBytes: baseAddress,
                        bytesPerRow: rowBytes
                    )
                    return true
                }

                if uploaded,
                   let commandBuffer = metalContext.decodeCommandQueue.makeCommandBuffer(),
                   let blit = commandBuffer.makeBlitCommandEncoder() {
                    commandBuffer.label = "Kestrel.FallbackMipmapBlit"
                    blit.generateMipmaps(for: texture)
                    blit.endEncoding()
                    commandBuffer.commit()
                    commandBuffer.waitUntilCompleted()
                    if commandBuffer.status != .error && commandBuffer.error == nil {
                        return texture
                    }
                }
            }
        }

        // Non-mipmapped fast Unified-Memory zero-copy path (also fallback if mipmapped blit fails).
        let pageSize = max(4_096, Int(getpagesize()))
        let alignedBufferLength = ((imageBytes + pageSize - 1) / pageSize) * pageSize

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: dstW,
            height: dstH,
            mipmapped: false
        )
        desc.usage = .shaderRead
        desc.storageMode = .shared

        if let sharedBuffer = device.makeBuffer(length: alignedBufferLength, options: .storageModeShared) {
            let ptr = sharedBuffer.contents()
            guard let ctx = CGContext(
                data: ptr,
                width: dstW,
                height: dstH,
                bitsPerComponent: 8,
                bytesPerRow: rowBytes,
                space: metalContext.displayP3ColorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return nil
            }
            ctx.interpolationQuality = effectiveInterpolation
            ctx.setBlendMode(.copy)
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))

            if let zeroCopyTexture = sharedBuffer.makeTexture(
                descriptor: desc,
                offset: 0,
                bytesPerRow: rowBytes
            ) {
                return zeroCopyTexture
            }

            guard let texture = device.makeTexture(descriptor: desc) else { return nil }
            texture.replace(
                region: MTLRegionMake2D(0, 0, dstW, dstH),
                mipmapLevel: 0,
                withBytes: ptr,
                bytesPerRow: rowBytes
            )
            return texture
        }

        guard let texture = device.makeTexture(descriptor: desc) else { return nil }
        var staging = [UInt8](repeating: 0, count: imageBytes)
        let ok = staging.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let baseAddress = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: baseAddress,
                      width: dstW,
                      height: dstH,
                      bitsPerComponent: 8,
                      bytesPerRow: rowBytes,
                      space: metalContext.displayP3ColorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.interpolationQuality = effectiveInterpolation
            ctx.setBlendMode(.copy)
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
            texture.replace(
                region: MTLRegionMake2D(0, 0, dstW, dstH),
                mipmapLevel: 0,
                withBytes: baseAddress,
                bytesPerRow: rowBytes
            )
            return true
        }
        return ok ? texture : nil
    }

    private static func maxQuality(_ quality: CGInterpolationQuality) -> CGInterpolationQuality {
        switch quality {
        case .none, .low:
            return .high
        default:
            return quality
        }
    }
}

/// Shared CoreAnimation-safe 8-bit Display P3 display preview builder for Panorama and Focus Stack outputs.
internal enum DisplayPreviewHelper {
    /// Rasterizes a high-bit-depth or ultra-wide `CGImage` master into an 8-bit Display P3
    /// premultiplied RGBA preview capped at `maxDimension` on the longest edge.
    ///
    /// Args:
    ///   source: Full-resolution master `CGImage`.
    ///   maxDimension: Maximum allowed width or height in pixels.
    ///   colorSpace: Optional target `CGColorSpace` (defaults to Display P3).
    ///
    /// Returns:
    ///   An 8-bit Display P3 `CGImage` capped at `maxDimension`, or `nil` when `source` already fits
    ///   within `maxDimension` at `<= 8` bits per component (or context creation fails).
    static func makeDisplayPreviewImage(
        from source: CGImage,
        maxDimension: Int,
        colorSpace: CGColorSpace? = nil
    ) -> CGImage? {
        let srcW = source.width
        let srcH = source.height
        let maxSide = max(srcW, srcH)
        guard maxDimension > 0, srcW > 0, srcH > 0 else {
            return nil
        }
        guard maxSide > maxDimension || source.bitsPerComponent > 8 else {
            return nil
        }

        let dstW: Int
        let dstH: Int
        if maxSide > maxDimension {
            let scale = Double(maxDimension) / Double(maxSide)
            dstW = max(1, min(maxDimension, Int((Double(srcW) * scale).rounded())))
            dstH = max(1, min(maxDimension, Int((Double(srcH) * scale).rounded())))
        } else {
            dstW = srcW
            dstH = srcH
        }

        return autoreleasepool {
            let resolvedSpace = colorSpace
                ?? CGColorSpace(name: CGColorSpace.displayP3)
                ?? CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )
            guard let ctx = CGContext(
                data: nil,
                width: dstW,
                height: dstH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: resolvedSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else {
                return nil
            }
            ctx.interpolationQuality = .high
            ctx.draw(source, in: CGRect(x: 0, y: 0, width: dstW, height: dstH))
            return ctx.makeImage()
        }
    }
}

/// Shared dense linear-system solver used by Panorama registration/bundle/gain and Focus Stack alignment.
internal enum LinearAlgebraHelper {
    /// Solves a small dense linear system `A x = b` via Gaussian elimination with partial pivoting.
    ///
    /// Args:
    ///   matrix: Row-major `dimension × dimension` matrix `A`.
    ///   rhs: Right-hand side vector `b` of length `dimension`.
    ///   dimension: System size `N`.
    ///
    /// Returns:
    ///   Solution vector `x`, or `nil` if the matrix is singular or non-finite.
    static func solveLinearSystem(matrix: [Double], rhs: [Double], dimension n: Int) -> [Double]? {
        guard n > 0, matrix.count == n * n, rhs.count == n else { return nil }
        var a = matrix
        var b = rhs

        for col in 0..<n {
            var pivotRow = col
            var maxVal = abs(a[col * n + col])
            for row in (col + 1)..<n {
                let v = abs(a[row * n + col])
                if v > maxVal {
                    maxVal = v
                    pivotRow = row
                }
            }
            guard maxVal > 1e-12 else { return nil }

            if pivotRow != col {
                for j in col..<n {
                    a.swapAt(col * n + j, pivotRow * n + j)
                }
                b.swapAt(col, pivotRow)
            }

            let pivot = a[col * n + col]
            for row in (col + 1)..<n {
                let factor = a[row * n + col] / pivot
                guard abs(factor) > 0 else { continue }
                a[row * n + col] = 0
                for j in (col + 1)..<n {
                    a[row * n + j] -= factor * a[col * n + j]
                }
                b[row] -= factor * b[col]
            }
        }

        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[row]
            for j in (row + 1)..<n {
                sum -= a[row * n + j] * x[j]
            }
            x[row] = sum / a[row * n + row]
            guard x[row].isFinite else { return nil }
        }
        return x
    }
}

/// Shared Turbo spectral palette polynomial shared identically across Focus Stack Coverage Maps,
/// Panorama Alignment Maps, and Metal GPU shaders.
internal enum SpectralPalette {
    /// Evaluates the 6th-order Turbo spectral polynomial at normalized parameter `t ∈ [0, 1]`.
    ///
    /// Args:
    ///   t: Normalized position along the Turbo spectrum in `[0, 1]`.
    ///
    /// Returns:
    ///   Clamped Display P3 RGB triplet in `[0, 1]³`.
    @inline(__always)
    static func turboColor(t: Float) -> SIMD3<Float> {
        let x = max(0.0, min(1.0, t))
        let c0 = SIMD3<Float>(0.11408901, 0.06288341, 0.22483372)
        let c1 = SIMD3<Float>(6.71641950, 3.18228675, 7.57158159)
        let c2 = SIMD3<Float>(-66.0940236, -4.9279827, -10.0943937)
        let c3 = SIMD3<Float>(228.766079, 25.0498669, -91.5410533)
        let c4 = SIMD3<Float>(-334.835156, -69.3174971, 288.585885)
        let c5 = SIMD3<Float>(218.763722, 67.5215057, -305.204578)
        let c6 = SIMD3<Float>(-52.8890348, -21.5452736, 110.517464)
        let col = c0 + x * (c1 + x * (c2 + x * (c3 + x * (c4 + x * (c5 + x * c6)))))
        return simd_clamp(col, SIMD3<Float>.zero, SIMD3<Float>(repeating: 1.0))
    }

    /// Evaluates the Turbo spectral palette for a zero-based item `index` out of `totalCount` items.
    ///
    /// Args:
    ///   index: Zero-based slice or frame index.
    ///   totalCount: Total number of slices or frames in the visualization.
    ///
    /// Returns:
    ///   Clamped Display P3 RGB triplet in `[0, 1]³`.
    @inline(__always)
    static func turboColor(index: Int, totalCount: Int) -> SIMD3<Float> {
        let denom = Float(max(totalCount, 2) - 1)
        let clampedIndex = max(0, min(index, max(totalCount, 1) - 1))
        let t: Float = (totalCount <= 1) ? 0.5 : (0.06 + 0.88 * (Float(clampedIndex) / denom))
        return turboColor(t: t)
    }

    /// Metal Shading Language implementation of `turboPalette(float t)` matching `turboColor(t:)` 1:1.
    static let turboPaletteMSL: String = """
    static inline float3 turboPalette(float t) {
        float x = clamp(t, 0.0f, 1.0f);
        float3 c0 = float3(0.11408901f, 0.06288341f, 0.22483372f);
        float3 c1 = float3(6.71641950f, 3.18228675f, 7.57158159f);
        float3 c2 = float3(-66.0940236f, -4.9279827f, -10.0943937f);
        float3 c3 = float3(228.766079f, 25.0498669f, -91.5410533f);
        float3 c4 = float3(-334.835156f, -69.3174971f, 288.585885f);
        float3 c5 = float3(218.763722f, 67.5215057f, -305.204578f);
        float3 c6 = float3(-52.8890348f, -21.5452736f, 110.517464f);
        float3 col = c0 + x * (c1 + x * (c2 + x * (c3 + x * (c4 + x * (c5 + x * c6)))));
        return clamp(col, float3(0.0f), float3(1.0f));
    }
    """
}
