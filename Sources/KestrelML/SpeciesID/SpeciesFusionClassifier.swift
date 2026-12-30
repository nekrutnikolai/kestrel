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
        encoderDiagnostic: String? = nil
    ) throws -> SpeciesPrediction {
        let similarities = try bank.aggregateMultiCropSimilarities(for: cropEmbeddings)
        let negativeSim = bank.maxNegativePromptSimilarity(for: cropEmbeddings)
        return classify(
            aggregatedSimilarities: similarities,
            maxNegativePromptSimilarity: negativeSim,
            bank: bank,
            location: location,
            visionSignals: visionSignals,
            encoderDiagnostic: encoderDiagnostic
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
    ///
    /// Returns:
    ///   Calibrated `SpeciesPrediction`.
    public func classify(
        aggregatedSimilarities: [Float],
        maxNegativePromptSimilarity: Float? = nil,
        bank: SpeciesTaxonomyBank,
        location: ResolvedSpeciesLocation,
        visionSignals: VisionWildlifeSignals,
        encoderDiagnostic: String? = nil
    ) -> SpeciesPrediction {
        let taxa = bank.taxa
        precondition(aggregatedSimilarities.count == taxa.count, "Similarities must align 1:1 with taxonomy bank.")

        var notes: [String] = []
        if let encoderDiagnostic, !encoderDiagnostic.isEmpty {
            notes.append(encoderDiagnostic)
        }
        if location.ignoredStaleAssetGPS {
            notes.append("Ignored asset GPS fix (>24h clock drift from capture time).")
        } else if location.source == .neighborRecovered, let delta = location.neighborDeltaSeconds {
            notes.append("Recovered GPS from neighbor photo captured \(Int((delta / 60.0).rounded())) min away.")
        }

        // 1. Worldwide visual ranking (un-prioritized).
        var worldBestIdx = 0
        var worldMax: Double = -.greatestFiniteMagnitude
        for i in 0..<taxa.count {
            let s = Double(aggregatedSimilarities[i])
            if s > worldMax {
                worldMax = s
                worldBestIdx = i
            }
        }
        let worldTopTaxon = taxa[worldBestIdx]

        // 2. Non-wildlife negative prompt / Vision gate (`classify.py:56-68`).
        // Returns `isWildlife: false` when negative non-wildlife prompts or strong Vision non-wildlife signals
        // outweigh biological taxa so batch auto-ID leaves buildings, people, vehicles, documents, and blank scenes untagged.
        let hasStrongVisionAnimalSignal: Bool = visionSignals.labels.contains { item in
            let id = item.identifier.lowercased()
            return item.confidence >= 0.25 && (
                id.contains("animal") || id.contains("bird") || id.contains("mammal") ||
                id.contains("insect") || id.contains("reptile") || id.contains("amphibian") ||
                id.contains("fish") || id.contains("wildlife")
            )
        }
        let negativePromptOutweighsWildlife: Bool = {
            guard let negSim = maxNegativePromptSimilarity else { return false }
            let margin = worldMax - Double(negSim)
            if visionSignals.isLikelyNonWildlife && !hasStrongVisionAnimalSignal {
                return margin < Self.minimumWildlifeMarginOverNegative + 0.04
            }
            if !hasStrongVisionAnimalSignal {
                return margin < Self.minimumWildlifeMarginOverNegative
            }
            return margin < -Self.negativePromptGateMargin
        }()
        let visionRejectsWeakWildlife = visionSignals.isLikelyNonWildlife && !hasStrongVisionAnimalSignal && worldMax < Self.weakWildlifeSimilarityCeiling

        if negativePromptOutweighsWildlife || visionRejectsWeakWildlife {
            let nonWildlifeConfidence: Double
            if let negSim = maxNegativePromptSimilarity {
                let probs = Self.softmax([Self.visualLogitScale * Double(negSim), Self.visualLogitScale * worldMax])
                nonWildlifeConfidence = min(0.99, max(0.50, probs.first ?? 0.75))
                notes.append(
                    String(
                        format: "Non-wildlife gate triggered (negative prompt similarity %.3f vs best wildlife %.3f).",
                        Double(negSim),
                        worldMax
                    )
                )
            } else {
                let topVisionConf = Double(visionSignals.labels.first?.confidence ?? 0.75)
                nonWildlifeConfidence = min(0.99, max(0.50, topVisionConf))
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
                isOnlineVerified: false
            )
        } else if visionSignals.isLikelyNonWildlife {
            notes.append("Apple Vision detected predominantly non-wildlife scene tags; verify subject crop.")
        }

        // 3. Resolve local observation counts using Latin-normalized canonical keys.
        var localCountsByIndex = [Int](repeating: 0, count: taxa.count)
        var hasLocalPool = false
        var localMax: Double = -.greatestFiniteMagnitude

        if let lat = location.latitude, let lon = location.longitude {
            let localQuery = bank.geoPrior.localObservations(latitude: lat, longitude: lon)
            if !localQuery.countsByCanonicalKey.isEmpty {
                hasLocalPool = true
                for i in 0..<taxa.count {
                    let count = localQuery.countsByCanonicalKey[taxa[i].canonicalKey] ?? 0
                    localCountsByIndex[i] = count
                    if count > 0 {
                        localMax = max(localMax, Double(aggregatedSimilarities[i]))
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
        // otherwise weight by national / global iNaturalist observation counts so obscure 2-record worldwide
        // taxa don't artificially dilute common wildlife confidence below the 70% roll-up threshold.
        var logits = [Double](repeating: 0, count: taxa.count)
        let applyLocalBoost = hasLocalPool && !isOutOfRangeOrCaptive
        let nationalMap = bank.geoPrior.nationalCountsByCanonicalKey
        let hasNationalCounts = !nationalMap.isEmpty
        for i in 0..<taxa.count {
            let s = Double(aggregatedSimilarities[i])
            let obsBoost: Double
            if applyLocalBoost {
                obsBoost = Self.localPriorWeight * log(1.0 + Double(localCountsByIndex[i]))
            } else if hasNationalCounts, let natObs = nationalMap[taxa[i].canonicalKey], natObs > 0 {
                obsBoost = Self.localPriorWeight * log(1.0 + Double(natObs))
            } else if taxa[i].globalObservationCount > 0 {
                obsBoost = Self.localPriorWeight * log(1.0 + Double(taxa[i].globalObservationCount))
            } else {
                obsBoost = 0.0
            }
            logits[i] = Self.visualLogitScale * s + obsBoost
        }

        let probabilities = Self.softmax(logits)

        // Find top-scoring species under calibrated posterior.
        var topSpeciesIdx = 0
        var topSpeciesProb = probabilities[0]
        for i in 1..<probabilities.count where probabilities[i] > topSpeciesProb {
            topSpeciesProb = probabilities[i]
            topSpeciesIdx = i
        }
        let topSpecies = taxa[topSpeciesIdx]
        let topLocalObs: Int? = hasLocalPool ? localCountsByIndex[topSpeciesIdx] : nil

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
                isOnlineVerified: false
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
                similarities: aggregatedSimilarities,
                taxa: taxa,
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
                isOnlineVerified: false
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
            isOnlineVerified: false
        )
    }

    // MARK: - Taxonomic Roll-Up & Softmax Helpers

    /// Numerically stable softmax transforming log-space logits into probabilities summing to `1.0`.
    ///
    /// Args:
    ///   logits: Unnormalized logit scores.
    ///
    /// Returns:
    ///   Probability distribution of identical length summing to `1.0`.
    public static func softmax(_ logits: [Double]) -> [Double] {
        guard !logits.isEmpty else { return [] }
        let maxLogit = logits.max() ?? 0
        var exps = [Double](repeating: 0, count: logits.count)
        var sumExp: Double = 0
        for i in 0..<logits.count {
            let e = exp(logits[i] - maxLogit)
            exps[i] = e
            sumExp += e
        }
        guard sumExp > 0, sumExp.isFinite else {
            let uniform = 1.0 / Double(logits.count)
            return [Double](repeating: uniform, count: logits.count)
        }
        return exps.map { $0 / sumExp }
    }

    private static func rollUpTaxonomy(
        taxa: [SpeciesTaxonRecord],
        probabilities: [Double],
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
        probabilities: [Double],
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
                    confidence: probabilities[idx],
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
            let prob = probabilities[i]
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
        nationalCounts: [String: Int],
        worldTop: SpeciesTaxonRecord
    ) -> TaxonomicRank {
        var bestNationalIdx: Int?
        var bestNationalLogit: Double = -.greatestFiniteMagnitude
        for i in 0..<taxa.count {
            guard let count = nationalCounts[taxa[i].canonicalKey], count > 0 else { continue }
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
}
