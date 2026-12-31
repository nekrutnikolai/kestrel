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
/// coarse wildlife/scene gating, and perceptual embeddings.
///
/// Uses `VNGenerateForegroundInstanceMaskRequest`, `VNClassifyImageRequest`, and
/// `VNGenerateImageFeaturePrintRequest`. `VNRecognizeAnimalsRequest` is intentionally avoided
/// because macOS only detects domestic cats and dogs.
public struct VisionAnalyzer: Sendable {
    /// Creates a stateless Vision and Accelerate analyzer.
    public init() {}

    /// Runs coarse ANE image classification for wildlife/scene gating (e.g., domestic dog vs wildlife).
    ///
    /// Args:
    ///   cgImage: Input image to classify on the Apple Neural Engine.
    ///   minConfidence: Minimum confidence threshold in `[0, 1]`.
    ///   limit: Maximum number of top labels to return.
    ///
    /// Returns:
    ///   Top `SceneClassification` observations sorted by descending confidence.
    ///
    /// Throws:
    ///   Vision framework execution errors.
    public func classifyScene(in cgImage: CGImage, minConfidence: Float = 0.25, limit: Int = 8) throws -> [SceneClassification] {
        try autoreleasepool {
            let request = VNClassifyImageRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])

            guard let observations = request.results else { return [] }
            return observations
                .filter { $0.confidence >= minConfidence }
                .prefix(limit)
                .map { SceneClassification(identifier: $0.identifier, confidence: $0.confidence) }
        }
    }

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

    /// Counts distinct foreground subject instances detected by the Apple Neural Engine.
    ///
    /// Args:
    ///   cgImage: Input preview image.
    ///
    /// Returns:
    ///   Number of foreground subject instances found (`0` if none).
    ///
    /// Throws:
    ///   Vision framework execution errors.
    public func foregroundInstanceCount(in cgImage: CGImage) throws -> Int {
        try autoreleasepool {
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])
            return request.results?.first?.allInstances.count ?? 0
        }
    }

    /// Computes a subject-masked, luminance-normalized sharpness score for burst "Best Shot" ranking.
    ///
    /// Attempts ANE foreground-instance segmentation (`VNGenerateForegroundInstanceMaskRequest`) first
    /// so sharp background branches do not outscore a slightly softer wildlife subject, falling back
    /// to center-weighted ROI sharpness when no distinct foreground mask is available.
    ///
    /// Args:
    ///   cgImage: Tier 1 preview `CGImage` for a burst frame.
    ///
    /// Returns:
    ///   Luminance-normalized Sobel gradient energy inside the subject mask (higher means sharper).
    public func scoreSubjectSharpness(of cgImage: CGImage) -> Double {
        if let maskBounds = extractForegroundNormalizedBounds(from: cgImage) {
            return estimateSharpness(of: cgImage, roiNormalized: maskBounds)
        }
        return estimateSharpness(of: cgImage, roiNormalized: nil)
    }

    /// Computes luminance-normalized Sobel gradient sharpness inside an optional normalized ROI using Accelerate `vImage`.
    ///
    /// Args:
    ///   cgImage: Input image to evaluate.
    ///   roiNormalized: Optional top-left normalized bounding rect; defaults to center 70% crop.
    ///
    /// Returns:
    ///   Luminance-normalized mean squared Sobel gradient magnitude (higher values indicate sharper focus).
    public func estimateSharpness(of cgImage: CGImage, roiNormalized: CGRect? = nil) -> Double {
        let targetW = min(max(cgImage.width, 8), 512)
        let targetH = max(8, Int((Double(cgImage.height) * Double(targetW) / Double(max(1, cgImage.width))).rounded()))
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
        ) else { return 0 }

        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))

        let rect = roiNormalized ?? CGRect(x: 0.15, y: 0.15, width: 0.70, height: 0.70)
        let minX = max(1, Int(rect.minX * Double(targetW)))
        let maxX = min(targetW - 2, Int(rect.maxX * Double(targetW)))
        let minY = max(1, Int(rect.minY * Double(targetH)))
        let maxY = min(targetH - 2, Int(rect.maxY * Double(targetH)))
        guard maxX > minX, maxY > minY else { return 0 }

        // Convert ROI luminance to Float and compute vectorized row/col finite differences via vDSP.
        var floatPixels = [Float](repeating: 0, count: targetW * targetH)
        vDSP_vfltu8(pixels, 1, &floatPixels, 1, vDSP_Length(pixels.count))

        let roiWidth = maxX - minX + 1
        var sumGradSq: Float = 0
        var sumLuma: Float = 0
        var sampleCount: Int = 0
        var gxBuf = [Float](repeating: 0, count: roiWidth)
        var gyBuf = [Float](repeating: 0, count: roiWidth)

        floatPixels.withUnsafeBufferPointer { ptr in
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

    private func extractForegroundNormalizedBounds(from cgImage: CGImage) -> CGRect? {
        autoreleasepool {
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            guard (try? handler.perform([request])) != nil,
                  let obs = request.results?.first,
                  !obs.allInstances.isEmpty,
                  let maskBuffer = try? obs.generateMaskedImage(
                      ofInstances: obs.allInstances,
                      from: handler,
                      croppedToInstancesExtent: false
                  ) else {
                return nil
            }

            CVPixelBufferLockBaseAddress(maskBuffer, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(maskBuffer, .readOnly) }

            let w = CVPixelBufferGetWidth(maskBuffer)
            let h = CVPixelBufferGetHeight(maskBuffer)
            let bpr = CVPixelBufferGetBytesPerRow(maskBuffer)
            guard w >= 8, h >= 8, let base = CVPixelBufferGetBaseAddress(maskBuffer)?.assumingMemoryBound(to: UInt8.self) else {
                return nil
            }

            var minX = w, minY = h, maxX = -1, maxY = -1
            let step = max(1, min(w, h) / 128)
            // Alpha channel in BGRA8 pixel buffer is offset +3.
            for y in stride(from: 0, to: h, by: step) {
                let row = base + y * bpr
                for x in stride(from: 0, to: w, by: step) {
                    if row[x * 4 + 3] > 32 {
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                        if y < minY { minY = y }
                        if y > maxY { maxY = y }
                    }
                }
            }

            guard maxX > minX, maxY > minY else { return nil }
            let boxW = Double(maxX - minX) / Double(w)
            let boxH = Double(maxY - minY) / Double(h)
            // Ignore tiny noise specks (<1.5% area) or full-frame masks (>95% area).
            guard boxW * boxH >= 0.015, boxW * boxH <= 0.95 else { return nil }

            return CGRect(
                x: max(0.0, Double(minX) / Double(w) - 0.03),
                y: max(0.0, Double(minY) / Double(h) - 0.03),
                width: min(1.0, boxW + 0.06),
                height: min(1.0, boxH + 0.06)
            )
        }
    }
}
