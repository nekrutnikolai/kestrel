import CoreGraphics
import CoreVideo
import Foundation
import KestrelCore
import Vision

/// Normalized crop and source metadata generated for multi-crop wildlife inference.
public struct ExtractedSpeciesCrop: @unchecked Sendable {
    /// Origin label describing how the crop was generated (e.g., `"whole"`, `"center"`, `"foreground"`, `"saliency"`).
    public let source: String
    /// Top-left normalized bounding rect in `[0, 1] × [0, 1]` relative to the source image (padded with `0.15` context margin for BioCLIP accuracy).
    public let normalizedRect: CGRect
    /// Cropped `CGImage` ready for `224 × 224` BioCLIP encoding.
    public let image: CGImage
    /// Tight, lightly padded (`0.03` margin) top-left normalized bounding box for Loupe subject highlighting (`nil` for `"whole"` and `"center"`).
    public let tightSubjectBox: NormalizedBoundingBox?

    /// Creates an extracted crop record.
    ///
    /// Args:
    ///   source: Crop origin label.
    ///   normalizedRect: Top-left normalized crop bounds in `[0, 1]`.
    ///   image: Cropped `CGImage`.
    ///   tightSubjectBox: Optional tight (`0.03` margin) normalized display bounding box around a detected subject.
    public init(
        source: String,
        normalizedRect: CGRect,
        image: CGImage,
        tightSubjectBox: NormalizedBoundingBox? = nil
    ) {
        self.source = source
        self.normalizedRect = normalizedRect
        self.image = image
        self.tightSubjectBox = tightSubjectBox
    }
}

/// Coarse Apple Vision classification signals used for domestic-dog gating, non-wildlife checks, and Tier-0 fallback.
public struct VisionWildlifeSignals: Hashable, Sendable {
    /// Top `VNClassifyImageRequest` labels sorted by descending confidence.
    public let labels: [SceneClassification]
    /// Highest domestic dog label confidence (`dog`, `puppy`, `canine_pet`, etc.).
    public let dogConfidence: Float
    /// Highest wild canid label confidence (`wolf`, `coyote`, `fox`, etc.).
    public let wildCanidConfidence: Float
    /// `true` when domestic `dog` confidence is high and outweighs wild canids (`docs/research/species-id/README.md:94`).
    public let isLikelyDomesticDog: Bool
    /// `true` when the scene strongly appears to be non-wildlife (buildings, vehicles, human portraits with negligible fauna/flora).
    public let isLikelyNonWildlife: Bool
    /// Optional human-readable diagnostic summary of the Vision signals.
    public let diagnosticSummary: String?

    /// Creates a Vision wildlife signal summary.
    ///
    /// Args:
    ///   labels: Coarse Vision labels sorted by descending confidence.
    ///   dogConfidence: Highest domestic dog confidence in `[0, 1]`.
    ///   wildCanidConfidence: Highest wild canid confidence in `[0, 1]`.
    ///   isLikelyDomesticDog: Whether the domestic-dog gate triggered.
    ///   isLikelyNonWildlife: Whether strong non-wildlife scene indicators dominate.
    ///   diagnosticSummary: Optional diagnostic text.
    public init(
        labels: [SceneClassification],
        dogConfidence: Float,
        wildCanidConfidence: Float,
        isLikelyDomesticDog: Bool,
        isLikelyNonWildlife: Bool,
        diagnosticSummary: String? = nil
    ) {
        self.labels = labels
        self.dogConfidence = dogConfidence
        self.wildCanidConfidence = wildCanidConfidence
        self.isLikelyDomesticDog = isLikelyDomesticDog
        self.isLikelyNonWildlife = isLikelyNonWildlife
        self.diagnosticSummary = diagnosticSummary
    }
}

/// Effective geographic fix resolved directly from an asset or recovered from a nearby neighbor within `±2 hours`.
public struct ResolvedSpeciesLocation: Hashable, Sendable {
    /// Source of the resolved coordinates.
    public enum Source: String, Sendable {
        case directAsset
        case neighborRecovered
        case unavailable
    }

    public let latitude: Double?
    public let longitude: Double?
    public let source: Source
    /// `true` if the asset itself had a GPS fix that was ignored due to `> 24 h` stale timestamp drift.
    public let ignoredStaleAssetGPS: Bool
    /// Absolute time difference in seconds to the donor neighbor when `source == .neighborRecovered`.
    public let neighborDeltaSeconds: TimeInterval?

    /// Whether usable coordinates were resolved.
    public var hasCoordinates: Bool {
        latitude != nil && longitude != nil
    }

    /// Creates a resolved location record.
    ///
    /// Args:
    ///   latitude: Valid WGS-84 latitude in degrees, or `nil`.
    ///   longitude: Valid WGS-84 longitude in degrees, or `nil`.
    ///   source: Whether the fix came directly from the asset, a ±2h neighbor, or is unavailable.
    ///   ignoredStaleAssetGPS: `true` when the asset's own GPS fix was discarded due to >24h staleness.
    ///   neighborDeltaSeconds: Optional time delta to the neighbor asset that provided the recovered fix.
    public init(
        latitude: Double?,
        longitude: Double?,
        source: Source,
        ignoredStaleAssetGPS: Bool = false,
        neighborDeltaSeconds: TimeInterval? = nil
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.source = source
        self.ignoredStaleAssetGPS = ignoredStaleAssetGPS
        self.neighborDeltaSeconds = neighborDeltaSeconds
    }
}

/// Combined single-pass Apple Vision extraction payload containing coarse wildlife/dog signals,
/// detected subject bounding boxes, and the extracted multi-crop ensemble.
public struct CombinedVisionSignalsAndCrops: @unchecked Sendable {
    /// Coarse Apple Vision classification signals (`VNClassifyImageRequest`).
    public let signals: VisionWildlifeSignals
    /// Normalized top-left foreground instance bounding boxes (`VNGenerateForegroundInstanceMaskRequest`).
    public let foregroundBoxes: [CGRect]
    /// Normalized top-left objectness saliency bounding boxes (`VNGenerateObjectnessBasedSaliencyImageRequest`).
    public let saliencyBoxes: [CGRect]
    /// Ordered 2-to-6 multi-crop ensemble ready for `224 × 224` BioCLIP encoding.
    public let crops: [ExtractedSpeciesCrop]

    /// Creates a combined Vision signal and crop extraction container.
    ///
    /// Args:
    ///   signals: Coarse Vision classification and domestic-dog/non-wildlife gate signals.
    ///   foregroundBoxes: Detected foreground subject bounding rects in top-left normalized `[0, 1]` coordinates.
    ///   saliencyBoxes: Detected objectness saliency rects in top-left normalized `[0, 1]` coordinates.
    ///   crops: Assembled multi-crop ensemble (whole + center square + up to 4 expanded subject crops).
    public init(
        signals: VisionWildlifeSignals,
        foregroundBoxes: [CGRect],
        saliencyBoxes: [CGRect],
        crops: [ExtractedSpeciesCrop]
    ) {
        self.signals = signals
        self.foregroundBoxes = foregroundBoxes
        self.saliencyBoxes = saliencyBoxes
        self.crops = crops
    }
}

/// Multi-crop wildlife subject extractor, Vision domestic-dog gate, neighbor GPS recovery,
/// and honest Tier-0 Vision fallback when no offline BioCLIP 2.5 pack is installed.
public struct SpeciesCropExtractor: Sendable {
    /// Maximum number of foreground/saliency subject crops added alongside whole-image and center crops.
    public static let maxSubjectCrops: Int = 4
    /// Relative expansion margin (`15%`) applied to detected foreground/salient bounding boxes for `224 × 224` BioCLIP crops.
    public static let cropMarginFraction: CGFloat = 0.15
    /// Tight relative expansion margin (`3%`) applied to raw detected subject boxes for Loupe display overlays.
    public static let tightDisplayBoxMarginFraction: CGFloat = 0.03
    /// Intersection-over-Union threshold (`0.70`) above which overlapping subject candidates are deduplicated.
    public static let duplicateSubjectIoUThreshold: CGFloat = 0.70
    /// Maximum temporal window (`±2 hours`) for recovering missing GPS coordinates from neighbor assets.
    public static let neighborGPSWindowSeconds: TimeInterval = 7_200

    /// Creates a stateless `SpeciesCropExtractor`.
    public init() {}

    /// Extracts the empirical multi-crop ensemble from `cgImage`:
    /// whole frame + center square crop + up to 4 subject crops from
    /// `VNGenerateForegroundInstanceMaskRequest` and `VNGenerateObjectnessBasedSaliencyImageRequest`
    /// with `margin = 0.15` (`docs/research/species-id/README.md`).
    ///
    /// Args:
    ///   cgImage: Input preview or full-resolution `CGImage`.
    ///
    /// Returns:
    ///   Ordered list of 2 to 6 `ExtractedSpeciesCrop` values (always starting with whole and center square).
    public func extractMultiCrops(from cgImage: CGImage) -> [ExtractedSpeciesCrop] {
        let foregroundBoxes = extractForegroundInstanceBoxes(from: cgImage)
        let salientBoxes = foregroundBoxes.count < Self.maxSubjectCrops
            ? extractObjectnessSaliencyBoxes(from: cgImage)
            : []
        return Self.assembleMultiCrops(
            from: cgImage,
            foregroundBoxes: foregroundBoxes,
            saliencyBoxes: salientBoxes
        )
    }

    /// Performs `[VNClassifyImageRequest, VNGenerateForegroundInstanceMaskRequest, VNGenerateObjectnessBasedSaliencyImageRequest]`
    /// in a single shared `VNImageRequestHandler(cgImage:options:)` pass so image decoding and ANE preprocessing
    /// run once per photo when an offline BioCLIP pack is active.
    ///
    /// Note:
    ///   Falls back gracefully per-request on the same `VNImageRequestHandler` if any single Vision request
    ///   throws in headless CI or sandboxed environments.
    ///
    /// Args:
    ///   cgImage: Input preview or full-resolution `CGImage`.
    ///
    /// Returns:
    ///   `CombinedVisionSignalsAndCrops` containing `VisionWildlifeSignals`, foreground/saliency boxes, and multi-crops.
    public func extractAllSignalsAndBoxes(in cgImage: CGImage) -> CombinedVisionSignalsAndCrops {
        let (signals, foregroundBoxes, saliencyBoxes) = autoreleasepool {
            let classifyRequest = VNClassifyImageRequest()
            let foregroundRequest = VNGenerateForegroundInstanceMaskRequest()
            let saliencyRequest = VNGenerateObjectnessBasedSaliencyImageRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])

            do {
                try handler.perform([classifyRequest, foregroundRequest, saliencyRequest])
            } catch {
                if classifyRequest.results == nil {
                    try? handler.perform([classifyRequest])
                }
                if foregroundRequest.results == nil {
                    try? handler.perform([foregroundRequest])
                }
                if saliencyRequest.results == nil {
                    try? handler.perform([saliencyRequest])
                }
            }

            let parsedSignals = Self.parseClassifyObservations(classifyRequest.results)
            let parsedForeground = Self.parseForegroundBoxes(from: foregroundRequest.results?.first, handler: handler)
            let parsedSaliency = Self.parseSaliencyBoxes(from: saliencyRequest.results?.first)
            return (parsedSignals, parsedForeground, parsedSaliency)
        }

        let crops = Self.assembleMultiCrops(
            from: cgImage,
            foregroundBoxes: foregroundBoxes,
            saliencyBoxes: saliencyBoxes
        )

        return CombinedVisionSignalsAndCrops(
            signals: signals,
            foregroundBoxes: foregroundBoxes,
            saliencyBoxes: saliencyBoxes,
            crops: crops
        )
    }

    /// Returns the single best tight subject crop for online verification or thumbnail preview.
    ///
    /// Args:
    ///   cgImage: Source image.
    ///
    /// Returns:
    ///   Best foreground/salient crop if available, falling back to center square or whole image.
    public func extractPrimarySubjectCrop(from cgImage: CGImage) -> CGImage {
        let crops = extractMultiCrops(from: cgImage)
        if let subject = crops.first(where: { $0.source == "foreground" || $0.source == "saliency" }) {
            return subject.image
        }
        return crops.first(where: { $0.source == "center" })?.image ?? cgImage
    }

    /// Detects a tight primary subject bounding box in `cgImage` using Apple Vision's `VNRecognizeAnimalsRequest`,
    /// `VNGenerateForegroundInstanceMaskRequest`, and `VNGenerateObjectnessBasedSaliencyImageRequest`
    /// (with per-request fallback for headless/sandboxed environments).
    ///
    /// Prefers direct animal detections (`VNRecognizeAnimalsRequest`) and tight salient foreground subjects
    /// (`0.01 ... 0.80` frame area, lightly expanded by `0.03` margin) over near-full-frame background masks,
    /// falling back to `NormalizedBoundingBox(x: 0.20, y: 0.18, width: 0.60, height: 0.64)` on synthetic frames.
    ///
    /// Args:
    ///   cgImage: Input preview or full-resolution `CGImage`.
    ///
    /// Returns:
    ///   Top-left normalized `[0, 1]` bounding box for the primary detected subject.
    public func detectPrimarySubjectBoundingBox(in cgImage: CGImage) -> NormalizedBoundingBox? {
        autoreleasepool {
            let animalRequest = VNRecognizeAnimalsRequest()
            let foregroundRequest = VNGenerateForegroundInstanceMaskRequest()
            let saliencyRequest = VNGenerateObjectnessBasedSaliencyImageRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])

            do {
                try handler.perform([animalRequest, foregroundRequest, saliencyRequest])
            } catch {
                if animalRequest.results == nil {
                    try? handler.perform([animalRequest])
                }
                if foregroundRequest.results == nil {
                    try? handler.perform([foregroundRequest])
                }
                if saliencyRequest.results == nil {
                    try? handler.perform([saliencyRequest])
                }
            }

            let animalBoxes = Self.parseAnimalBoxes(from: animalRequest.results)
            let foregroundBoxes = Self.parseForegroundBoxes(from: foregroundRequest.results?.first, handler: handler)
            let saliencyBoxes = Self.parseSaliencyBoxes(from: saliencyRequest.results?.first)
            return Self.selectPrimarySubjectBoundingBox(
                animalBoxes: animalBoxes,
                foregroundBoxes: foregroundBoxes,
                saliencyBoxes: saliencyBoxes
            )
        }
    }

    /// Evaluates Apple Vision `VNClassifyImageRequest` to derive the domestic-dog gate
    /// and non-wildlife/coarse taxonomic signals.
    ///
    /// Args:
    ///   cgImage: Source image to analyze on the Apple Neural Engine.
    ///
    /// Returns:
    ///   `VisionWildlifeSignals` containing top labels, domestic-dog gate status, and non-wildlife flag.
    public func analyzeVisionSignals(in cgImage: CGImage) -> VisionWildlifeSignals {
        autoreleasepool {
            let request = VNClassifyImageRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            guard (try? handler.perform([request])) != nil else {
                return Self.parseClassifyObservations(nil)
            }
            return Self.parseClassifyObservations(request.results)
        }
    }

    /// Pure evaluator transforming `VNClassifyImageRequest` labels into domestic-dog and non-wildlife gates.
    ///
    /// Args:
    ///   labels: Coarse Vision labels (lowercase or mixed case) with confidences in `[0, 1]`.
    ///
    /// Returns:
    ///   `VisionWildlifeSignals` with deterministic gate flags.
    public static func evaluateVisionSignals(from labels: [SceneClassification]) -> VisionWildlifeSignals {
        let normalized = labels
            .map { SceneClassification(identifier: $0.identifier.lowercased(), confidence: $0.confidence) }
            .sorted { $0.confidence > $1.confidence }

        let dogKeywords: Set<String> = [
            "dog", "puppy", "domestic_dog", "pet", "hound", "retriever", "terrier", "shepherd_dog", "spaniel", "poodle", "bulldog"
        ]
        let wildCanidKeywords: Set<String> = [
            "wolf", "gray_wolf", "grey_wolf", "timber_wolf", "coyote", "fox", "red_fox", "jackal", "dingo", "wild_dog"
        ]
        let wildlifeKeywords: Set<String> = [
            "bird", "mammal", "wildlife", "animal", "insect", "butterfly", "moth", "bee", "beetle", "dragonfly", "spider",
            "reptile", "lizard", "snake", "turtle", "tortoise", "crocodile", "alligator", "amphibian", "frog", "toad", "salamander",
            "fish", "marine_invertebrates", "plant", "flower", "tree", "cactus", "fern", "moss", "fungus", "mushroom",
            "raptor", "owl", "hawk", "eagle", "duck", "waterfowl", "deer", "bear", "squirrel", "rabbit", "hare", "rodent",
            "fox", "wolf", "coyote", "cat", "dog", "horse", "elk", "moose", "bison", "seal", "whale", "dolphin"
        ]
        let nonWildlifeKeywords: Set<String> = [
            "building", "architecture", "skyscraper", "house", "interior", "room", "furniture",
            "vehicle", "car", "automobile", "truck", "airplane", "train", "boat",
            "person", "people", "human", "portrait", "crowd", "selfie", "document", "text", "screen", "screenshot", "food"
        ]

        var dogConf: Float = 0
        var wildCanidConf: Float = 0
        var wildlifeConf: Float = 0
        var nonWildlifeConf: Float = 0

        for label in normalized {
            let id = label.identifier
            if id == "dog" || dogKeywords.contains(id) || (id.contains("dog") && !id.contains("wild") && !id.contains("prairie")) {
                dogConf = max(dogConf, label.confidence)
            }
            if wildCanidKeywords.contains(id) || id.contains("wolf") || id.contains("coyote") || id.contains("fox") {
                wildCanidConf = max(wildCanidConf, label.confidence)
            }
            if wildlifeKeywords.contains(id) {
                wildlifeConf = max(wildlifeConf, label.confidence)
            }
            if nonWildlifeKeywords.contains(id) {
                nonWildlifeConf = max(nonWildlifeConf, label.confidence)
            }
        }

        // Domestic-dog gate: high `dog` confidence outweighing wild canids prevents wolf mislabeling.
        let isDomesticDog = (dogConf >= 0.45 && dogConf > wildCanidConf + 0.10)
            || (dogConf >= 0.65 && dogConf > wildCanidConf)

        let isNonWildlife = nonWildlifeConf >= 0.70 && wildlifeConf < 0.20

        var notes: [String] = []
        if isDomesticDog {
            notes.append(String(format: "Vision domestic-dog gate active (dog %.0f%% vs wild canid %.0f%%).", dogConf * 100, wildCanidConf * 100))
        }
        if isNonWildlife {
            notes.append("Vision detected a predominantly non-wildlife scene.")
        }

        return VisionWildlifeSignals(
            labels: normalized,
            dogConfidence: dogConf,
            wildCanidConfidence: wildCanidConf,
            isLikelyDomesticDog: isDomesticDog,
            isLikelyNonWildlife: isNonWildlife,
            diagnosticSummary: notes.isEmpty ? nil : notes.joined(separator: " ")
        )
    }

    /// Resolves effective GPS coordinates for `asset`, ignoring stale fixes (`hasLikelyStaleGPSFix` > 24h)
    /// and recovering missing/stale coordinates from `neighborAssets` captured within `±2 hours`.
    ///
    /// Args:
    ///   asset: Target photo asset.
    ///   neighborAssets: Neighboring assets from the same shoot/album.
    ///
    /// Returns:
    ///   `ResolvedSpeciesLocation` describing the effective coordinates and provenance.
    public static func resolveEffectiveLocation(
        for asset: PhotoAsset,
        neighborAssets: [PhotoAsset]
    ) -> ResolvedSpeciesLocation {
        let assetHasCoords = asset.metadata.latitude != nil && asset.metadata.longitude != nil
        let assetIsStale = asset.metadata.hasLikelyStaleGPSFix

        if assetHasCoords, !assetIsStale,
           let lat = asset.metadata.latitude,
           let lon = asset.metadata.longitude,
           isValidCoordinate(latitude: lat, longitude: lon) {
            return ResolvedSpeciesLocation(
                latitude: lat,
                longitude: lon,
                source: .directAsset,
                ignoredStaleAssetGPS: false
            )
        }

        // Attempt recovery from the temporally closest valid neighbor within ±2 hours.
        if let captureDate = asset.metadata.captureDate {
            var bestNeighbor: (lat: Double, lon: Double, delta: TimeInterval)?
            for neighbor in neighborAssets where neighbor.id != asset.id {
                guard !neighbor.metadata.hasLikelyStaleGPSFix,
                      let nLat = neighbor.metadata.latitude,
                      let nLon = neighbor.metadata.longitude,
                      isValidCoordinate(latitude: nLat, longitude: nLon),
                      let nDate = neighbor.metadata.captureDate else {
                    continue
                }
                let delta = abs(captureDate.timeIntervalSince(nDate))
                guard delta <= neighborGPSWindowSeconds else { continue }
                if let currentBest = bestNeighbor {
                    if delta < currentBest.delta {
                        bestNeighbor = (nLat, nLon, delta)
                    }
                } else {
                    bestNeighbor = (nLat, nLon, delta)
                }
            }

            if let recovered = bestNeighbor {
                return ResolvedSpeciesLocation(
                    latitude: recovered.lat,
                    longitude: recovered.lon,
                    source: .neighborRecovered,
                    ignoredStaleAssetGPS: assetHasCoords && assetIsStale,
                    neighborDeltaSeconds: recovered.delta
                )
            }
        }

        return ResolvedSpeciesLocation(
            latitude: nil,
            longitude: nil,
            source: .unavailable,
            ignoredStaleAssetGPS: assetHasCoords && assetIsStale
        )
    }

    /// Produces an honest Tier-0 coarse taxonomic prediction using only Apple Vision when no
    /// 1.2 GB BioCLIP 2.5 model pack is installed yet.
    ///
    /// Note:
    ///   Explicitly reports `.classRank` or `.kingdom` and NEVER fabricates species-level names.
    ///   Includes a diagnostic note prompting the user to install or import the BioCLIP 2.5 pack in Settings.
    ///
    /// Args:
    ///   signals: Vision classification signals from `analyzeVisionSignals(in:)`.
    ///   location: Resolved location context (appends stale-GPS or recovered-GPS note if applicable).
    ///   subjectBoundingBox: Optional primary tight subject bounding box attached only when `primary.isWildlife == true`.
    ///
    /// Returns:
    ///   Coarse `SpeciesPrediction` at `.classRank` or `.kingdom`.
    public static func makeTier0FallbackPrediction(
        signals: VisionWildlifeSignals,
        location: ResolvedSpeciesLocation,
        subjectBoundingBox: NormalizedBoundingBox? = nil
    ) -> SpeciesPrediction {
        struct CoarseBucket {
            let commonName: String
            let scientificName: String
            let taxonomicGroup: String
            let rank: TaxonomicRank
            let keywords: Set<String>
        }

        let buckets: [CoarseBucket] = [
            CoarseBucket(
                commonName: "Bird (Coarse Vision Group)",
                scientificName: "Aves",
                taxonomicGroup: "Birds",
                rank: .classRank,
                keywords: ["bird", "raptor", "owl", "hawk", "eagle", "waterfowl", "duck", "goose", "gull", "heron", "sparrow", "crow", "hummingbird", "woodpecker", "parrot", "pigeon", "songbird", "seabird", "shorebird", "feather"]
            ),
            CoarseBucket(
                commonName: "Mammal (Coarse Vision Group)",
                scientificName: "Mammalia",
                taxonomicGroup: "Mammals",
                rank: .classRank,
                keywords: ["mammal", "dog", "cat", "wolf", "fox", "coyote", "deer", "bear", "squirrel", "rabbit", "hare", "rodent", "elk", "moose", "bison", "horse", "seal", "whale", "dolphin", "bat", "monkey", "primate", "feline", "canine", "wildlife", "fur"]
            ),
            CoarseBucket(
                commonName: "Insect (Coarse Vision Group)",
                scientificName: "Insecta",
                taxonomicGroup: "Insects",
                rank: .classRank,
                keywords: ["insect", "butterfly", "moth", "bee", "wasp", "beetle", "dragonfly", "damselfly", "ant", "grasshopper", "cricket", "mantis", "fly", "mosquito", "ladybug", "bug", "caterpillar", "arthropod"]
            ),
            CoarseBucket(
                commonName: "Reptile (Coarse Vision Group)",
                scientificName: "Reptilia",
                taxonomicGroup: "Reptiles",
                rank: .classRank,
                keywords: ["reptile", "lizard", "snake", "turtle", "tortoise", "gecko", "iguana", "chameleon", "crocodile", "alligator"]
            ),
            CoarseBucket(
                commonName: "Amphibian (Coarse Vision Group)",
                scientificName: "Amphibia",
                taxonomicGroup: "Amphibians",
                rank: .classRank,
                keywords: ["amphibian", "frog", "toad", "salamander", "newt"]
            ),
            CoarseBucket(
                commonName: "Ray-Finned Fish (Coarse Vision Group)",
                scientificName: "Actinopterygii",
                taxonomicGroup: "Fish",
                rank: .classRank,
                keywords: ["fish", "goldfish", "trout", "salmon", "shark", "ray", "marine_life"]
            ),
            CoarseBucket(
                commonName: "Flora / Plant (Coarse Vision Group)",
                scientificName: "Plantae",
                taxonomicGroup: "Plants",
                rank: .kingdom,
                keywords: ["plant", "flower", "tree", "cactus", "succulent", "fern", "moss", "leaf", "foliage", "blossom", "wildflower", "shrub", "grass", "flora", "botanical"]
            ),
            CoarseBucket(
                commonName: "Fungus (Coarse Vision Group)",
                scientificName: "Fungi",
                taxonomicGroup: "Fungi",
                rank: .kingdom,
                keywords: ["fungus", "mushroom", "toadstool", "lichen"]
            ),
            CoarseBucket(
                commonName: "Animal / Invertebrate (Coarse Vision Group)",
                scientificName: "Animalia",
                taxonomicGroup: "Other",
                rank: .kingdom,
                keywords: ["animal", "fauna", "spider", "arachnid", "invertebrate", "marine_invertebrates", "crustacean", "crab", "shellfish", "mollusk", "snail", "coral", "jellyfish", "starfish"]
            )
        ]

        var scored: [(bucket: CoarseBucket, score: Double)] = []
        for bucket in buckets {
            var best: Float = 0
            for label in signals.labels {
                if bucket.keywords.contains(label.identifier) {
                    best = max(best, label.confidence)
                }
            }
            if best > 0 {
                scored.append((bucket, Double(best)))
            }
        }
        scored.sort { $0.score > $1.score }

        let primary: SpeciesCandidate
        let alternatives: [SpeciesCandidate]

        if let top = scored.first {
            // Cap Tier-0 coarse confidence at 0.85 to reinforce that fine-grained ID requires BioCLIP 2.5.
            primary = SpeciesCandidate(
                commonName: top.bucket.commonName,
                scientificName: top.bucket.scientificName,
                taxonomicGroup: top.bucket.taxonomicGroup,
                familyName: nil,
                rank: top.bucket.rank,
                confidence: min(0.85, top.score),
                localObservationCount: nil,
                isWildlife: true
            )
            alternatives = scored.dropFirst().prefix(2).map { item in
                SpeciesCandidate(
                    commonName: item.bucket.commonName,
                    scientificName: item.bucket.scientificName,
                    taxonomicGroup: item.bucket.taxonomicGroup,
                    familyName: nil,
                    rank: item.bucket.rank,
                    confidence: min(0.85, item.score),
                    localObservationCount: nil,
                    isWildlife: true
                )
            }
        } else {
            let nonWildlifeConfidence = signals.isLikelyNonWildlife
                ? min(0.85, max(0.20, Double(signals.labels.first?.confidence ?? 0.20)))
                : 0.20
            primary = SpeciesCandidate(
                commonName: "No Wildlife Detected (Coarse Vision)",
                scientificName: "",
                taxonomicGroup: "Non-Wildlife",
                familyName: nil,
                rank: .kingdom,
                confidence: nonWildlifeConfidence,
                localObservationCount: nil,
                isWildlife: false
            )
            alternatives = []
        }

        var notes: [String] = [
            "Tier-0 Apple Vision coarse grouping only (BioCLIP 2.5 model pack not installed). Install or import the offline BioCLIP 2.5 pack in Settings → Wildlife ID for fine-grained species identification."
        ]
        if signals.isLikelyDomesticDog {
            notes.append("Apple Vision domestic-dog gate triggered (dog confidence \(Int((signals.dogConfidence * 100).rounded()))%).")
        }
        if location.ignoredStaleAssetGPS {
            notes.append("Asset GPS fix was ignored because GPS timestamp drifted >24h from capture time.")
        } else if location.source == .neighborRecovered, let delta = location.neighborDeltaSeconds {
            notes.append("Recovered GPS from a neighbor photo captured \(Int((delta / 60.0).rounded())) min away.")
        }

        return SpeciesPrediction(
            primary: primary,
            alternatives: alternatives,
            hasOverconfidenceWarning: false,
            isOutOfRangeOrCaptiveWarning: false,
            diagnosticNote: notes.joined(separator: " "),
            isOnlineVerified: false,
            subjectBoundingBox: primary.isWildlife ? subjectBoundingBox : nil
        )
    }

    // MARK: - Private Vision Helpers

    private static func parseClassifyObservations(_ observations: [VNClassificationObservation]?) -> VisionWildlifeSignals {
        guard let observations else {
            return VisionWildlifeSignals(
                labels: [],
                dogConfidence: 0,
                wildCanidConfidence: 0,
                isLikelyDomesticDog: false,
                isLikelyNonWildlife: false
            )
        }

        let topLabels = observations
            .filter { $0.confidence >= 0.05 }
            .prefix(24)
            .map { SceneClassification(identifier: $0.identifier.lowercased(), confidence: $0.confidence) }

        return evaluateVisionSignals(from: topLabels)
    }

    private static func assembleMultiCrops(
        from cgImage: CGImage,
        foregroundBoxes: [CGRect],
        saliencyBoxes: [CGRect]
    ) -> [ExtractedSpeciesCrop] {
        var crops: [ExtractedSpeciesCrop] = []
        crops.reserveCapacity(2 + maxSubjectCrops)

        // 1. Whole frame.
        crops.append(
            ExtractedSpeciesCrop(
                source: "whole",
                normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                image: cgImage,
                tightSubjectBox: nil
            )
        )

        // 2. Center square crop.
        let centerRect = centerSquareNormalizedRect(width: cgImage.width, height: cgImage.height)
        if let centerImg = cropImage(cgImage, normalizedTopLeftRect: centerRect) {
            crops.append(
                ExtractedSpeciesCrop(
                    source: "center",
                    normalizedRect: centerRect,
                    image: centerImg,
                    tightSubjectBox: nil
                )
            )
        }

        // 3. Up to 4 subject crops from foreground instance masks (first) + objectness saliency (margin = 0.15),
        // deduplicated with IoU > 0.70 so overlapping foreground/saliency detections are not encoded twice on ANE.
        // Each subject crop also preserves a tight 0.03-padded display bounding box for Loupe overlays.
        struct SubjectCandidate {
            let source: String
            let rawRect: CGRect
            let expandedRect: CGRect
            let tightBox: NormalizedBoundingBox
        }

        var subjectCandidates: [SubjectCandidate] = []

        func consider(_ rawBox: CGRect, source: String) {
            guard subjectCandidates.count < maxSubjectCrops else { return }
            let expanded = expandNormalizedRect(rawBox, margin: cropMarginFraction)
            guard isDistinctSubjectRect(
                expanded,
                rawCandidate: rawBox,
                existingExpanded: subjectCandidates.map(\.expandedRect),
                existingRaw: subjectCandidates.map(\.rawRect)
            ) else {
                return
            }
            let tightRect = expandNormalizedRect(rawBox, margin: tightDisplayBoxMarginFraction)
            subjectCandidates.append(
                SubjectCandidate(
                    source: source,
                    rawRect: rawBox,
                    expandedRect: expanded,
                    tightBox: NormalizedBoundingBox(tightRect)
                )
            )
        }

        for box in foregroundBoxes {
            consider(box, source: "foreground")
            if subjectCandidates.count >= maxSubjectCrops { break }
        }

        if subjectCandidates.count < maxSubjectCrops {
            for box in saliencyBoxes {
                consider(box, source: "saliency")
                if subjectCandidates.count >= maxSubjectCrops { break }
            }
        }

        for entry in subjectCandidates.prefix(maxSubjectCrops) {
            if let cropped = cropImage(cgImage, normalizedTopLeftRect: entry.expandedRect) {
                crops.append(
                    ExtractedSpeciesCrop(
                        source: entry.source,
                        normalizedRect: entry.expandedRect,
                        image: cropped,
                        tightSubjectBox: entry.tightBox
                    )
                )
            }
        }

        return crops
    }

    private func extractForegroundInstanceBoxes(from cgImage: CGImage) -> [CGRect] {
        autoreleasepool {
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            guard (try? handler.perform([request])) != nil else {
                return []
            }
            return Self.parseForegroundBoxes(from: request.results?.first, handler: handler)
        }
    }

    private static func parseForegroundBoxes(
        from obs: VNInstanceMaskObservation?,
        handler: VNImageRequestHandler
    ) -> [CGRect] {
        guard let obs, !obs.allInstances.isEmpty else {
            return []
        }

        var boxes: [CGRect] = []
        let instanceIndices = obs.allInstances

        // Evaluate up to 4 individual instances, plus combined mask if multiple instances exist.
        var candidateSets: [IndexSet] = []
        for idx in instanceIndices.prefix(maxSubjectCrops) {
            candidateSets.append(IndexSet(integer: idx))
        }
        if instanceIndices.count > 1 {
            candidateSets.append(instanceIndices)
        }

        for set in candidateSets {
            if let rect: CGRect = autoreleasepool(invoking: {
                guard let maskBuffer = try? obs.generateMaskedImage(
                    ofInstances: set,
                    from: handler,
                    croppedToInstancesExtent: false
                ) else {
                    return nil
                }
                return alphaBoundingRect(in: maskBuffer)
            }) {
                boxes.append(rect)
            }
        }

        return boxes
    }

    private func extractObjectnessSaliencyBoxes(from cgImage: CGImage) -> [CGRect] {
        autoreleasepool {
            let request = VNGenerateObjectnessBasedSaliencyImageRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            guard (try? handler.perform([request])) != nil else {
                return []
            }
            return Self.parseSaliencyBoxes(from: request.results?.first)
        }
    }

    private static func parseSaliencyBoxes(from obs: VNSaliencyImageObservation?) -> [CGRect] {
        guard let objects = obs?.salientObjects else {
            return []
        }

        // Convert Vision bottom-left normalized bounding boxes to top-left normalized coordinates.
        return objects
            .sorted { $0.confidence > $1.confidence }
            .prefix(maxSubjectCrops)
            .compactMap { obj -> CGRect? in
                let bb = obj.boundingBox
                let area = bb.width * bb.height
                guard area >= 0.01, area <= 0.95 else { return nil }
                return CGRect(
                    x: max(0.0, bb.minX),
                    y: max(0.0, 1.0 - bb.maxY),
                    width: min(1.0, bb.width),
                    height: min(1.0, bb.height)
                )
            }
    }

    private static func alphaBoundingRect(in pixelBuffer: CVPixelBuffer) -> CGRect? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        let bpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard w >= 8, h >= 8,
              let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }

        var minX = w, minY = h, maxX = -1, maxY = -1
        let step = max(1, min(w, h) / 160)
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
        let boxW = CGFloat(maxX - minX) / CGFloat(w)
        let boxH = CGFloat(maxY - minY) / CGFloat(h)
        guard boxW * boxH >= 0.01, boxW * boxH <= 0.95 else { return nil }

        return CGRect(
            x: CGFloat(minX) / CGFloat(w),
            y: CGFloat(minY) / CGFloat(h),
            width: boxW,
            height: boxH
        )
    }

    private static func centerSquareNormalizedRect(width: Int, height: Int) -> CGRect {
        guard width > 0, height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let w = CGFloat(width)
        let h = CGFloat(height)
        let side = min(w, h)
        let nw = side / w
        let nh = side / h
        return CGRect(x: (1.0 - nw) * 0.5, y: (1.0 - nh) * 0.5, width: nw, height: nh)
    }

    private static func expandNormalizedRect(_ rect: CGRect, margin: CGFloat) -> CGRect {
        let dx = rect.width * margin
        let dy = rect.height * margin
        let x0 = max(0.0, rect.minX - dx)
        let y0 = max(0.0, rect.minY - dy)
        let x1 = min(1.0, rect.maxX + dx)
        let y1 = min(1.0, rect.maxY + dy)
        return CGRect(x: x0, y: y0, width: max(0.01, x1 - x0), height: max(0.01, y1 - y0))
    }

    private static func parseAnimalBoxes(from observations: [VNRecognizedObjectObservation]?) -> [CGRect] {
        guard let observations, !observations.isEmpty else { return [] }
        return observations
            .filter { $0.confidence >= 0.28 }
            .sorted { $0.confidence > $1.confidence }
            .prefix(maxSubjectCrops)
            .compactMap { obs -> CGRect? in
                let bb = obs.boundingBox
                let area = bb.width * bb.height
                guard area >= 0.006, area <= 0.92 else { return nil }
                return CGRect(
                    x: max(0.0, bb.minX),
                    y: max(0.0, 1.0 - bb.maxY),
                    width: min(1.0, bb.width),
                    height: min(1.0, bb.height)
                )
            }
    }

    private static func selectPrimarySubjectBoundingBox(
        animalBoxes: [CGRect] = [],
        foregroundBoxes: [CGRect],
        saliencyBoxes: [CGRect]
    ) -> NormalizedBoundingBox {
        if let bestAnimal = animalBoxes.first {
            return NormalizedBoundingBox(expandNormalizedRect(bestAnimal, margin: tightDisplayBoxMarginFraction))
        }

        let tightForeground = foregroundBoxes.filter { box in
            let area = box.width * box.height
            return area >= 0.01 && area <= 0.80 && box.width <= 0.93 && box.height <= 0.93
        }
        let tightSaliency = saliencyBoxes.filter { box in
            let area = box.width * box.height
            return area >= 0.01 && area <= 0.80 && box.width <= 0.93 && box.height <= 0.93
        }

        if !tightForeground.isEmpty {
            let chosen: CGRect
            if !tightSaliency.isEmpty {
                var bestBox = tightForeground[0]
                var bestOverlap: CGFloat = -1
                for fg in tightForeground {
                    let maxOverlap = tightSaliency
                        .map { intersectionOverUnion(fg, $0) }
                        .max() ?? 0
                    if maxOverlap > bestOverlap {
                        bestOverlap = maxOverlap
                        bestBox = fg
                    }
                }
                chosen = bestOverlap > 0.0 ? bestBox : tightForeground[0]
            } else {
                chosen = tightForeground[0]
            }
            return NormalizedBoundingBox(expandNormalizedRect(chosen, margin: tightDisplayBoxMarginFraction))
        }

        if let bestTightSaliency = tightSaliency.first {
            return NormalizedBoundingBox(expandNormalizedRect(bestTightSaliency, margin: tightDisplayBoxMarginFraction))
        }

        let broadCandidates = (saliencyBoxes + foregroundBoxes).filter { box in
            let area = box.width * box.height
            return area >= 0.01 && area <= 0.92
        }
        if let leastBroad = broadCandidates.min(by: { ($0.width * $0.height) < ($1.width * $1.height) }) {
            return NormalizedBoundingBox(expandNormalizedRect(leastBroad, margin: 0.015))
        }

        return NormalizedBoundingBox(x: 0.20, y: 0.18, width: 0.60, height: 0.64)
    }

    private static func intersectionOverUnion(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull else { return 0 }
        let interArea = intersection.width * intersection.height
        let unionArea = a.width * a.height + b.width * b.height - interArea
        guard unionArea > 0 else { return 0 }
        return interArea / unionArea
    }

    private static func isDistinctSubjectRect(
        _ candidate: CGRect,
        rawCandidate: CGRect,
        existingExpanded: [CGRect],
        existingRaw: [CGRect]
    ) -> Bool {
        // Check raw subject area (<= 0.90) rather than +30% expanded area so 400mm/600mm close-up wildlife
        // frames preserve their tight subject bounding box during multi-crop identification.
        guard rawCandidate.width * rawCandidate.height <= 0.90 else { return false }
        for (expandedOther, rawOther) in zip(existingExpanded, existingRaw) {
            if intersectionOverUnion(candidate, expandedOther) > duplicateSubjectIoUThreshold
                || intersectionOverUnion(rawCandidate, rawOther) > duplicateSubjectIoUThreshold {
                return false
            }
        }
        return true
    }

    private static func cropImage(_ cgImage: CGImage, normalizedTopLeftRect rect: CGRect) -> CGImage? {
        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        let pixelRect = CGRect(
            x: (rect.minX * w).rounded(.down),
            y: (rect.minY * h).rounded(.down),
            width: max(8, (rect.width * w).rounded(.up)),
            height: max(8, (rect.height * h).rounded(.up))
        ).intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard pixelRect.width >= 8, pixelRect.height >= 8 else { return nil }
        return cgImage.cropping(to: pixelRect)
    }

    private static func isValidCoordinate(latitude: Double, longitude: Double) -> Bool {
        latitude.isFinite && longitude.isFinite
            && latitude >= -90.0 && latitude <= 90.0
            && longitude >= -180.0 && longitude <= 180.0
            && !(latitude == 0.0 && longitude == 0.0)
    }
}
