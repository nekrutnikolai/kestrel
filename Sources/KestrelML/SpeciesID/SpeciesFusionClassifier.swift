import Accelerate
import Foundation
import KestrelCore

/// Calibrated offline wildlife species fusion and taxonomic roll-up classifier implementing
/// the empirical Phase 4 scoring equations from `docs/research/species-id/README.md` and `docs/ARCHITECTURE.md` §7.
///
/// Scoring pipeline:
/// 1. Multi-crop cosine similarity: `s_i = 0.5 * (max_c(E_c · X_i) + mean_c(E_c · X_i))`.
/// 2. Calibrated geo-fused logits: `logit_i = 50.0 * s_i + 0.3 * ln(1.0 + localObs_i)`.
/// 3. Worldwide sanity check: if `worldMax - localMax > 0.05`, flags `isOutOfRangeOrCaptiveWarning = true`.
/// 4. Sparse local record guard: if top species has `<= 3` local observations and disagrees with the worldwide top guess, rolls back to `.genus`.
/// 5. Domestic-dog Vision gate: prevents wild wolf (`Canis lupus`) mislabeling when Apple Vision `dog` dominates.
/// 6. Known blind-spot guard (e.g., *Cylindropuntia bigelovii* / *C. fosbergii* → `.genus`).
/// 7. `70%` cumulative probability taxonomic roll-up (`species → genus → family → order → class → kingdom`).
/// 8. Overconfidence caveat: sets `hasOverconfidenceWarning = true` whenever confidence `>= 0.90`.
public struct SpeciesFusionClassifier: Sendable {
    /// Empirically calibrated visual logit temperature (`50.0`; BioCLIP's raw ~98 scale is overconfident).
    public static let visualLogitScale: Double = 50.0
    /// Damped local observation prior weight (`0.3 * ln(1 + localObs)`).
    public static let localPriorWeight: Double = 0.3
    /// Cumulative posterior threshold required to emit a taxon at a given rank (`70%`).
    public static let rollUpConfidenceThreshold: Double = 0.70
    /// Similarity margin (`0.05`) above which a worldwide species beating the local pool triggers `isOutOfRangeOrCaptiveWarning`.
    public static let worldwideSanityMargin: Double = 0.05
    /// Minimum required wildlife cosine margin (`worldMax - negMax >= 0.08`) over negative non-wildlife prompts
    /// when negative prompts are loaded and Apple Vision does not strongly confirm a close wildlife subject (`classify.py:67`).
    public static let minimumWildlifeMarginOverNegative: Double = 0.08
    /// Margin (`0.02`) by which a non-wildlife negative prompt must exceed the best wildlife similarity even when Vision signals are neutral.
    public static let negativePromptGateMargin: Double = 0.02
    /// Weak wildlife cosine similarity ceiling (`0.24`) below which strong Apple Vision non-wildlife scene signals reject wildlife ID.
    public static let weakWildlifeSimilarityCeiling: Double = 0.24
    /// Local observation ceiling (`<= 3`) that triggers genus rollback on worldwide disagreement.
    public static let sparseLocalRecordCeiling: Int = 3
    /// Confidence threshold (`>= 0.90`) at which `hasOverconfidenceWarning` is raised.
    public static let overconfidenceWarningThreshold: Double = 0.90

    /// Creates a stateless `SpeciesFusionClassifier`.
    public init() {}

    /// Classifies a photo from multi-crop BioCLIP embeddings against `bank`, applying geo-prior fusion,
    /// Vision domestic-dog gating, sparse/worldwide safeguards, and `70%` taxonomic roll-up.
    ///
    /// Args:
    ///   cropEmbeddings: Unit-normalized `1024`-d BioCLIP embeddings from `SpeciesCropExtractor` crops.
    ///   bank: Loaded offline species embedding bank and geo-prior store.
    ///   location: Resolved effective GPS location (direct, neighbor-recovered, or unavailable).
    ///   visionSignals: Apple Vision coarse scene and domestic-dog gate signals.
    ///   encoderDiagnostic: Optional diagnostic note from `BioCLIPNeuralEngineEncoder` (e.g., `.cpuAndGPU` fallback).
    ///   extractedCrops: Optional extracted crops aligned with `cropEmbeddings` so positive wildlife predictions
    ///     attach the `tightSubjectBox` of the crop most strongly matching the winning species.
    ///
    /// Returns:
    ///   Calibrated `SpeciesPrediction` with primary taxon, up to 3 alternatives, and empirical safeguard flags.
    ///
    /// Throws:
    ///   `SpeciesIDError.invalidEmbeddingOutput` if `cropEmbeddings` are empty or mismatched in dimension.
    public func classify(
        cropEmbeddings: [[Float]],
        bank: SpeciesTaxonomyBank,
        location: ResolvedSpeciesLocation,
        visionSignals: VisionWildlifeSignals,
        encoderDiagnostic: String? = nil,
        extractedCrops: [ExtractedSpeciesCrop] = []
    ) throws -> SpeciesPrediction {
        let similarities = try bank.aggregateMultiCropSimilarities(for: cropEmbeddings)
        return classify(
            aggregatedSimilarities: similarities,
            maxNegativePromptSimilarity: nil,
            bank: bank,
            location: location,
            visionSignals: visionSignals,
            encoderDiagnostic: encoderDiagnostic,
            cropEmbeddings: cropEmbeddings,
            extractedCrops: extractedCrops
        )
    }

    /// Classifies directly from pre-aggregated multi-crop similarities `s_i = 0.5 * (max_c + mean_c)`.
    ///
    /// Useful for both runtime inference and deterministic unit testing of fusion math and roll-up logic.
    ///
    /// Args:
    ///   aggregatedSimilarities: Per-taxon similarity scores `s_i` aligned 1:1 with `bank.taxa`.
    ///   maxNegativePromptSimilarity: Optional highest similarity against non-wildlife negative prompts.
    ///   bank: Offline taxonomy bank and geo-prior store.
    ///   location: Effective GPS location context.
    ///   visionSignals: Apple Vision domestic-dog and scene signals.
    ///   encoderDiagnostic: Optional diagnostic message from the Core ML encoder.
    ///   cropEmbeddings: Optional per-crop unit embeddings used to rank candidate subject crops against the winning taxon.
    ///   extractedCrops: Optional extracted crops supplying `tightSubjectBox` for positive wildlife detections.
    ///
    /// Returns:
    ///   Calibrated `SpeciesPrediction`.
    public func classify(
        aggregatedSimilarities: [Float],
        maxNegativePromptSimilarity: Float? = nil,
        bank: SpeciesTaxonomyBank,
        location: ResolvedSpeciesLocation,
        visionSignals: VisionWildlifeSignals,
        encoderDiagnostic: String? = nil,
        cropEmbeddings: [[Float]] = [],
        extractedCrops: [ExtractedSpeciesCrop] = []
    ) -> SpeciesPrediction {
        let taxa = bank.taxa
        guard !taxa.isEmpty, aggregatedSimilarities.count == taxa.count else {
            let invalidCandidate = SpeciesCandidate(
                commonName: "No Wildlife Detected",
                scientificName: "",
                taxonomicGroup: "Non-Wildlife",
                familyName: nil,
                rank: .kingdom,
                confidence: 0.0,
                localObservationCount: nil,
                isWildlife: false
            )
            return SpeciesPrediction(
                primary: invalidCandidate,
                alternatives: [],
                hasOverconfidenceWarning: false,
                isOutOfRangeOrCaptiveWarning: false,
                diagnosticNote: "Invalid similarity vector length (\(aggregatedSimilarities.count)) for taxonomy bank (\(taxa.count) taxa).",
                isOnlineVerified: false,
                subjectBoundingBox: nil
            )
        }

        // Sanitize any non-finite (NaN/Inf) entries before vDSP reductions.
        let safeSimilarities: [Float]
        if aggregatedSimilarities.contains(where: { !$0.isFinite }) {
            safeSimilarities = aggregatedSimilarities.map { $0.isFinite ? $0 : -1.0 }
        } else {
            safeSimilarities = aggregatedSimilarities
        }

        var notes: [String] = []
        if let encoderDiagnostic, !encoderDiagnostic.isEmpty {
            notes.append(encoderDiagnostic)
        }
        if location.ignoredStaleAssetGPS {
            notes.append("Ignored asset GPS fix (>24h clock drift from capture time).")
        } else if location.source == .neighborRecovered, let delta = location.neighborDeltaSeconds {
            notes.append("Recovered GPS from neighbor photo captured \(Int((delta / 60.0).rounded())) min away.")
        }

        // 1. Worldwide visual ranking (un-prioritized) via vectorized vDSP max-index.
        var worldMaxFloat: Float = -.greatestFiniteMagnitude
        var worldBestIdxRaw: vDSP_Length = 0
        vDSP_maxvi(safeSimilarities, 1, &worldMaxFloat, &worldBestIdxRaw, vDSP_Length(taxa.count))
        let worldBestIdx = min(taxa.count - 1, Int(worldBestIdxRaw))
        let worldMax = worldMaxFloat.isFinite ? Double(worldMaxFloat) : -1.0
        let worldTopTaxon = taxa[worldBestIdx]

        // 2. Non-wildlife negative prompt / Vision gate (`classify.py:56-68`).
        // Score negative prompts symmetrically on the winning subject crop (when crop embeddings are available)
        // so background buildings/sky in the full frame do not drown out a distant small bird in its subject crop.
        let (gateWildlifeSim, resolvedNegativeSim): (Double, Float?) = {
            if !cropEmbeddings.isEmpty {
                let subjectIndices = extractedCrops.indices.filter { idx in
                    idx < cropEmbeddings.count &&
                    (extractedCrops[idx].source == "foreground" || extractedCrops[idx].source == "saliency")
                }
                let candidateIndices = subjectIndices.isEmpty ? Array(cropEmbeddings.indices) : subjectIndices
                if let winCropIdx = bank.bestSubjectCropIndex(
                    forTaxonIndex: worldBestIdx,
                    cropEmbeddings: cropEmbeddings,
                    subjectCropIndices: candidateIndices
                ) {
                    let winEmbedding = cropEmbeddings[winCropIdx]
                    let winWildlife = bank.taxonSimilarity(taxonIndex: worldBestIdx, cropEmbedding: winEmbedding)
                    let winNeg = bank.maxNegativePromptSimilarity(for: [winEmbedding])
                    let effectiveWildlife = winWildlife.map(Double.init) ?? worldMax
                    let effectiveNeg = winNeg ?? maxNegativePromptSimilarity.flatMap { $0.isFinite ? $0 : nil }
                    return (effectiveWildlife, effectiveNeg)
                }
            }
            let fallbackNeg = maxNegativePromptSimilarity.flatMap { $0.isFinite ? $0 : nil }
                ?? bank.maxNegativePromptSimilarity(for: cropEmbeddings)
            return (worldMax, fallbackNeg)
        }()

        // Expanded biological Vision signal check covering fauna, specific animal taxa, flora, and fungi.
        let hasStrongVisionAnimalSignal = Self.hasStrongVisionBiologicalSignal(in: visionSignals.labels)

        let negativePromptOutweighsWildlife: Bool = {
            guard let negSim = resolvedNegativeSim, negSim.isFinite else { return false }
            let margin = gateWildlifeSim - Double(negSim)
            if visionSignals.isLikelyNonWildlife && !hasStrongVisionAnimalSignal {
                return margin < Self.minimumWildlifeMarginOverNegative + 0.04
            }
            if !hasStrongVisionAnimalSignal {
                return margin < Self.minimumWildlifeMarginOverNegative
            }
            return margin < -Self.negativePromptGateMargin
        }()
        let visionRejectsWeakWildlife = visionSignals.isLikelyNonWildlife && !hasStrongVisionAnimalSignal && gateWildlifeSim < Self.weakWildlifeSimilarityCeiling

        if negativePromptOutweighsWildlife || visionRejectsWeakWildlife {
            let nonWildlifeConfidence: Double
            if let negSim = resolvedNegativeSim, negSim.isFinite {
                let probs = Self.softmax([Self.visualLogitScale * Double(negSim), Self.visualLogitScale * gateWildlifeSim])
                nonWildlifeConfidence = min(0.99, max(0.50, probs.first ?? 0.75))
                notes.append(
                    String(
                        format: "Non-wildlife gate triggered (negative prompt similarity %.3f vs best wildlife %.3f).",
                        Double(negSim),
                        gateWildlifeSim
                    )
                )
            } else {
                let topVisionConf = Double(visionSignals.labels.first?.confidence ?? 0.75)
                nonWildlifeConfidence = min(0.99, max(0.50, topVisionConf.isFinite ? topVisionConf : 0.75))
                notes.append("Non-wildlife gate triggered: Apple Vision detected predominantly non-wildlife scene tags with weak biological similarity.")
            }

            let nonWildlifeCandidate = SpeciesCandidate(
                commonName: "No Wildlife Detected",
                scientificName: "",
                taxonomicGroup: "Non-Wildlife",
                familyName: nil,
                rank: .kingdom,
                confidence: nonWildlifeConfidence,
                localObservationCount: nil,
                isWildlife: false
            )
            return SpeciesPrediction(
                primary: nonWildlifeCandidate,
                alternatives: [],
                hasOverconfidenceWarning: false,
                isOutOfRangeOrCaptiveWarning: false,
                diagnosticNote: notes.joined(separator: " "),
                isOnlineVerified: false,
                subjectBoundingBox: nil
            )
        } else if visionSignals.isLikelyNonWildlife {
            notes.append("Apple Vision detected predominantly non-wildlife scene tags; verify subject crop.")
        }

        // 3. Resolve local observation counts using precomputed Latin-normalized canonical keys.
        let canonicalKeys = bank.canonicalKeys
        var localCountsByIndex = [Int](repeating: 0, count: taxa.count)
        var hasLocalPool = false
        var localMax: Double = -.greatestFiniteMagnitude

        if let lat = location.latitude, let lon = location.longitude {
            let localQuery = bank.geoPrior.localObservations(latitude: lat, longitude: lon)
            if !localQuery.countsByCanonicalKey.isEmpty {
                hasLocalPool = true
                for i in 0..<taxa.count {
                    let count = localQuery.countsByCanonicalKey[canonicalKeys[i]] ?? 0
                    localCountsByIndex[i] = count
                    if count > 0 {
                        localMax = max(localMax, Double(safeSimilarities[i]))
                    }
                }
            }
        }

        // 4. Worldwide sanity check (`worldMax - localMax > 0.05` -> out-of-range / captive warning).
        var isOutOfRangeOrCaptive = false
        if hasLocalPool, localMax.isFinite, (worldMax - localMax) > Self.worldwideSanityMargin {
            isOutOfRangeOrCaptive = true
            notes.append(
                String(
                    format: "Worldwide visual match exceeds local species pool by %.3f (>0.05); subject may be out-of-range, vagrant, captive, or cultivated.",
                    worldMax - localMax
                )
            )
        }

        // 5. Compute calibrated logits: logit_i = 50.0 * s_i + 0.3 * ln(1.0 + obs_i) (`classify.py:113,142`).
        // When local H3 cells exist (and worldwide sanity didn't trip), weight by local observations;
        // otherwise reuse `bank.defaultPriorBoosts` precomputed once at bank load time, avoiding
        // 36,059 scalar `log()` evaluations on every non-GPS / out-of-range photo.
        let applyLocalBoost = hasLocalPool && !isOutOfRangeOrCaptive
        var logits = [Float](repeating: 0, count: taxa.count)
        var visualScale = Float(Self.visualLogitScale)
        if applyLocalBoost {
            var localBoosts = [Float](repeating: 0, count: taxa.count)
            for i in 0..<taxa.count {
                let count = localCountsByIndex[i]
                if count > 0 {
                    localBoosts[i] = Float(Self.localPriorWeight * log(1.0 + Double(count)))
                }
            }
            vDSP_vsma(
                safeSimilarities, 1,
                &visualScale,
                localBoosts, 1,
                &logits, 1,
                vDSP_Length(taxa.count)
            )
        } else {
            vDSP_vsma(
                safeSimilarities, 1,
                &visualScale,
                bank.defaultPriorBoosts, 1,
                &logits, 1,
                vDSP_Length(taxa.count)
            )
        }

        let probabilities = Self.softmax(logits)

        // Find top-scoring species under calibrated posterior via vectorized vDSP max-index.
        var topSpeciesProbFloat: Float = 0
        var topSpeciesIdxRaw: vDSP_Length = 0
        vDSP_maxvi(probabilities, 1, &topSpeciesProbFloat, &topSpeciesIdxRaw, vDSP_Length(probabilities.count))
        let topSpeciesIdx = Int(topSpeciesIdxRaw)
        let topSpeciesProb = Double(topSpeciesProbFloat)
        let topSpecies = taxa[topSpeciesIdx]
        let topLocalObs: Int? = hasLocalPool ? localCountsByIndex[topSpeciesIdx] : nil
        let resolvedSubjectBox = Self.resolveSubjectBoundingBox(
            forTaxonIndex: topSpeciesIdx,
            bank: bank,
            cropEmbeddings: cropEmbeddings,
            extractedCrops: extractedCrops
        )

        // 6. Domestic-dog gate against wild wolf / wild canid mislabeling (`README.md:94`).
        if visionSignals.isLikelyDomesticDog && Self.isWildCanid(topSpecies) {
            let dogConfidence = max(Double(visionSignals.dogConfidence), min(0.95, topSpeciesProb))
            let dogCandidate = SpeciesCandidate(
                commonName: "Domestic Dog",
                scientificName: "Canis lupus familiaris",
                taxonomicGroup: "Mammals",
                familyName: "Canidae",
                rank: .species,
                confidence: dogConfidence,
                localObservationCount: nil,
                isWildlife: true
            )
            let wildAlt = SpeciesCandidate(
                commonName: topSpecies.commonName,
                scientificName: topSpecies.scientificName,
                taxonomicGroup: topSpecies.taxonomicGroup,
                familyName: topSpecies.family.isEmpty ? nil : topSpecies.family,
                rank: .species,
                confidence: max(0.01, 1.0 - dogConfidence),
                localObservationCount: topLocalObs,
                isWildlife: true
            )
            notes.append(
                String(
                    format: "Apple Vision domestic-dog gate (%.0f%%) overrode wild canid prediction (%@) to prevent wolf mislabeling.",
                    visionSignals.dogConfidence * 100.0,
                    topSpecies.scientificName
                )
            )
            let overconfident = dogConfidence >= Self.overconfidenceWarningThreshold
            if overconfident {
                notes.append("High offline confidence (≥90%) is a triage signal, not proof; confirm diagnostic field marks.")
            }
            return SpeciesPrediction(
                primary: dogCandidate,
                alternatives: [wildAlt],
                hasOverconfidenceWarning: overconfident,
                isOutOfRangeOrCaptiveWarning: isOutOfRangeOrCaptive,
                diagnosticNote: notes.joined(separator: " "),
                isOnlineVerified: false,
                subjectBoundingBox: resolvedSubjectBox
            )
        }

        // 7. Determine minimum allowed rank based on empirical safeguards:
        //    a) Sparse local record guard (`<= 3` local obs + worldwide mismatch -> roll back to `.genus`)
        //    b) Known look-alike blind-spot table (e.g., *Cylindropuntia* -> `.genus`)
        //    c) GPS-less national-vs-worldwide agreement rank cap.
        var minimumRank: TaxonomicRank = .species

        if applyLocalBoost,
           localCountsByIndex[topSpeciesIdx] <= Self.sparseLocalRecordCeiling,
           !TaxonNameNormalizer.areEquivalent(topSpecies.scientificName, worldTopTaxon.scientificName) {
            minimumRank = Self.coarserRank(minimumRank, .genus)
            notes.append(
                "Sparse local record guard: \(topSpecies.scientificName) has \(localCountsByIndex[topSpeciesIdx]) local observations and disagrees with worldwide visual match (\(worldTopTaxon.scientificName)); rolled back to genus."
            )
        }

        if let blindSpotNote = SpeciesTaxonomyBank.knownGenusRollbackBlindSpots[topSpecies.canonicalKey] {
            minimumRank = Self.coarserRank(minimumRank, .genus)
            notes.append(blindSpotNote)
        }

        if !location.hasCoordinates, !bank.geoPrior.nationalCountsByCanonicalKey.isEmpty {
            let nationalAgreementRank = Self.nationalVsWorldwideAgreementRank(
                similarities: safeSimilarities,
                taxa: taxa,
                canonicalKeys: canonicalKeys,
                nationalCounts: bank.geoPrior.nationalCountsByCanonicalKey,
                worldTop: worldTopTaxon
            )
            if Self.rankDepth(nationalAgreementRank) > Self.rankDepth(minimumRank) {
                minimumRank = nationalAgreementRank
                notes.append("No GPS fix available; capped identification to \(nationalAgreementRank.rawValue) where national and worldwide lists agree.")
            }
        }

        // 8. Execute 70% cumulative probability taxonomic roll-up (`species -> genus -> family -> order -> class`).
        // Never emit `.kingdom` ("Plantae (Kingdom)" / "Animalia (Kingdom)") as a positive wildlife tag (`classify.py:48-52`):
        // if not even a taxonomic class reaches 70% confidence, report `isWildlife: false` ("No Wildlife Detected").
        let (rolledPrimary, alternatives) = Self.rollUpTaxonomy(
            taxa: taxa,
            probabilities: probabilities,
            localCounts: hasLocalPool ? localCountsByIndex : nil,
            minimumRank: minimumRank,
            threshold: Self.rollUpConfidenceThreshold
        )
        if rolledPrimary.rank == .kingdom || !rolledPrimary.isWildlife {
            notes.append("No taxonomic class reached 70% confidence; skipping uncertain wildlife tag.")
            let uncertain = SpeciesCandidate(
                commonName: "No Wildlife Detected",
                scientificName: "",
                taxonomicGroup: "Non-Wildlife",
                familyName: nil,
                rank: .kingdom,
                confidence: rolledPrimary.confidence,
                localObservationCount: nil,
                isWildlife: false
            )
            return SpeciesPrediction(
                primary: uncertain,
                alternatives: alternatives,
                hasOverconfidenceWarning: false,
                isOutOfRangeOrCaptiveWarning: false,
                diagnosticNote: notes.joined(separator: " "),
                isOnlineVerified: false,
                subjectBoundingBox: nil
            )
        }
        let primary = rolledPrimary

        // 9. Overconfidence caveat when confidence >= 0.90 (`README.md`: all 4 likely errors scored 97-98%).
        let hasOverconfidenceWarning = primary.confidence >= Self.overconfidenceWarningThreshold
        if hasOverconfidenceWarning {
            notes.append("High offline confidence (≥90%) is not proof—cryptic look-alikes can still score >95%. Verify field marks or use opt-in online verification.")
        }

        return SpeciesPrediction(
            primary: primary,
            alternatives: alternatives,
            hasOverconfidenceWarning: hasOverconfidenceWarning,
            isOutOfRangeOrCaptiveWarning: isOutOfRangeOrCaptive,
            diagnosticNote: notes.isEmpty ? nil : notes.joined(separator: " "),
            isOnlineVerified: false,
            subjectBoundingBox: primary.isWildlife ? resolvedSubjectBox : nil
        )
    }

    // MARK: - Taxonomic Roll-Up & Softmax Helpers

    /// Vectorized, numerically stable single-precision softmax using `Accelerate` (`vDSP` max-shift,
    /// `vvexpf`, `vDSP_sve`, and `vDSP_vsdiv`) over `36,059+` species logits.
    ///
    /// Args:
    ///   logits: Unnormalized single-precision logit scores.
    ///
    /// Returns:
    ///   Probability distribution of identical length summing to `1.0`.
    public static func softmax(_ logits: [Float]) -> [Float] {
        let count = logits.count
        guard count > 0 else { return [] }

        var maxLogit: Float = 0
        vDSP_maxv(logits, 1, &maxLogit, vDSP_Length(count))
        guard maxLogit.isFinite else {
            let uniform = 1.0 / Float(count)
            return [Float](repeating: uniform, count: count)
        }

        var shifted = [Float](repeating: 0, count: count)
        var negMax = -maxLogit
        vDSP_vsadd(logits, 1, &negMax, &shifted, 1, vDSP_Length(count))

        var exps = [Float](repeating: 0, count: count)
        var n = Int32(count)
        vvexpf(&exps, shifted, &n)

        var sumExp: Float = 0
        vDSP_sve(exps, 1, &sumExp, vDSP_Length(count))
        guard sumExp > 0, sumExp.isFinite else {
            let uniform = 1.0 / Float(count)
            return [Float](repeating: uniform, count: count)
        }

        var probs = [Float](repeating: 0, count: count)
        vDSP_vsdiv(exps, 1, &sumExp, &probs, 1, vDSP_Length(count))
        return probs
    }

    /// Vectorized, numerically stable double-precision softmax using `Accelerate` (`vDSP` + `vvexp`).
    ///
    /// Args:
    ///   logits: Unnormalized double-precision logit scores.
    ///
    /// Returns:
    ///   Probability distribution of identical length summing to `1.0`.
    public static func softmax(_ logits: [Double]) -> [Double] {
        let count = logits.count
        guard count > 0 else { return [] }

        var maxLogit: Double = 0
        vDSP_maxvD(logits, 1, &maxLogit, vDSP_Length(count))
        guard maxLogit.isFinite else {
            let uniform = 1.0 / Double(count)
            return [Double](repeating: uniform, count: count)
        }

        var shifted = [Double](repeating: 0, count: count)
        var negMax = -maxLogit
        vDSP_vsaddD(logits, 1, &negMax, &shifted, 1, vDSP_Length(count))

        var exps = [Double](repeating: 0, count: count)
        var n = Int32(count)
        vvexp(&exps, shifted, &n)

        var sumExp: Double = 0
        vDSP_sveD(exps, 1, &sumExp, vDSP_Length(count))
        guard sumExp > 0, sumExp.isFinite else {
            let uniform = 1.0 / Double(count)
            return [Double](repeating: uniform, count: count)
        }

        var probs = [Double](repeating: 0, count: count)
        vDSP_vsdivD(exps, 1, &sumExp, &probs, 1, vDSP_Length(count))
        return probs
    }

    private static func resolveSubjectBoundingBox(
        forTaxonIndex taxonIndex: Int,
        bank: SpeciesTaxonomyBank,
        cropEmbeddings: [[Float]],
        extractedCrops: [ExtractedSpeciesCrop]
    ) -> NormalizedBoundingBox? {
        guard !extractedCrops.isEmpty else { return nil }
        let subjectIndices = extractedCrops.indices.filter { idx in
            let crop = extractedCrops[idx]
            return (crop.source == "foreground" || crop.source == "saliency") && crop.tightSubjectBox != nil
        }
        if !subjectIndices.isEmpty,
           !cropEmbeddings.isEmpty,
           let winningIdx = bank.bestSubjectCropIndex(
               forTaxonIndex: taxonIndex,
               cropEmbeddings: cropEmbeddings,
               subjectCropIndices: subjectIndices
           ),
           let winningBox = extractedCrops[winningIdx].tightSubjectBox {
            return winningBox
        }
        return extractedCrops.compactMap(\.tightSubjectBox).first
    }

    private static func rollUpTaxonomy(
        taxa: [SpeciesTaxonRecord],
        probabilities: [Float],
        localCounts: [Int]?,
        minimumRank: TaxonomicRank,
        threshold: Double
    ) -> (primary: SpeciesCandidate, alternatives: [SpeciesCandidate]) {
        let orderedRanks: [TaxonomicRank] = [.species, .genus, .family, .order, .classRank, .kingdom]
        let startIndex = orderedRanks.firstIndex(of: minimumRank) ?? 0

        var bestFallbackCandidates: [SpeciesCandidate] = []

        for rank in orderedRanks[startIndex...] {
            let ranked = aggregateCandidates(
                at: rank,
                taxa: taxa,
                probabilities: probabilities,
                localCounts: localCounts
            )
            if !ranked.isEmpty {
                bestFallbackCandidates = ranked
                if ranked[0].confidence >= threshold {
                    return (ranked[0], Array(ranked.dropFirst().prefix(3)))
                }
            }
        }

        if let first = bestFallbackCandidates.first {
            return (first, Array(bestFallbackCandidates.dropFirst().prefix(3)))
        }

        // Unreachable for non-empty banks, but guarded safely without force unwraps.
        let fallback = SpeciesCandidate(
            commonName: "No Wildlife Detected",
            scientificName: "",
            taxonomicGroup: "Non-Wildlife",
            familyName: nil,
            rank: .kingdom,
            confidence: 0.0,
            localObservationCount: nil,
            isWildlife: false
        )
        return (fallback, [])
    }

    private static func aggregateCandidates(
        at rank: TaxonomicRank,
        taxa: [SpeciesTaxonRecord],
        probabilities: [Float],
        localCounts: [Int]?
    ) -> [SpeciesCandidate] {
        if rank == .species {
            // Fast O(N) top-5 selection across 36,000+ taxa without sorting all 36,000 indices.
            var topIndices: [Int] = []
            topIndices.reserveCapacity(6)
            for idx in 0..<taxa.count {
                let p = probabilities[idx]
                if topIndices.count < 5 || p > probabilities[topIndices[topIndices.count - 1]] {
                    let insertPos = topIndices.firstIndex { p > probabilities[$0] } ?? topIndices.count
                    topIndices.insert(idx, at: insertPos)
                    if topIndices.count > 5 {
                        topIndices.removeLast()
                    }
                }
            }
            return topIndices.map { idx in
                let t = taxa[idx]
                return SpeciesCandidate(
                    commonName: t.commonName,
                    scientificName: t.scientificName,
                    taxonomicGroup: t.taxonomicGroup,
                    familyName: t.family.isEmpty ? nil : t.family,
                    rank: .species,
                    confidence: Double(probabilities[idx]),
                    localObservationCount: localCounts?[idx],
                    isWildlife: true
                )
            }
        }

        struct Bucket {
            let scientificName: String
            var totalProb: Double
            var bestMemberIdx: Int
            var bestMemberProb: Double
            var totalLocalObs: Int
            var hasLocalObs: Bool
        }

        var buckets: [String: Bucket] = [:]
        for i in 0..<taxa.count {
            let name = rankName(for: taxa[i], rank: rank)
            guard !name.isEmpty else { continue }
            let key = name.lowercased()
            let prob = Double(probabilities[i])
            let obs = localCounts?[i] ?? 0
            if var existing = buckets[key] {
                existing.totalProb += prob
                if prob > existing.bestMemberProb {
                    existing.bestMemberProb = prob
                    existing.bestMemberIdx = i
                }
                if localCounts != nil {
                    existing.totalLocalObs += obs
                    existing.hasLocalObs = true
                }
                buckets[key] = existing
            } else {
                buckets[key] = Bucket(
                    scientificName: name,
                    totalProb: prob,
                    bestMemberIdx: i,
                    bestMemberProb: prob,
                    totalLocalObs: obs,
                    hasLocalObs: localCounts != nil
                )
            }
        }

        return buckets.values
            .sorted { $0.totalProb > $1.totalProb }
            .prefix(5)
            .map { bucket in
                let rep = taxa[bucket.bestMemberIdx]
                let displayCommon: String
                switch rank {
                case .genus:
                    displayCommon = "\(bucket.scientificName) (Genus)"
                case .family:
                    displayCommon = "\(bucket.scientificName) (Family)"
                case .order:
                    displayCommon = "\(bucket.scientificName) (Order)"
                case .classRank:
                    displayCommon = "\(rep.taxonomicGroup) (\(bucket.scientificName))"
                case .kingdom:
                    displayCommon = "\(bucket.scientificName) (Kingdom)"
                case .species:
                    displayCommon = rep.commonName
                }
                let resolvedFamilyName: String?
                switch rank {
                case .species, .genus:
                    resolvedFamilyName = rep.family.isEmpty ? nil : rep.family
                case .family:
                    resolvedFamilyName = bucket.scientificName.isEmpty ? nil : bucket.scientificName
                case .order, .classRank, .kingdom:
                    resolvedFamilyName = nil
                }
                return SpeciesCandidate(
                    commonName: displayCommon,
                    scientificName: bucket.scientificName,
                    taxonomicGroup: rep.taxonomicGroup,
                    familyName: resolvedFamilyName,
                    rank: rank,
                    confidence: min(1.0, bucket.totalProb),
                    localObservationCount: bucket.hasLocalObs ? bucket.totalLocalObs : nil,
                    isWildlife: true
                )
            }
    }

    private static func nationalVsWorldwideAgreementRank(
        similarities: [Float],
        taxa: [SpeciesTaxonRecord],
        canonicalKeys: [String],
        nationalCounts: [String: Int],
        worldTop: SpeciesTaxonRecord
    ) -> TaxonomicRank {
        var bestNationalIdx: Int?
        var bestNationalLogit: Double = -.greatestFiniteMagnitude
        for i in 0..<taxa.count {
            guard let count = nationalCounts[canonicalKeys[i]], count > 0 else { continue }
            let logit = visualLogitScale * Double(similarities[i]) + localPriorWeight * log(1.0 + Double(count))
            if logit > bestNationalLogit {
                bestNationalLogit = logit
                bestNationalIdx = i
            }
        }
        guard let idx = bestNationalIdx else { return .species }
        let natTop = taxa[idx]

        if TaxonNameNormalizer.areEquivalent(natTop.scientificName, worldTop.scientificName) { return .species }
        if natTop.genus.caseInsensitiveCompare(worldTop.genus) == .orderedSame { return .genus }
        if natTop.family.caseInsensitiveCompare(worldTop.family) == .orderedSame { return .family }
        if natTop.order.caseInsensitiveCompare(worldTop.order) == .orderedSame { return .order }
        if natTop.className.caseInsensitiveCompare(worldTop.className) == .orderedSame { return .classRank }
        return .kingdom
    }

    private static func rankName(for taxon: SpeciesTaxonRecord, rank: TaxonomicRank) -> String {
        switch rank {
        case .species: return taxon.scientificName
        case .genus: return taxon.genus
        case .family: return taxon.family
        case .order: return taxon.order
        case .classRank: return taxon.className
        case .kingdom: return taxon.kingdom
        }
    }

    private static func isWildCanid(_ taxon: SpeciesTaxonRecord) -> Bool {
        let canonical = taxon.canonicalKey
        if canonical.contains("familiaris") { return false }
        let wildCanidGenera: Set<String> = ["canis", "lycaon", "cuon", "chrysocyon"]
        if wildCanidGenera.contains(taxon.genus.lowercased()) {
            return true
        }
        let lowerCommon = taxon.commonName.lowercased()
        return lowerCommon.contains("wolf") || lowerCommon.contains("coyote") || lowerCommon.contains("jackal")
    }

    private static func rankDepth(_ rank: TaxonomicRank) -> Int {
        switch rank {
        case .species: return 0
        case .genus: return 1
        case .family: return 2
        case .order: return 3
        case .classRank: return 4
        case .kingdom: return 5
        }
    }

    private static func coarserRank(_ a: TaxonomicRank, _ b: TaxonomicRank) -> TaxonomicRank {
        rankDepth(a) >= rankDepth(b) ? a : b
    }

    private static let biologicalVisionConcepts: [String] = [
        // Coarse fauna
        "animal", "wildlife", "fauna", "bird", "avian", "aves", "mammal", "insect", "arthropod",
        "reptile", "amphibian", "fish", "arachnid", "invertebrate", "mollusk", "crustacean",
        "marine_invertebrates", "marine_life",
        // Specific bird labels
        "raptor", "waterfowl", "seabird", "songbird", "shorebird", "poultry", "feather",
        "owl", "hawk", "eagle", "falcon", "duck", "goose", "swan", "gull", "heron", "egret",
        "sparrow", "finch", "warbler", "hummingbird", "woodpecker", "crow", "raven", "jay",
        "pelican", "cormorant", "parrot", "pigeon", "dove", "kingfisher",
        // Specific mammal labels
        "canine", "feline", "dog", "puppy", "cat", "wolf", "fox", "coyote", "deer", "elk", "moose",
        "bear", "squirrel", "rabbit", "hare", "rodent", "ungulate", "horse", "bison", "seal",
        "whale", "dolphin", "otter", "primate", "monkey", "bat",
        // Specific reptile / amphibian / fish / insect / invertebrate labels
        "lizard", "snake", "turtle", "tortoise", "gecko", "iguana", "crocodile", "alligator",
        "frog", "toad", "salamander", "newt", "shark", "trout", "salmon",
        "butterfly", "moth", "bee", "wasp", "ant", "beetle", "dragonfly", "damselfly", "bug",
        "caterpillar", "spider", "scorpion", "snail", "crab",
        // Flora & fungi
        "plant", "flower", "tree", "flora", "cactus", "succulent", "leaf", "foliage",
        "blossom", "bloom", "wildflower", "fern", "moss", "shrub", "herb", "grass",
        "vegetation", "conifer", "pine", "oak", "palm", "botanical",
        "fungus", "fungi", "mushroom", "toadstool", "lichen"
    ]

    private static func hasStrongVisionBiologicalSignal(in labels: [SceneClassification]) -> Bool {
        labels.contains { item in
            guard item.confidence >= 0.25 else { return false }
            let id = item.identifier.lowercased()
            return biologicalVisionConcepts.contains { concept in
                if id == concept { return true }
                if concept.count >= 4, id.contains(concept) { return true }
                return id.split(separator: "_").contains { $0 == Substring(concept) }
            }
        }
    }
}
