import CoreGraphics
import Foundation

/// Tunable thresholds and weights governing `MultiSignalGroupingService`.
///
/// Defaults are calibrated for Apple Vision FeaturePrint Revision 2 distances,
/// normalized translational registration vectors, and $8 \times 8$ Accelerate
/// tile-sharpness profiles on Tier 1 previews.
public struct GroupingConfiguration: Hashable, Sendable {
    /// Maximum inter-frame gap (seconds) for methodical tripod focus brackets and panorama sweeps
    /// when camera body and focal length match.
    public var maxEpisodeGapSeconds: TimeInterval

    /// Maximum allowed focal-length variance (millimeters) within a single optical episode.
    public var focalLengthToleranceMM: Double

    /// Number of tiles per axis ($N \times N$) for spatial focus-shift profiling (`8` or `16`).
    public var tileGridSize: Int

    /// Maximum Vision FeaturePrint distance (Revision 2 scale) for consecutive focus-bracket frames.
    public var focusBracketMaxFeatureDistance: Double

    /// Maximum normalized translation magnitude (`hypot(dx, dy)`) for consecutive focus-bracket frames.
    public var focusBracketMaxTranslation: Double

    /// Minimum normalized tile-sharpness L1 distribution shift to classify a 3+ frame locked-frame run as `.focusBracket`.
    public var focusShiftMinDistributionDelta: Double

    /// Minimum normalized tile-sharpness L1 distribution shift for strong focus-plane sweeps.
    public var strongFocusShiftMinDistributionDelta: Double

    /// Minimum normalized translation magnitude (`hypot(dx, dy)`) between consecutive panorama frames.
    public var panoramaMinTranslation: Double

    /// Maximum normalized translation magnitude (`hypot(dx, dy)`) between consecutive panorama frames.
    public var panoramaMaxTranslation: Double

    /// Minimum cosine similarity between consecutive panorama translation vectors.
    public var panoramaMinDirectionCosine: Double

    /// Maximum Vision FeaturePrint distance (Revision 2 scale) between overlapping panorama frames.
    public var panoramaMaxFeatureDistance: Double

    /// Maximum focal length (millimeters) eligible for automatic `.panorama` classification.
    ///
    /// Sequences captured above this threshold (e.g., `135–600 mm` telephoto wildlife tracking pans)
    /// follow Kestrel's burst-first policy and default to `.burst` unless explicitly overridden.
    public var panoramaMaxFocalLengthMM: Double

    /// Minimum inter-frame duration (seconds) for an individual panorama sweep step.
    ///
    /// Rejects rapid continuous-drive shutter bursts (`< 0.38 s` per step) from auto-classifying as `.panorama`.
    public var panoramaMinStepDurationSeconds: TimeInterval

    /// Minimum median inter-frame duration (seconds) across a panorama sweep when capture timestamps exist.
    ///
    /// Ensures deliberate panorama sweep cadence (`>= 0.48 s` median gap) while still permitting geometric
    /// evaluation when capture timestamps are unavailable.
    public var panoramaMinMedianStepDurationSeconds: TimeInterval

    /// Minimum rigid overlap Pearson correlation required between consecutive panorama frames.
    ///
    /// Rejects moving-subject telephoto panning where the subject stays centered while background bokeh shifts.
    public var panoramaMinOverlapAgreement: Double

    /// Minimum cumulative normalized displacement (`hypot(totalDX, totalDY)`) required across a panorama sweep.
    public var panoramaMinCumulativeSpan: Double

    /// Maximum Vision FeaturePrint distance (Revision 2 scale) for rapid-cadence burst frames.
    public var burstRapidMaxFeatureDistance: Double

    /// Maximum Vision FeaturePrint distance (Revision 2 scale) for slower-cadence visually similar bursts.
    public var burstSimilarMaxFeatureDistance: Double

    /// Weight applied to subject sharpness during Stage 4 burst ranking (default `0.75`).
    public var burstSharpnessWeight: Double

    /// Weight applied to exposure clipping health during Stage 4 burst ranking (default `0.15`).
    public var burstExposureWeight: Double

    /// Weight applied to framing and aesthetics during Stage 4 burst ranking (default `0.10`).
    public var burstAestheticsWeight: Double

    /// Creates a grouping configuration with burst-first wildlife/landscape defaults.
    ///
    /// Args:
    ///   maxEpisodeGapSeconds: Maximum seconds between frames in a methodical tripod/pano episode (default `15.0`).
    ///   focalLengthToleranceMM: Allowed focal-length drift in millimeters (default `2.0`).
    ///   tileGridSize: Tile grid resolution per axis for focus-shift detection, clamped to `8...16` (default `8`).
    ///   focusBracketMaxFeatureDistance: Max FeaturePrint distance for focus brackets (default `0.38`).
    ///   focusBracketMaxTranslation: Max normalized frame translation for focus brackets (default `0.015`).
    ///   focusShiftMinDistributionDelta: Min spatial focus-distribution L1 delta for 3+ frame brackets (default `0.34`).
    ///   strongFocusShiftMinDistributionDelta: Min spatial focus-distribution L1 delta for strong focus shifts (default `0.52`).
    ///   panoramaMinTranslation: Min normalized shift per panorama step (default `0.16`).
    ///   panoramaMaxTranslation: Max normalized shift per panorama step (default `0.72`).
    ///   panoramaMinDirectionCosine: Min direction vector cosine between consecutive panorama steps (default `0.82`).
    ///   panoramaMaxFeatureDistance: Max FeaturePrint distance between adjacent panorama tiles (default `1.10`).
    ///   panoramaMaxFocalLengthMM: Max focal length in millimeters for automatic `.panorama` classification (default `105.0`).
    ///   panoramaMinStepDurationSeconds: Min per-step inter-frame duration in seconds for panorama edges (default `0.38`).
    ///   panoramaMinMedianStepDurationSeconds: Min median inter-frame duration in seconds across a panorama sweep (default `0.48`).
    ///   panoramaMinOverlapAgreement: Min overlap correlation between adjacent panorama frames (default `0.42`).
    ///   panoramaMinCumulativeSpan: Min cumulative normalized span across a panorama sweep (default `0.48`).
    ///   burstRapidMaxFeatureDistance: Max FeaturePrint distance for rapid bursts (default `0.95`).
    ///   burstSimilarMaxFeatureDistance: Max FeaturePrint distance for slower visually similar bursts (default `0.48`).
    ///   burstSharpnessWeight: Relative weight of subject sharpness in burst ranking (default `0.75`).
    ///   burstExposureWeight: Relative weight of exposure health in burst ranking (default `0.15`).
    ///   burstAestheticsWeight: Relative weight of framing/aesthetics in burst ranking (default `0.10`).
    public init(
        maxEpisodeGapSeconds: TimeInterval = 15.0,
        focalLengthToleranceMM: Double = 2.0,
        tileGridSize: Int = 8,
        focusBracketMaxFeatureDistance: Double = 0.38,
        focusBracketMaxTranslation: Double = 0.015,
        focusShiftMinDistributionDelta: Double = 0.34,
        strongFocusShiftMinDistributionDelta: Double = 0.52,
        panoramaMinTranslation: Double = 0.16,
        panoramaMaxTranslation: Double = 0.72,
        panoramaMinDirectionCosine: Double = 0.82,
        panoramaMaxFeatureDistance: Double = 1.10,
        panoramaMaxFocalLengthMM: Double = 105.0,
        panoramaMinStepDurationSeconds: TimeInterval = 0.38,
        panoramaMinMedianStepDurationSeconds: TimeInterval = 0.48,
        panoramaMinOverlapAgreement: Double = 0.42,
        panoramaMinCumulativeSpan: Double = 0.48,
        burstRapidMaxFeatureDistance: Double = 0.95,
        burstSimilarMaxFeatureDistance: Double = 0.48,
        burstSharpnessWeight: Double = 0.75,
        burstExposureWeight: Double = 0.15,
        burstAestheticsWeight: Double = 0.10
    ) {
        self.maxEpisodeGapSeconds = max(1.0, maxEpisodeGapSeconds)
        self.focalLengthToleranceMM = max(0.0, focalLengthToleranceMM)
        self.tileGridSize = min(max(tileGridSize, 8), 16)
        self.focusBracketMaxFeatureDistance = focusBracketMaxFeatureDistance
        self.focusBracketMaxTranslation = focusBracketMaxTranslation
        self.focusShiftMinDistributionDelta = focusShiftMinDistributionDelta
        self.strongFocusShiftMinDistributionDelta = strongFocusShiftMinDistributionDelta
        self.panoramaMinTranslation = panoramaMinTranslation
        self.panoramaMaxTranslation = panoramaMaxTranslation
        self.panoramaMinDirectionCosine = panoramaMinDirectionCosine
        self.panoramaMaxFeatureDistance = panoramaMaxFeatureDistance
        self.panoramaMaxFocalLengthMM = max(0.0, panoramaMaxFocalLengthMM)
        self.panoramaMinStepDurationSeconds = max(0.0, panoramaMinStepDurationSeconds)
        self.panoramaMinMedianStepDurationSeconds = max(0.0, panoramaMinMedianStepDurationSeconds)
        self.panoramaMinOverlapAgreement = panoramaMinOverlapAgreement
        self.panoramaMinCumulativeSpan = max(0.0, panoramaMinCumulativeSpan)
        self.burstRapidMaxFeatureDistance = burstRapidMaxFeatureDistance
        self.burstSimilarMaxFeatureDistance = burstSimilarMaxFeatureDistance
        self.burstSharpnessWeight = burstSharpnessWeight
        self.burstExposureWeight = burstExposureWeight
        self.burstAestheticsWeight = burstAestheticsWeight
    }
}

/// Spatial tile-grid sharpness distribution extracted from a single preview frame via Accelerate `vDSP`.
///
/// Used by `MultiSignalGroupingService` to detect shifting peak-focus planes across stationary
/// tripod or macro focus-bracket sequences.
public struct TileSharpnessProfile: Hashable, Sendable {
    /// Number of tiles along each axis (`gridSize * gridSize == tileSharpness.count`).
    public let gridSize: Int

    /// Luminance-normalized gradient energy for each tile in row-major order.
    public let tileSharpness: [Double]

    /// Probability-normalized spatial focus distribution summing to `1.0` (or all zeros if flat).
    public let normalizedDistribution: [Double]

    /// Normalized `(x, y)` centroid in `[0, 1] x [0, 1]` weighted toward above-median sharp tiles.
    public let focusCentroidX: Double
    public let focusCentroidY: Double

    /// Row-major index of the sharpest tile in the grid.
    public let peakTileIndex: Int

    /// Maximum tile sharpness value across the grid.
    public let peakSharpness: Double

    /// Mean tile sharpness value across the grid.
    public let meanSharpness: Double

    /// Creates a spatial tile sharpness profile.
    ///
    /// Args:
    ///   gridSize: Grid dimension per axis.
    ///   tileSharpness: Raw luminance-normalized sharpness per tile in row-major order.
    ///   normalizedDistribution: L1-normalized spatial sharpness distribution.
    ///   focusCentroidX: Normalized X coordinate of the focus-peak centroid in `[0, 1]`.
    ///   focusCentroidY: Normalized Y coordinate of the focus-peak centroid in `[0, 1]`.
    ///   peakTileIndex: Row-major index of the maximum-sharpness tile.
    ///   peakSharpness: Maximum tile sharpness value.
    ///   meanSharpness: Arithmetic mean sharpness across all tiles.
    public init(
        gridSize: Int,
        tileSharpness: [Double],
        normalizedDistribution: [Double],
        focusCentroidX: Double,
        focusCentroidY: Double,
        peakTileIndex: Int,
        peakSharpness: Double,
        meanSharpness: Double
    ) {
        self.gridSize = gridSize
        self.tileSharpness = tileSharpness
        self.normalizedDistribution = normalizedDistribution
        self.focusCentroidX = focusCentroidX
        self.focusCentroidY = focusCentroidY
        self.peakTileIndex = peakTileIndex
        self.peakSharpness = peakSharpness
        self.meanSharpness = meanSharpness
    }
}

/// Transparent component breakdown of a Stage 4 burst-ranking frame score.
public struct BurstFrameScoreBreakdown: Hashable, Sendable {
    /// Raw subject-masked sharpness returned by `VisionAnalyzer.scoreSubjectSharpness(of:)`.
    public let rawSubjectSharpness: Double

    /// Normalized subject sharpness component in `[0, 1]`.
    public let sharpnessComponent: Double

    /// Exposure clipping health component in `[0, 1]` (penalizes blown highlights and crushed shadows).
    public let exposureHealth: Double

    /// Framing and aesthetics component in `[0, 1]`.
    public let framingAesthetics: Double

    /// Final weighted composite quality score on a `0...100` scale.
    public let compositeScore: Double

    /// Creates a burst-ranking score breakdown.
    ///
    /// Args:
    ///   rawSubjectSharpness: Raw gradient energy from `VisionAnalyzer.scoreSubjectSharpness(of:)`.
    ///   sharpnessComponent: Normalized sharpness score in `[0, 1]`.
    ///   exposureHealth: Exposure clipping health score in `[0, 1]`.
    ///   framingAesthetics: Combined framing and aesthetics score in `[0, 1]`.
    ///   compositeScore: Final weighted score in `0...100`.
    public init(
        rawSubjectSharpness: Double,
        sharpnessComponent: Double,
        exposureHealth: Double,
        framingAesthetics: Double,
        compositeScore: Double
    ) {
        self.rawSubjectSharpness = rawSubjectSharpness
        self.sharpnessComponent = sharpnessComponent
        self.exposureHealth = exposureHealth
        self.framingAesthetics = framingAesthetics
        self.compositeScore = compositeScore
    }
}
