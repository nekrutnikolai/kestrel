import Accelerate
import CoreGraphics
@preconcurrency import CoreML
import Foundation
import OSLog

/// Diagnostic report summarizing `MLComputePlan` Apple Neural Engine placement for a single model part.
public struct ANEPartComputeReport: Hashable, Codable, Sendable {
    public let partIndex: Int
    public let totalOperations: Int
    public let neuralEngineOperations: Int
    public let aneOpFraction: Double

    /// Creates a compute-plan placement report for one split model part.
    ///
    /// Args:
    ///   partIndex: Zero-based part index (`0...3`).
    ///   totalOperations: Total ML program operations or layers inspected in `MLComputePlan`.
    ///   neuralEngineOperations: Count of operations scheduled onto the Apple Neural Engine.
    ///   aneOpFraction: Fraction of operations scheduled onto ANE in `[0, 1]`.
    public init(
        partIndex: Int,
        totalOperations: Int,
        neuralEngineOperations: Int,
        aneOpFraction: Double
    ) {
        self.partIndex = partIndex
        self.totalOperations = totalOperations
        self.neuralEngineOperations = neuralEngineOperations
        self.aneOpFraction = aneOpFraction
    }
}

/// Summary of the loaded 4-part split BioCLIP 2.5 Huge encoder's hardware placement.
public struct BioCLIPComputeSummary: Hashable, Codable, Sendable {
    public let partReports: [ANEPartComputeReport]
    public let overallANEFraction: Double
    public let minimumPartANEFraction: Double
    public let usedGPUFallback: Bool
    public let diagnosticMessage: String?

    /// Creates an aggregate compute-plan summary across all 4 model parts.
    ///
    /// Args:
    ///   partReports: Per-part `MLComputePlan` reports for `part0` through `part3`.
    ///   overallANEFraction: Aggregate fraction of operations assigned to ANE across all parts.
    ///   minimumPartANEFraction: Lowest per-part ANE fraction (checked against `0.95`).
    ///   usedGPUFallback: `true` if macOS demoted ops below 95% ANE and `.cpuAndGPU` fallback was activated.
    ///   diagnosticMessage: Optional human-readable warning describing any fallback.
    public init(
        partReports: [ANEPartComputeReport],
        overallANEFraction: Double,
        minimumPartANEFraction: Double,
        usedGPUFallback: Bool,
        diagnosticMessage: String?
    ) {
        self.partReports = partReports
        self.overallANEFraction = overallANEFraction
        self.minimumPartANEFraction = minimumPartANEFraction
        self.usedGPUFallback = usedGPUFallback
        self.diagnosticMessage = diagnosticMessage
    }
}

/// Stride-aware Core ML `MLMultiArray` memory conversion utilities.
///
/// Note:
///   Core ML `MLMultiArray` buffers on Apple Silicon frequently contain row/plane alignment
///   padding (`arr.strides` larger than tightly packed row-major strides). Never assume
///   `MLMultiArray` storage is contiguous (`docs/research/species-id/code/neural_engine.py:78-83`).
public enum MLMultiArrayStrideUtility {
    /// Copies a tightly packed row-major `[Float]` buffer into a Core ML `MLMultiArray`, honoring `array.strides`.
    ///
    /// Supports both `.float32` and `.float16` destination tensors of arbitrary rank.
    ///
    /// Args:
    ///   source: Tightly packed row-major `Float` values whose count equals the product of `array.shape`.
    ///   array: Destination `MLMultiArray` whose `strides` may include alignment padding.
    ///
    /// Throws:
    ///   `SpeciesIDError.invalidEmbeddingOutput` if element counts do not match or data type is unsupported.
    public static func copyContiguousFloats(_ source: [Float], into array: MLMultiArray) throws {
        let shape = array.shape.map(\.intValue)
        let fallbackStrides = array.strides.map(\.intValue)
        let elementCount = shape.reduce(1, *)
        guard !shape.isEmpty, elementCount == source.count else {
            throw SpeciesIDError.invalidEmbeddingOutput(
                "Input buffer count \(source.count) does not match MLMultiArray shape \(shape) (\(elementCount) elements)."
            )
        }

        let rank = shape.count

        switch array.dataType {
        case .float32:
            try array.withUnsafeMutableBytes { dstRaw, actualStrides in
                guard let rawBase = dstRaw.baseAddress else {
                    throw SpeciesIDError.invalidEmbeddingOutput("MLMultiArray mutable buffer has nil base address.")
                }
                let strides = actualStrides.count == rank ? actualStrides : fallbackStrides
                let isContiguous = isContiguousRowMajor(shape: shape, strides: strides)
                let dst = rawBase.assumingMemoryBound(to: Float.self)
                if isContiguous {
                    source.withUnsafeBufferPointer { srcPtr in
                        guard let src = srcPtr.baseAddress else { return }
                        dst.update(from: src, count: elementCount)
                    }
                } else {
                    var coords = [Int](repeating: 0, count: rank)
                    for flatIndex in 0..<elementCount {
                        var offset = 0
                        for d in 0..<rank {
                            offset += coords[d] * strides[d]
                        }
                        dst[offset] = source[flatIndex]
                        advance(&coords, shape: shape)
                    }
                }
            }
        case .float16:
            try array.withUnsafeMutableBytes { dstRaw, actualStrides in
                guard let rawBase = dstRaw.baseAddress else {
                    throw SpeciesIDError.invalidEmbeddingOutput("MLMultiArray mutable buffer has nil base address.")
                }
                let strides = actualStrides.count == rank ? actualStrides : fallbackStrides
                let isContiguous = isContiguousRowMajor(shape: shape, strides: strides)
                if isContiguous {
                    let convError: vImage_Error = source.withUnsafeBytes { srcRaw in
                        guard let srcBase = srcRaw.baseAddress else { return kvImageNullPointerArgument }
                        var srcBuffer = vImage_Buffer(
                            data: UnsafeMutableRawPointer(mutating: srcBase),
                            height: 1,
                            width: vImagePixelCount(elementCount),
                            rowBytes: elementCount * MemoryLayout<Float>.stride
                        )
                        var dstBuffer = vImage_Buffer(
                            data: rawBase,
                            height: 1,
                            width: vImagePixelCount(elementCount),
                            rowBytes: elementCount * MemoryLayout<Float16>.stride
                        )
                        return vImageConvert_PlanarFtoPlanar16F(&srcBuffer, &dstBuffer, 0)
                    }
                    if convError != kvImageNoError {
                        let dst = rawBase.assumingMemoryBound(to: Float16.self)
                        for flatIndex in 0..<elementCount {
                            dst[flatIndex] = Float16(source[flatIndex])
                        }
                    }
                } else {
                    let dst = rawBase.assumingMemoryBound(to: Float16.self)
                    var coords = [Int](repeating: 0, count: rank)
                    for flatIndex in 0..<elementCount {
                        var offset = 0
                        for d in 0..<rank {
                            offset += coords[d] * strides[d]
                        }
                        dst[offset] = Float16(source[flatIndex])
                        advance(&coords, shape: shape)
                    }
                }
            }
        default:
            throw SpeciesIDError.invalidEmbeddingOutput("Unsupported MLMultiArray input dataType: \(array.dataType.rawValue).")
        }
    }

    /// Reads all logical elements from a Core ML `MLMultiArray` into a contiguous row-major `[Float]` buffer,
    /// strictly honoring `array.strides` for padded Apple Neural Engine / GPU buffers.
    ///
    /// Args:
    ///   array: Source `MLMultiArray` (`.float32` or `.float16`).
    ///
    /// Returns:
    ///   Contiguous row-major `[Float]` containing `product(array.shape)` values.
    ///
    /// Throws:
    ///   `SpeciesIDError.invalidEmbeddingOutput` if the shape is empty or data type is unsupported.
    public static func readContiguousFloats(from array: MLMultiArray) throws -> [Float] {
        let shape = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        let elementCount = shape.reduce(1, *)
        guard !shape.isEmpty, elementCount > 0 else {
            throw SpeciesIDError.invalidEmbeddingOutput("MLMultiArray has empty shape \(shape).")
        }

        let isContiguous = isContiguousRowMajor(shape: shape, strides: strides)
        var result = [Float](repeating: 0, count: elementCount)
        let rank = shape.count

        switch array.dataType {
        case .float32:
            try array.withUnsafeBytes { srcRaw in
                guard let rawBase = srcRaw.baseAddress else {
                    throw SpeciesIDError.invalidEmbeddingOutput("MLMultiArray buffer has nil base address.")
                }
                let src = rawBase.assumingMemoryBound(to: Float.self)
                if isContiguous {
                    result.withUnsafeMutableBufferPointer { dstPtr in
                        guard let dst = dstPtr.baseAddress else { return }
                        dst.update(from: src, count: elementCount)
                    }
                } else {
                    var coords = [Int](repeating: 0, count: rank)
                    for flatIndex in 0..<elementCount {
                        var offset = 0
                        for d in 0..<rank {
                            offset += coords[d] * strides[d]
                        }
                        result[flatIndex] = src[offset]
                        advance(&coords, shape: shape)
                    }
                }
            }
        case .float16:
            try array.withUnsafeBytes { srcRaw in
                guard let rawBase = srcRaw.baseAddress else {
                    throw SpeciesIDError.invalidEmbeddingOutput("MLMultiArray buffer has nil base address.")
                }
                if isContiguous {
                    let convError: vImage_Error = result.withUnsafeMutableBytes { dstRaw in
                        guard let dstBase = dstRaw.baseAddress else { return kvImageNullPointerArgument }
                        var srcBuffer = vImage_Buffer(
                            data: UnsafeMutableRawPointer(mutating: rawBase),
                            height: 1,
                            width: vImagePixelCount(elementCount),
                            rowBytes: elementCount * MemoryLayout<Float16>.stride
                        )
                        var dstBuffer = vImage_Buffer(
                            data: dstBase,
                            height: 1,
                            width: vImagePixelCount(elementCount),
                            rowBytes: elementCount * MemoryLayout<Float>.stride
                        )
                        return vImageConvert_Planar16FtoPlanarF(&srcBuffer, &dstBuffer, 0)
                    }
                    if convError != kvImageNoError {
                        let src = rawBase.assumingMemoryBound(to: Float16.self)
                        for flatIndex in 0..<elementCount {
                            result[flatIndex] = Float(src[flatIndex])
                        }
                    }
                } else {
                    let src = rawBase.assumingMemoryBound(to: Float16.self)
                    var coords = [Int](repeating: 0, count: rank)
                    for flatIndex in 0..<elementCount {
                        var offset = 0
                        for d in 0..<rank {
                            offset += coords[d] * strides[d]
                        }
                        result[flatIndex] = Float(src[offset])
                        advance(&coords, shape: shape)
                    }
                }
            }
        default:
            throw SpeciesIDError.invalidEmbeddingOutput("Unsupported MLMultiArray output dataType: \(array.dataType.rawValue).")
        }

        return result
    }

    /// Copies elements between two `MLMultiArray` instances while honoring both source and destination strides.
    ///
    /// Args:
    ///   source: Source `MLMultiArray` produced by part `k`.
    ///   destination: Destination `MLMultiArray` allocated for part `k + 1`.
    ///
    /// Throws:
    ///   `SpeciesIDError.invalidEmbeddingOutput` if logical shapes differ or data types are unsupported.
    public static func copyStrided(_ source: MLMultiArray, into destination: MLMultiArray) throws {
        let contiguous = try readContiguousFloats(from: source)
        try copyContiguousFloats(contiguous, into: destination)
    }

    private static func isContiguousRowMajor(shape: [Int], strides: [Int]) -> Bool {
        guard shape.count == strides.count else { return false }
        var expectedStride = 1
        for dim in stride(from: shape.count - 1, through: 0, by: -1) {
            if shape[dim] > 1 && strides[dim] != expectedStride {
                return false
            }
            expectedStride *= shape[dim]
        }
        return true
    }

    private static func advance(_ coords: inout [Int], shape: [Int]) {
        var dim = shape.count - 1
        while dim >= 0 {
            coords[dim] += 1
            if coords[dim] < shape[dim] {
                return
            }
            coords[dim] = 0
            dim -= 1
        }
    }
}

/// 4-part split BioCLIP 2.5 Huge (`ViT-H/14`, FP16) Core ML image encoder targeting the Apple Neural Engine.
///
/// Mirrors the empirically validated 4-part Core ML split architecture from
/// `docs/research/species-id/code/neural_engine.py`:
/// 1. Loads `part0.mlmodelc` through `part3.mlmodelc` sequentially with `.cpuAndNeuralEngine` first so Core ML
///    finishes opening/compiling each E5 bundle cleanly without `e5rt` startup races.
/// 2. Inspects `MLComputePlan.load(contentsOf:configuration:)` for each loaded part to verify `>= 95%`
///    of ML Program operations run on the Apple Neural Engine; if ANE loading throws or macOS demotes
///    measured operations below `95%`, logs a diagnostic warning and cleanly reloads all 4 parts with `.cpuAndGPU`.
/// 3. Preprocesses crops to `224 × 224` RGB normalized with OpenAI CLIP mean/std.
/// 4. Honors padded `MLMultiArray.strides` at every tensor boundary and L2-normalizes the final
///    `1024`-d embedding vector using `Accelerate` (`vDSP`).
///
/// Note:
///   Serialized through an `actor` so single-crop batch-1 execution streams cleanly across the ANE
///   without thread contention on `MLModel` instances.
public actor BioCLIPNeuralEngineEncoder {
    /// Number of sequential Core ML model parts for BioCLIP 2.5 Huge.
    public static let partCount: Int = 4
    /// Square spatial resolution required by BioCLIP 2.5 (`224 × 224`).
    public static let inputDimension: Int = 224
    /// Output unit-normalized embedding dimensionality (`1024`).
    public static let embeddingDimension: Int = 1024
    /// Minimum fraction of operations expected on the Apple Neural Engine per part before GPU fallback.
    public static let minimumANEFraction: Double = 0.95

    /// OpenAI CLIP RGB channel mean `(R, G, B)`.
    public static let clipMean: (Float, Float, Float) = (0.48145466, 0.4578275, 0.40821073)
    /// OpenAI CLIP RGB channel standard deviation `(R, G, B)`.
    public static let clipStd: (Float, Float, Float) = (0.26862954, 0.26130258, 0.27577711)

    private static let logger = Logger(subsystem: "com.nekrutnikolai.kestrel", category: "BioCLIPANE")

    /// Directory containing `part0.mlmodelc` ... `part3.mlmodelc`.
    public let modelDirectoryURL: URL
    /// Compute-plan verification summary recorded when the 4 parts were loaded.
    public let computeSummary: BioCLIPComputeSummary

    private let parts: [MLModel]
    private let inputFeatureNames: [String]
    private let outputFeatureNames: [String]
    private var cachedInputArray: MLMultiArray?

    private init(
        modelDirectoryURL: URL,
        parts: [MLModel],
        computeSummary: BioCLIPComputeSummary
    ) {
        self.modelDirectoryURL = modelDirectoryURL
        self.parts = parts
        self.computeSummary = computeSummary
        self.inputFeatureNames = parts.map { model in
            if model.modelDescription.inputDescriptionsByName["x"] != nil {
                return "x"
            }
            return model.modelDescription.inputDescriptionsByName.keys.sorted().first ?? "x"
        }
        self.outputFeatureNames = parts.map { model in
            if model.modelDescription.outputDescriptionsByName["e"] != nil {
                return "e"
            }
            return model.modelDescription.outputDescriptionsByName.keys.sorted().first ?? "e"
        }
    }

    /// Loads and verifies all 4 split BioCLIP 2.5 Core ML model parts from `directoryURL`.
    ///
    /// Mirrors `docs/research/species-id/code/neural_engine.py:48-51`: loads `MLModel(contentsOf:configuration:)`
    /// with `.cpuAndNeuralEngine` FIRST for each part so Core ML opens/compiles the E5 bundle cleanly,
    /// then inspects `MLComputePlan` for that part. Only reloads all 4 parts with `.cpuAndGPU` if loading
    /// with `.cpuAndNeuralEngine` throws OR if measured parts (`totalOperations > 0`) drop below `95%` ANE placement.
    ///
    /// Args:
    ///   directoryURL: Directory containing `part0.mlmodelc` through `part3.mlmodelc`.
    ///
    /// Returns:
    ///   A ready-to-encode `BioCLIPNeuralEngineEncoder` actor instance.
    ///
    /// Throws:
    ///   `SpeciesIDError.missingModelPart` if any part directory is missing, or
    ///   `SpeciesIDError.modelLoadFailed` if Core ML cannot load a part.
    public static func load(from directoryURL: URL) async throws -> BioCLIPNeuralEngineEncoder {
        try Task.checkCancellation()
        let partURLs = try resolvePartURLs(in: directoryURL)
        let aneConfig = MLModelConfiguration()
        aneConfig.computeUnits = .cpuAndNeuralEngine

        var loadedParts: [MLModel] = []
        loadedParts.reserveCapacity(partCount)
        var reports: [ANEPartComputeReport] = []
        reports.reserveCapacity(partCount)
        var aneLoadError: Error?

        for (index, url) in partURLs.enumerated() {
            try Task.checkCancellation()
            do {
                let model = try MLModel(contentsOf: url, configuration: aneConfig)
                loadedParts.append(model)
            } catch {
                aneLoadError = error
                break
            }
            try Task.checkCancellation()
            let report = await inspectANEPlacement(at: url, partIndex: index, configuration: aneConfig)
            reports.append(report)
        }

        let summary = summarizeComputeReports(reports, aneLoadError: aneLoadError)

        if summary.usedGPUFallback {
            let gpuConfig = MLModelConfiguration()
            gpuConfig.computeUnits = .cpuAndGPU
            if let msg = summary.diagnosticMessage {
                logger.warning("\(msg, privacy: .public)")
            }

            loadedParts.removeAll(keepingCapacity: true)
            for (index, url) in partURLs.enumerated() {
                try Task.checkCancellation()
                do {
                    let model = try MLModel(contentsOf: url, configuration: gpuConfig)
                    loadedParts.append(model)
                } catch {
                    throw SpeciesIDError.modelLoadFailed(partIndex: index, reason: error.localizedDescription)
                }
            }
        }

        return BioCLIPNeuralEngineEncoder(
            modelDirectoryURL: directoryURL,
            parts: loadedParts,
            computeSummary: summary
        )
    }

    /// Inspects `MLComputePlan` across `part0.mlmodelc` ... `part3.mlmodelc` without retaining loaded `MLModel`s.
    ///
    /// Uses identical `measuredReports` (`totalOperations > 0`) threshold semantics as `load(from:)`.
    ///
    /// Args:
    ///   directoryURL: Directory containing compiled `part0.mlmodelc` ... `part3.mlmodelc`.
    ///
    /// Returns:
    ///   `BioCLIPComputeSummary` detailing ANE op fractions and whether `.cpuAndGPU` fallback would trigger.
    ///
    /// Throws:
    ///   `SpeciesIDError.missingModelPart` if any part is missing.
    public static func inspectComputeSummary(in directoryURL: URL) async throws -> BioCLIPComputeSummary {
        try Task.checkCancellation()
        let partURLs = try resolvePartURLs(in: directoryURL)
        let aneConfig = MLModelConfiguration()
        aneConfig.computeUnits = .cpuAndNeuralEngine

        var reports: [ANEPartComputeReport] = []
        reports.reserveCapacity(partCount)
        for (index, url) in partURLs.enumerated() {
            try Task.checkCancellation()
            reports.append(await inspectANEPlacement(at: url, partIndex: index, configuration: aneConfig))
        }

        return summarizeComputeReports(reports, aneLoadError: nil)
    }

    private nonisolated static func summarizeComputeReports(
        _ reports: [ANEPartComputeReport],
        aneLoadError: Error?
    ) -> BioCLIPComputeSummary {
        let measuredReports = reports.filter { $0.totalOperations > 0 }
        let totalOps = measuredReports.reduce(0) { $0 + $1.totalOperations }
        let totalANEOps = measuredReports.reduce(0) { $0 + $1.neuralEngineOperations }
        let overallFraction = totalOps > 0 ? Double(totalANEOps) / Double(totalOps) : 0.0
        let minPartFraction = measuredReports.map(\.aneOpFraction).min() ?? 0.0

        // Only trigger `.cpuAndGPU` fallback if `.cpuAndNeuralEngine` loading threw OR measured
        // `MLComputePlan` parts (`totalOperations > 0`) report `minPartFraction < 0.95`.
        let demotedBelowThreshold = !measuredReports.isEmpty && minPartFraction < minimumANEFraction
        let needsGPUFallback = (aneLoadError != nil) || demotedBelowThreshold

        let diagnosticMessage: String?
        if let aneLoadError {
            diagnosticMessage = "ANE MLModel load failed (\(aneLoadError.localizedDescription)); falling back cleanly to .cpuAndGPU."
        } else if demotedBelowThreshold {
            let pct = Int((minPartFraction * 100.0).rounded())
            diagnosticMessage = "Core ML scheduled only \(pct)% of ops on Apple Neural Engine (threshold 95%); falling back cleanly to .cpuAndGPU."
        } else {
            diagnosticMessage = nil
        }

        return BioCLIPComputeSummary(
            partReports: reports,
            overallANEFraction: overallFraction,
            minimumPartANEFraction: minPartFraction,
            usedGPUFallback: needsGPUFallback,
            diagnosticMessage: diagnosticMessage
        )
    }

    /// Encodes a single `CGImage` crop into an L2-normalized `1024`-d BioCLIP 2.5 embedding vector.
    ///
    /// Args:
    ///   cgImage: Input image crop (arbitrary aspect ratio; resized to `224 × 224` RGB).
    ///
    /// Returns:
    ///   Unit-length `1024`-element `[Float]` embedding vector.
    ///
    /// Throws:
    ///   `SpeciesIDError.imagePreprocessingFailed` or `SpeciesIDError.invalidEmbeddingOutput`.
    public func encode(cgImage: CGImage) throws -> [Float] {
        let normalizedNCHW = try Self.preprocess(cgImage: cgImage)
        return try encodeNormalizedTensor(normalizedNCHW)
    }

    /// Encodes multiple crops sequentially (batch-1 streaming for optimal M-series ANE throughput).
    ///
    /// Args:
    ///   crops: Ordered array of `CGImage` crops (e.g., whole frame, center square, and foreground masks).
    ///
    /// Returns:
    ///   Array of unit-length `1024`-d `[Float]` embeddings aligned 1:1 with `crops`.
    ///
    /// Throws:
    ///   `SpeciesIDError` if preprocessing or Core ML inference fails for any crop.
    public func encodeBatch(_ crops: [CGImage]) throws -> [[Float]] {
        var embeddings: [[Float]] = []
        embeddings.reserveCapacity(crops.count)
        for crop in crops {
            try Task.checkCancellation()
            embeddings.append(try encode(cgImage: crop))
        }
        return embeddings
    }

    /// Runs a pre-normalized `(1, 3, 224, 224)` NCHW `[Float]` tensor through `part0` → `part3`
    /// and L2-normalizes the resulting `1024`-d embedding via `Accelerate` (`vDSP`).
    ///
    /// Args:
    ///   normalizedNCHW: Contiguous `3 * 224 * 224` `[Float]` array normalized with OpenAI CLIP mean/std.
    ///
    /// Returns:
    ///   Unit-length `1024`-d `[Float]` embedding.
    ///
    /// Throws:
    ///   `SpeciesIDError.invalidEmbeddingOutput` if Core ML fails or outputs non-finite values.
    public func encodeNormalizedTensor(_ normalizedNCHW: [Float]) throws -> [Float] {
        let expectedCount = 3 * Self.inputDimension * Self.inputDimension
        guard normalizedNCHW.count == expectedCount else {
            throw SpeciesIDError.imagePreprocessingFailed(
                "Expected \(expectedCount) input floats (1x3x224x224), got \(normalizedNCHW.count)."
            )
        }

        let firstInputDesc = parts[0].modelDescription.inputDescriptionsByName[inputFeatureNames[0]]
        let inputDataType = firstInputDesc?.multiArrayConstraint?.dataType ?? .float32
        let resolvedInputType: MLMultiArrayDataType = (inputDataType == .float16) ? .float16 : .float32

        let initialArray: MLMultiArray
        if let existing = cachedInputArray, existing.dataType == resolvedInputType {
            initialArray = existing
        } else {
            let inputShape: [NSNumber] = [1, 3, NSNumber(value: Self.inputDimension), NSNumber(value: Self.inputDimension)]
            do {
                let created = try MLMultiArray(shape: inputShape, dataType: resolvedInputType)
                cachedInputArray = created
                initialArray = created
            } catch {
                throw SpeciesIDError.invalidEmbeddingOutput("Failed to allocate input MLMultiArray: \(error.localizedDescription)")
            }
        }

        try MLMultiArrayStrideUtility.copyContiguousFloats(normalizedNCHW, into: initialArray)

        var activeArray: MLMultiArray? = initialArray
        for (index, model) in parts.enumerated() {
            let inName = inputFeatureNames[index]
            let outName = outputFeatureNames[index]
            guard let stepInput = activeArray else {
                throw SpeciesIDError.invalidEmbeddingOutput("Missing intermediate MLMultiArray before part \(index).")
            }
            activeArray = nil

            activeArray = try autoreleasepool {
                var currentArray = stepInput
                // Ensure intermediate array matches next part's expected dataType, copying stride-safely if needed.
                if let expectedType = model.modelDescription.inputDescriptionsByName[inName]?.multiArrayConstraint?.dataType,
                   expectedType != currentArray.dataType,
                   expectedType == .float32 || expectedType == .float16 {
                    let converted = try MLMultiArray(shape: currentArray.shape, dataType: expectedType)
                    try MLMultiArrayStrideUtility.copyStrided(currentArray, into: converted)
                    currentArray = converted
                }

                let provider: MLDictionaryFeatureProvider
                let output: MLFeatureProvider
                do {
                    provider = try MLDictionaryFeatureProvider(dictionary: [inName: MLFeatureValue(multiArray: currentArray)])
                    output = try model.prediction(from: provider)
                } catch {
                    throw SpeciesIDError.invalidEmbeddingOutput(
                        "Core ML prediction failed at part \(index): \(error.localizedDescription)"
                    )
                }

                guard let nextArray = output.featureValue(for: outName)?.multiArrayValue else {
                    throw SpeciesIDError.invalidEmbeddingOutput(
                        "Part \(index) did not return MLMultiArray for output '\(outName)'."
                    )
                }
                return nextArray
            }
        }

        let rawEmbedding: [Float] = try autoreleasepool {
            guard let finalArray = activeArray else {
                throw SpeciesIDError.invalidEmbeddingOutput("Missing output MLMultiArray after final model part.")
            }
            activeArray = nil
            return try MLMultiArrayStrideUtility.readContiguousFloats(from: finalArray)
        }
        guard rawEmbedding.count == Self.embeddingDimension else {
            throw SpeciesIDError.invalidEmbeddingOutput(
                "Expected \(Self.embeddingDimension)-d embedding, received \(rawEmbedding.count) elements."
            )
        }

        return try Self.l2Normalize(rawEmbedding)
    }

    /// Resizes `cgImage` to `224 × 224` sRGB and normalizes pixel values into NCHW `[Float]`
    /// using OpenAI CLIP mean `(0.48145466, 0.4578275, 0.40821073)` and std `(0.26862954, 0.26130258, 0.27577711)`.
    ///
    /// Args:
    ///   cgImage: Source `CGImage` crop.
    ///
    /// Returns:
    ///   Tightly packed NCHW `[Float]` of length `3 * 224 * 224`.
    ///
    /// Throws:
    ///   `SpeciesIDError.imagePreprocessingFailed` if the graphics context cannot be created.
    public static func preprocess(cgImage: CGImage) throws -> [Float] {
        let size = inputDimension
        let pixelCount = size * size
        var rgba = [UInt8](repeating: 0, count: pixelCount * 4)

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: &rgba,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw SpeciesIDError.imagePreprocessingFailed("Could not allocate 224x224 sRGB CGContext.")
        }

        context.interpolationQuality = .high
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        var nchw = [Float](repeating: 0, count: 3 * pixelCount)
        let inv255: Float = 1.0 / 255.0
        let invStdR = 1.0 / clipStd.0
        let invStdG = 1.0 / clipStd.1
        let invStdB = 1.0 / clipStd.2
        let meanR = clipMean.0
        let meanG = clipMean.1
        let meanB = clipMean.2

        let gPlaneOffset = pixelCount
        let bPlaneOffset = 2 * pixelCount

        rgba.withUnsafeBufferPointer { srcPtr in
            guard let src = srcPtr.baseAddress else { return }
            nchw.withUnsafeMutableBufferPointer { dstPtr in
                guard let dst = dstPtr.baseAddress else { return }
                for i in 0..<pixelCount {
                    let base = i * 4
                    dst[i] = (Float(src[base]) * inv255 - meanR) * invStdR
                    dst[gPlaneOffset + i] = (Float(src[base + 1]) * inv255 - meanG) * invStdG
                    dst[bPlaneOffset + i] = (Float(src[base + 2]) * inv255 - meanB) * invStdB
                }
            }
        }

        return nchw
    }

    /// L2-normalizes an embedding vector using `Accelerate` (`vDSP`).
    ///
    /// Args:
    ///   vector: Input `[Float]` embedding vector.
    ///
    /// Returns:
    ///   Unit-length `[Float]` embedding vector.
    ///
    /// Throws:
    ///   `SpeciesIDError.invalidEmbeddingOutput` if the vector is empty or has a zero/non-finite norm.
    public static func l2Normalize(_ vector: [Float]) throws -> [Float] {
        guard !vector.isEmpty else {
            throw SpeciesIDError.invalidEmbeddingOutput("Cannot L2-normalize an empty vector.")
        }

        var sumSquares: Float = 0
        vDSP_svesq(vector, 1, &sumSquares, vDSP_Length(vector.count))
        let norm = sqrt(sumSquares)

        guard norm.isFinite, norm > 0 else {
            throw SpeciesIDError.invalidEmbeddingOutput("Embedding norm is invalid (\(norm)).")
        }

        var normalized = [Float](repeating: 0, count: vector.count)
        var divisor = norm
        vDSP_vsdiv(vector, 1, &divisor, &normalized, 1, vDSP_Length(vector.count))
        return normalized
    }

    // MARK: - Private Helpers

    private static func resolvePartURLs(in directoryURL: URL) throws -> [URL] {
        let fm = FileManager.default
        var urls: [URL] = []
        urls.reserveCapacity(partCount)

        for k in 0..<partCount {
            let compiledURL = directoryURL.appendingPathComponent("part\(k).mlmodelc", isDirectory: true)
            if fm.fileExists(atPath: compiledURL.path) {
                urls.append(compiledURL)
            } else {
                throw SpeciesIDError.missingModelPart(partIndex: k, expectedPath: compiledURL.path)
            }
        }
        return urls
    }

    /// Inspects `MLComputePlan` in a `nonisolated` async context so non-`Sendable` `MLComputePlan`
    /// never crosses an actor boundary under Swift 6 strict concurrency.
    private nonisolated static func inspectANEPlacement(
        at url: URL,
        partIndex: Int,
        configuration: MLModelConfiguration
    ) async -> ANEPartComputeReport {
        for attempt in 0..<2 {
            do {
                let plan = try await MLComputePlan.load(contentsOf: url, configuration: configuration)
                var totalOps = 0
                var aneOps = 0
                tallyOperations(in: plan.modelStructure, plan: plan, totalOps: &totalOps, aneOps: &aneOps)
                let fraction = totalOps > 0 ? Double(aneOps) / Double(totalOps) : 0.0
                return ANEPartComputeReport(
                    partIndex: partIndex,
                    totalOperations: totalOps,
                    neuralEngineOperations: aneOps,
                    aneOpFraction: fraction
                )
            } catch {
                if attempt == 0 {
                    try? await Task.sleep(for: .milliseconds(60))
                    continue
                }
                logger.warning("MLComputePlan analytics probe skipped for part \(partIndex): \(error.localizedDescription, privacy: .public)")
            }
        }
        return ANEPartComputeReport(
            partIndex: partIndex,
            totalOperations: 0,
            neuralEngineOperations: 0,
            aneOpFraction: 0.0
        )
    }

    private nonisolated static func tallyOperations(
        in structure: MLModelStructure,
        plan: MLComputePlan,
        totalOps: inout Int,
        aneOps: inout Int
    ) {
        switch structure {
        case .program(let program):
            for function in program.functions.values {
                tallyBlock(function.block, plan: plan, totalOps: &totalOps, aneOps: &aneOps)
            }
        case .neuralNetwork(let neuralNetwork):
            for layer in neuralNetwork.layers {
                if let usage = plan.deviceUsage(for: layer) {
                    totalOps += 1
                    if case .neuralEngine = usage.preferred {
                        aneOps += 1
                    }
                }
            }
        case .pipeline(let pipeline):
            for subModel in pipeline.subModels {
                tallyOperations(in: subModel, plan: plan, totalOps: &totalOps, aneOps: &aneOps)
            }
        case .unsupported:
            break
        @unknown default:
            break
        }
    }

    private nonisolated static func tallyBlock(
        _ block: MLModelStructure.Program.Block,
        plan: MLComputePlan,
        totalOps: inout Int,
        aneOps: inout Int
    ) {
        for operation in block.operations {
            if let usage = plan.deviceUsage(for: operation) {
                totalOps += 1
                if case .neuralEngine = usage.preferred {
                    aneOps += 1
                }
            }
            for nestedBlock in operation.blocks {
                tallyBlock(nestedBlock, plan: plan, totalOps: &totalOps, aneOps: &aneOps)
            }
        }
    }
}
