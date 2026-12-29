import CoreGraphics
import Foundation
import Vision

public struct SceneClassification: Hashable, Sendable {
    public let identifier: String
    public let confidence: Float

    public init(identifier: String, confidence: Float) {
        self.identifier = identifier
        self.confidence = confidence
    }
}

/// Phase 0/1 Apple Neural Engine wrapper using `VNGenerateForegroundInstanceMaskRequest`
/// (subject masks for burst sharpness & macro crops), `VNClassifyImageRequest` (1,000+ coarse
/// wildlife/scene tags), and `VNGenerateImageFeaturePrintRequest` (burst/scene similarity).
/// Note: `VNRecognizeAnimalsRequest` is intentionally avoided because macOS only supports domestic cats/dogs.
public struct VisionAnalyzer: Sendable {
    public init() {}

    /// Runs coarse ANE image classification for wildlife/scene gating.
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
        let request = VNClassifyImageRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])

        guard let observations = request.results else { return [] }
        return observations
            .filter { $0.confidence >= minConfidence }
            .prefix(limit)
            .map { SceneClassification(identifier: $0.identifier, confidence: $0.confidence) }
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
        let request = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])
        return request.results?.first
    }

    /// Extracts foreground subject instance count via ANE (`VNGenerateForegroundInstanceMaskRequest`).
    public func foregroundInstanceCount(in cgImage: CGImage) throws -> Int {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])
        return request.results?.first?.allInstances.count ?? 0
    }

    /// Computes luminance gradient-energy sharpness inside a normalized region of interest.
    ///
    /// Args:
    ///   cgImage: Input image to evaluate.
    ///   roiNormalized: Optional top-left normalized bounding rect; defaults to center 70% crop.
    ///
    /// Returns:
    ///   Mean squared gradient magnitude (higher values indicate sharper focus).
    public func estimateSharpness(of cgImage: CGImage, roiNormalized: CGRect? = nil) -> Double {
        let targetW = min(cgImage.width, 512)
        let targetH = max(1, Int(Double(cgImage.height) * Double(targetW) / Double(max(1, cgImage.width))))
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

        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))

        let rect = roiNormalized ?? CGRect(x: 0.15, y: 0.15, width: 0.70, height: 0.70)
        let minX = max(1, Int(rect.minX * Double(targetW)))
        let maxX = min(targetW - 2, Int(rect.maxX * Double(targetW)))
        let minY = max(1, Int(rect.minY * Double(targetH)))
        let maxY = min(targetH - 2, Int(rect.maxY * Double(targetH)))
        guard maxX > minX, maxY > minY else { return 0 }

        var sumSq: Double = 0
        var count: Int = 0
        for y in minY...maxY {
            let row = y * targetW
            let prevRow = (y - 1) * targetW
            let nextRow = (y + 1) * targetW
            for x in minX...maxX {
                let gx = Double(pixels[row + x + 1]) - Double(pixels[row + x - 1])
                let gy = Double(pixels[nextRow + x]) - Double(pixels[prevRow + x])
                sumSq += gx * gx + gy * gy
                count += 1
            }
        }
        return count > 0 ? sumSq / Double(count) : 0
    }
}
