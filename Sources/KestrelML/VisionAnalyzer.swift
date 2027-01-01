import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import Vision

/// Single coarse image-level label and confidence score produced by Apple Vision.
public struct SceneClassification: Hashable, Sendable {
    public let identifier: String
    public let confidence: Float

    /// Creates a scene classification observation.
    ///
    /// Args:
    ///   identifier: Vision taxonomy label (e.g., `"bird"`, `"mammal"`, `"dog"`).
    ///   confidence: Normalized confidence in `[0, 1]`.
    public init(identifier: String, confidence: Float) {
        self.identifier = identifier
        self.confidence = confidence
    }
}

/// Phase 0/1 Apple Neural Engine and Accelerate wrapper for subject-aware burst ranking,
/// foreground instance bounds, and perceptual embeddings.
///
/// Uses `VNGenerateForegroundInstanceMaskRequest` and `VNGenerateImageFeaturePrintRequest`.
/// `VNRecognizeAnimalsRequest` is intentionally avoided for general wildlife because macOS
/// only detects domestic cats and dogs.
public struct VisionAnalyzer: Sendable {
    /// Creates a stateless Vision and Accelerate analyzer.
    public init() {}

    /// Generates an Apple Neural Engine feature print for burst and scene similarity grouping.
    ///
    /// Args:
    ///   cgImage: Input preview image.
    ///
    /// Returns:
    ///   A `VNFeaturePrintObservation` suitable for computing pairwise perceptual distances.
    ///
    /// Throws:
    ///   Vision framework execution errors.
    public func featurePrint(for cgImage: CGImage) throws -> VNFeaturePrintObservation? {
        try autoreleasepool {
            let request = VNGenerateImageFeaturePrintRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])
            return request.results?.first
        }
    }

    /// Computes luminance-normalized Sobel gradient sharpness inside an optional normalized ROI using Accelerate `vDSP`.
    ///
    /// Args:
    ///   cgImage: Input image to evaluate.
    ///   roiNormalized: Optional top-left normalized bounding rect; defaults to center 70% crop.
    ///
    /// Returns:
    ///   Luminance-normalized mean squared Sobel gradient magnitude (higher values indicate sharper focus).
    public func estimateSharpness(of cgImage: CGImage, roiNormalized: CGRect? = nil) -> Double {
        guard let buffer = Self.makeAspectPreservingGrayscaleBuffer(from: cgImage, maxEdge: 512) else {
            return 0
        }
        return estimateSharpness(from: buffer, roiNormalized: roiNormalized)
    }

    /// Computes luminance-normalized finite-difference gradient sharpness directly on a pre-rasterized
    /// float grayscale buffer so multi-metric burst ranking avoids redundant `CGContext` allocations.
    internal func estimateSharpness(
        from buffer: WorkingGrayscaleBuffer,
        roiNormalized: CGRect? = nil
    ) -> Double {
        let targetW = buffer.width
        let targetH = buffer.height
        guard targetW >= 3, targetH >= 3, buffer.pixels.count == targetW * targetH else {
            return 0
        }

        let rect = roiNormalized ?? CGRect(x: 0.15, y: 0.15, width: 0.70, height: 0.70)
        let minX = max(1, Int(rect.minX * Double(targetW)))
        let maxX = min(targetW - 2, Int(rect.maxX * Double(targetW)))
        let minY = max(1, Int(rect.minY * Double(targetH)))
        let maxY = min(targetH - 2, Int(rect.maxY * Double(targetH)))
        guard maxX > minX, maxY > minY else { return 0 }

        let roiWidth = maxX - minX + 1
        var sumGradSq: Float = 0
        var sumLuma: Float = 0
        var sampleCount: Int = 0
        var gxBuf = [Float](repeating: 0, count: roiWidth)
        var gyBuf = [Float](repeating: 0, count: roiWidth)

        buffer.pixels.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            for y in minY...maxY {
                let rowCenter = base + y * targetW + minX
                let rowLeft = rowCenter - 1
                let rowRight = rowCenter + 1
                let rowUp = base + (y - 1) * targetW + minX
                let rowDown = base + (y + 1) * targetW + minX
                let n = vDSP_Length(roiWidth)

                vDSP_vsub(rowLeft, 1, rowRight, 1, &gxBuf, 1, n)
                vDSP_vsub(rowUp, 1, rowDown, 1, &gyBuf, 1, n)

                var rowEnergyX: Float = 0
                var rowEnergyY: Float = 0
                vDSP_svesq(gxBuf, 1, &rowEnergyX, n)
                vDSP_svesq(gyBuf, 1, &rowEnergyY, n)
                sumGradSq += rowEnergyX + rowEnergyY

                var rowMeanSum: Float = 0
                vDSP_sve(rowCenter, 1, &rowMeanSum, n)
                sumLuma += rowMeanSum
                sampleCount += roiWidth
            }
        }

        guard sampleCount > 0 else { return 0 }
        let meanGradSq = Double(sumGradSq) / Double(sampleCount)
        let meanLuma = max(24.0, Double(sumLuma) / Double(sampleCount))
        // Normalize against mean luminance (scaled to mid-gray 128) to suppress dark high-ISO shadow noise.
        return meanGradSq * (128.0 / meanLuma)
    }

    /// Rasterizes `cgImage` into an aspect-preserving float grayscale buffer clamped to `max(w, h) <= maxEdge`.
    internal static func makeAspectPreservingGrayscaleBuffer(
        from cgImage: CGImage,
        maxEdge: Int = 512
    ) -> WorkingGrayscaleBuffer? {
        let srcW = cgImage.width
        let srcH = cgImage.height
        guard srcW > 0, srcH > 0 else { return nil }

        let clampedMax = max(16, maxEdge)
        let scale = min(1.0, Double(clampedMax) / Double(max(srcW, srcH)))
        let targetW = max(8, min(clampedMax, Int((Double(srcW) * scale).rounded())))
        let targetH = max(8, min(clampedMax, Int((Double(srcH) * scale).rounded())))

        var pixels = [UInt8](repeating: 0, count: targetW * targetH)
        let graySpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: &pixels,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: targetW,
            space: graySpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            return nil
        }

        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))

        var floatPixels = [Float](repeating: 0, count: targetW * targetH)
        vDSP_vfltu8(pixels, 1, &floatPixels, 1, vDSP_Length(pixels.count))
        return WorkingGrayscaleBuffer(width: targetW, height: targetH, pixels: floatPixels)
    }

    /// Extracts normalized top-left bounding rectangles directly from `obs.instanceMask` in a single
    /// CPU scan without calling `generateMaskedImage(...)`, avoiding up to 5 IOSurface allocations per photo.
    internal static func extractForegroundBounds(
        from obs: VNInstanceMaskObservation,
        minArea: Double = 0.0025,
        maxArea: Double = 0.95,
        maxIndividualInstances: Int = 4
    ) -> (individual: [CGRect], combined: CGRect?) {
        let allInstances = obs.allInstances
        guard !allInstances.isEmpty else { return ([], nil) }

        let maskBuffer = obs.instanceMask
        guard CVPixelBufferGetPixelFormatType(maskBuffer) == kCVPixelFormatType_OneComponent8 else {
            return ([], nil)
        }

        CVPixelBufferLockBaseAddress(maskBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(maskBuffer, .readOnly) }

        let w = CVPixelBufferGetWidth(maskBuffer)
        let h = CVPixelBufferGetHeight(maskBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(maskBuffer)
        guard w >= 8, h >= 8,
              let base = CVPixelBufferGetBaseAddress(maskBuffer)?.assumingMemoryBound(to: UInt8.self) else {
            return ([], nil)
        }

        let trackedInstances = maxIndividualInstances > 0
            ? Array(allInstances.prefix(maxIndividualInstances)).filter { $0 > 0 && $0 < 256 }
            : []
        var slotForLabel = [Int8](repeating: -1, count: 256)
        for (slot, instanceID) in trackedInstances.enumerated() {
            slotForLabel[instanceID] = Int8(slot)
        }

        let trackedCount = trackedInstances.count
        var instMinX = [Int](repeating: w, count: trackedCount)
        var instMinY = [Int](repeating: h, count: trackedCount)
        var instMaxX = [Int](repeating: -1, count: trackedCount)
        var instMaxY = [Int](repeating: -1, count: trackedCount)

        var combMinX = w
        var combMinY = h
        var combMaxX = -1
        var combMaxY = -1

        let step = max(1, min(w, h) / 256)
        for y in stride(from: 0, to: h, by: step) {
            let row = base + y * bpr
            for x in stride(from: 0, to: w, by: step) {
                let label = row[x]
                guard label != 0 else { continue }
                if x < combMinX { combMinX = x }
                if x > combMaxX { combMaxX = x }
                if y < combMinY { combMinY = y }
                if y > combMaxY { combMaxY = y }

                let slot = Int(slotForLabel[Int(label)])
                if slot >= 0 {
                    if x < instMinX[slot] { instMinX[slot] = x }
                    if x > instMaxX[slot] { instMaxX[slot] = x }
                    if y < instMinY[slot] { instMinY[slot] = y }
                    if y > instMaxY[slot] { instMaxY[slot] = y }
                }
            }
        }

        func makeNormalizedRect(minX: Int, minY: Int, maxX: Int, maxY: Int) -> CGRect? {
            guard maxX >= minX, maxY >= minY else { return nil }
            let nx = Double(minX) / Double(w)
            let ny = Double(minY) / Double(h)
            let nw = min(1.0 - nx, Double(maxX - minX + step) / Double(w))
            let nh = min(1.0 - ny, Double(maxY - minY + step) / Double(h))
            let area = nw * nh
            guard area >= minArea, area <= maxArea else { return nil }
            return CGRect(x: nx, y: ny, width: nw, height: nh)
        }

        var individual: [CGRect] = []
        individual.reserveCapacity(trackedCount)
        for slot in 0..<trackedCount {
            if let rect = makeNormalizedRect(
                minX: instMinX[slot],
                minY: instMinY[slot],
                maxX: instMaxX[slot],
                maxY: instMaxY[slot]
            ) {
                individual.append(rect)
            }
        }

        let combined = makeNormalizedRect(
            minX: combMinX,
            minY: combMinY,
            maxX: combMaxX,
            maxY: combMaxY
        )

        return (individual, combined)
    }

    /// Runs `VNGenerateForegroundInstanceMaskRequest` and returns the combined normalized top-left
    /// foreground subject bounds directly from `obs.instanceMask`.
    internal static func extractCombinedForegroundBounds(
        from cgImage: CGImage,
        minArea: Double = 0.015,
        maxArea: Double = 0.95
    ) -> CGRect? {
        autoreleasepool {
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            guard (try? handler.perform([request])) != nil,
                  let obs = request.results?.first else {
                return nil
            }
            return extractForegroundBounds(
                from: obs,
                minArea: minArea,
                maxArea: maxArea,
                maxIndividualInstances: 0
            ).combined
        }
    }
}
