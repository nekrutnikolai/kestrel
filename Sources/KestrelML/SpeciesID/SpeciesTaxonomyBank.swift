import Accelerate
import Foundation
import KestrelCore

/// Latin scientific-name normalizer reconciling orthographic variants between TreeOfLife
/// text embeddings and iNaturalist/GBIF occurrence records (`docs/research/species-id/README.md`).
///
/// Handles:
/// - `ii` vs `i` genitive endings (e.g., *bigelowii* ↔ *bigelovii*, *douglasii* ↔ *douglasi`)
/// - `v` vs `w` Neo-Latin transliterations (e.g., *bigelovii* ↔ *bigelowii*, *lewisii* ↔ *levisii`)
/// - Latin gender suffix canonicalization on the specific epithet (`-us`/`-a`/`-um`, `-is`/`-e`, `-er`/`-ra`/`-rum`, etc.)
/// - Trinomial/author stripping down to canonical binomial keys.
public enum TaxonNameNormalizer {
    /// Produces a canonical lookup key for a scientific name so orthographic variants never silently miss.
    ///
    /// Args:
    ///   scientificName: Raw binomial or trinomial scientific name (e.g., `"Cylindropuntia bigelowii"`).
    ///
    /// Returns:
    ///   Canonical lowercase key (e.g., `"cylindropuntia bigelovi"`).
    public static func canonicalKey(for scientificName: String) -> String {
        let tokens = scientificName
            .lowercased()
            .replacingOccurrences(of: "×", with: " ")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }

        guard !tokens.isEmpty else { return "" }
        if tokens.count == 1 {
            return normalizeToken(tokens[0], isEpithet: false)
        }

        let genus = normalizeToken(tokens[0], isEpithet: false)
        let epithet = normalizeToken(tokens[1], isEpithet: true)
        return "\(genus) \(epithet)"
    }

    /// Returns whether two scientific names represent the same species under Latin orthographic equivalence.
    ///
    /// Args:
    ///   lhs: First scientific name.
    ///   rhs: Second scientific name.
    ///
    /// Returns:
    ///   `true` if both names normalize to identical non-empty canonical keys.
    public static func areEquivalent(_ lhs: String, _ rhs: String) -> Bool {
        let a = canonicalKey(for: lhs)
        let b = canonicalKey(for: rhs)
        return !a.isEmpty && a == b
    }

    private static func normalizeToken(_ token: String, isEpithet: Bool) -> String {
        // Normalize Neo-Latin v/w transliteration and ae/oe ligature variants.
        var value = token
            .replacingOccurrences(of: "w", with: "v")
            .replacingOccurrences(of: "æ", with: "ae")
            .replacingOccurrences(of: "œ", with: "oe")

        guard isEpithet, value.count >= 4 else { return value }

        // Normalize -ii -> -i genitive endings (bigelovii / bigelowii -> bigelovi).
        if value.hasSuffix("ii") {
            value = String(value.dropLast())
            return value
        }

        // Canonicalize common Latin adjective gender inflections on the specific epithet.
        let compoundSuffixes: [(suffix: String, canonical: String)] = [
            ("ensis", "ens"), ("ense", "ens"),
            ("alis", "al"), ("ale", "al"),
            ("aris", "ar"), ("are", "ar"),
            ("icus", "ic"), ("ica", "ic"), ("icum", "ic"),
            ("atus", "at"), ("ata", "at"), ("atum", "at"),
            ("osus", "os"), ("osa", "os"), ("osum", "os"),
            ("inus", "in"), ("ina", "in"), ("inum", "in"),
            ("ellus", "ell"), ("ella", "ell"), ("ellum", "ell"),
            ("ulus", "ul"), ("ula", "ul"), ("ulum", "ul")
        ]

        for mapping in compoundSuffixes where value.count > mapping.suffix.count + 2 && value.hasSuffix(mapping.suffix) {
            return String(value.dropLast(mapping.suffix.count)) + mapping.canonical
        }

        let simpleSuffixes: [(suffix: String, minStem: Int)] = [
            ("us", 3), ("um", 3), ("is", 3), ("ra", 3), ("rum", 3), ("er", 3), ("a", 3), ("e", 3)
        ]

        for rule in simpleSuffixes where value.count >= rule.suffix.count + rule.minStem && value.hasSuffix(rule.suffix) {
            return String(value.dropLast(rule.suffix.count))
        }

        return value
    }
}

/// Full taxonomic metadata record for a single entry in the offline BioCLIP species embedding bank.
public struct SpeciesTaxonRecord: Hashable, Codable, Sendable {
    public let scientificName: String
    public let commonName: String
    public let taxonomicGroup: String
    public let genus: String
    public let family: String
    public let order: String
    public let className: String
    public let kingdom: String
    public let globalObservationCount: Int

    /// Precomputed canonical spelling key for orthographic-tolerant matching.
    public var canonicalKey: String {
        TaxonNameNormalizer.canonicalKey(for: scientificName)
    }

    /// Creates a species taxon record.
    ///
    /// Args:
    ///   scientificName: Binomial scientific name (e.g., `"Falco sparverius"`).
    ///   commonName: Primary English common name (e.g., `"American Kestrel"`).
    ///   taxonomicGroup: Coarse UI filter bucket (e.g., `"Birds"`, `"Mammals"`, `"Reptiles"`, `"Plants"`).
    ///   genus: Taxonomic genus (defaults to the first token of `scientificName` when omitted).
    ///   family: Taxonomic family (e.g., `"Falconidae"`).
    ///   order: Taxonomic order (e.g., `"Falconiformes"`).
    ///   className: Taxonomic class (e.g., `"Aves"`).
    ///   kingdom: Taxonomic kingdom (e.g., `"Animalia"`).
    ///   globalObservationCount: Baseline global observation count for tie-breaking and diagnostics.
    public init(
        scientificName: String,
        commonName: String,
        taxonomicGroup: String,
        genus: String? = nil,
        family: String,
        order: String,
        className: String,
        kingdom: String = "Animalia",
        globalObservationCount: Int = 0
    ) {
        self.scientificName = scientificName
        self.commonName = commonName
        self.taxonomicGroup = taxonomicGroup
        self.genus = genus ?? scientificName.split(separator: " ").first.map(String.init) ?? scientificName
        self.family = family
        self.order = order
        self.className = className
        self.kingdom = kingdom
        self.globalObservationCount = globalObservationCount
    }
}

/// Regional occurrence cell used for offline adaptive-radius geo-prior queries (`50 → 400 km` until `10,000` observations).
public struct GeoPriorCell: Hashable, Codable, Sendable {
    public let latitude: Double
    public let longitude: Double
    public let observationCountsByScientificName: [String: Int]

    /// Creates a regional occurrence cell centered at `(latitude, longitude)`.
    ///
    /// Args:
    ///   latitude: Cell centroid latitude in WGS-84 degrees.
    ///   longitude: Cell centroid longitude in WGS-84 degrees.
    ///   observationCountsByScientificName: Mapping of scientific names to local observation counts.
    public init(
        latitude: Double,
        longitude: Double,
        observationCountsByScientificName: [String: Int]
    ) {
        self.latitude = latitude
        self.longitude = longitude
        self.observationCountsByScientificName = observationCountsByScientificName
    }
}

/// Offline geographic prior table supporting adaptive radius widening (`50 → 400 km`) and GPS-less national fallback.
public struct OfflineGeoPriorStore: Sendable {
    /// Minimum cumulative local observations targeted while widening search radius (`docs/research/species-id/README.md`).
    public static let targetObservationFloor: Int = 10_000
    /// Adaptive search radii in kilometers (`50 → 100 → 200 → 400 km`).
    public static let searchRadiiKilometers: [Double] = [50, 100, 200, 400]

    private struct NormalizedCell: Sendable {
        let latitude: Double
        let longitude: Double
        let totalObservations: Int
        let countsByCanonicalKey: [String: Int]
    }

    private let cells: [NormalizedCell]
    /// Optional national/default occurrence counts keyed by canonical scientific name (used when GPS is absent).
    public let nationalCountsByCanonicalKey: [String: Int]

    /// Creates an offline geo-prior store from regional cells and an optional national fallback table.
    ///
    /// Args:
    ///   cells: Geographic occurrence cells (e.g., H3 res 4–5 centroids).
    ///   nationalCounts: Optional national-level species observation counts for GPS-less cross-checking.
    public init(cells: [GeoPriorCell] = [], nationalCounts: [String: Int] = [:]) {
        self.cells = cells.map { cell in
            var normalized: [String: Int] = [:]
            normalized.reserveCapacity(cell.observationCountsByScientificName.count)
            var total = 0
            for (name, count) in cell.observationCountsByScientificName where count > 0 {
                let key = TaxonNameNormalizer.canonicalKey(for: name)
                if !key.isEmpty {
                    normalized[key, default: 0] += count
                    total += count
                }
            }
            return NormalizedCell(
                latitude: cell.latitude,
                longitude: cell.longitude,
                totalObservations: total,
                countsByCanonicalKey: normalized
            )
        }

        var normalizedNational: [String: Int] = [:]
        for (name, count) in nationalCounts where count > 0 {
            let key = TaxonNameNormalizer.canonicalKey(for: name)
            if !key.isEmpty {
                normalizedNational[key, default: 0] += count
            }
        }
        self.nationalCountsByCanonicalKey = normalizedNational
    }

    /// Queries local species observation counts around `(latitude, longitude)`, widening radius
    /// from `50 km` up to `400 km` until at least `10,000` total observations are accumulated.
    ///
    /// Args:
    ///   latitude: Query latitude in WGS-84 degrees.
    ///   longitude: Query longitude in WGS-84 degrees.
    ///
    /// Returns:
    ///   Tuple containing normalized local observation counts keyed by canonical scientific name,
    ///   the resolved search radius in km, and total aggregated local observations.
    public func localObservations(
        latitude: Double,
        longitude: Double
    ) -> (countsByCanonicalKey: [String: Int], radiusKm: Double, totalObservations: Int) {
        guard !cells.isEmpty else { return ([:], 0, 0) }

        let maxRadiusKm = Self.searchRadiiKilometers.last ?? 400.0
        var distances: [(cell: NormalizedCell, distanceKm: Double)] = []
        for cell in cells {
            // 400 km / 111 km/deg ≈ 3.60°; skip out-of-band latitudes before evaluating Haversine trig functions.
            guard abs(cell.latitude - latitude) <= 3.65 else { continue }
            let distanceKm = Self.haversineDistanceKm(
                lat1: latitude,
                lon1: longitude,
                lat2: cell.latitude,
                lon2: cell.longitude
            )
            if distanceKm <= maxRadiusKm {
                distances.append((cell, distanceKm))
            }
        }

        var lastCounts: [String: Int] = [:]
        var lastRadius: Double = Self.searchRadiiKilometers.last ?? 400
        var lastTotal = 0

        for radius in Self.searchRadiiKilometers {
            var counts: [String: Int] = [:]
            var total = 0
            for item in distances where item.distanceKm <= radius {
                total += item.cell.totalObservations
                for (key, count) in item.cell.countsByCanonicalKey {
                    counts[key, default: 0] += count
                }
            }
            lastCounts = counts
            lastRadius = radius
            lastTotal = total

            if total >= Self.targetObservationFloor {
                return (counts, radius, total)
            }
        }

        return (lastCounts, lastRadius, lastTotal)
    }

    /// Computes great-circle distance in kilometers using the Haversine formula.
    ///
    /// Args:
    ///   lat1: First latitude in degrees.
    ///   lon1: First longitude in degrees.
    ///   lat2: Second latitude in degrees.
    ///   lon2: Second longitude in degrees.
    ///
    /// Returns:
    ///   Great-circle distance in kilometers.
    public static func haversineDistanceKm(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let r = 6_371.0
        let dLat = (lat2 - lat1) * .pi / 180.0
        let dLon = (lon2 - lon1) * .pi / 180.0
        let rLat1 = lat1 * .pi / 180.0
        let rLat2 = lat2 * .pi / 180.0
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(rLat1) * cos(rLat2) * sin(dLon / 2) * sin(dLon / 2)
        let c = 2 * atan2(sqrt(a), sqrt(max(0.0, 1.0 - a)))
        return r * c
    }
}

/// Offline species embedding bank supporting fast Accelerate matrix-vector similarity scoring,
/// negative non-wildlife prompt gating, known look-alike blind-spot rollbacks, and geo-prior lookup.
public struct SpeciesTaxonomyBank: Sendable {
    /// Documented empirical blind-spot species whose canonical keys roll back to `.genus`
    /// (`docs/research/species-id/README.md`: teddybear cholla *C. bigelovii* collapsed into *C. fosbergii*).
    public static let knownGenusRollbackBlindSpots: [String: String] = [
        TaxonNameNormalizer.canonicalKey(for: "Cylindropuntia fosbergii"): "Known BioCLIP look-alike collapse between Cylindropuntia bigelovii and C. fosbergii; rolled back to genus.",
        TaxonNameNormalizer.canonicalKey(for: "Cylindropuntia bigelovii"): "Known BioCLIP look-alike collapse between Cylindropuntia bigelovii and C. fosbergii; rolled back to genus."
    ]

    /// Ordered taxon metadata aligned row-for-row with `embeddingsRowMajor`.
    public let taxa: [SpeciesTaxonRecord]
    /// Embedding dimensionality (typically `1024` for BioCLIP 2.5 Huge).
    public let embeddingDimension: Int
    /// Contiguous row-major `[taxa.count × embeddingDimension]` L2-normalized embedding matrix.
    public let embeddingsRowMajor: [Float]
    /// Optional negative-prompt embeddings (e.g., `"a building"`, `"a person"`) for non-wildlife rejection.
    public let negativePromptEmbeddings: [[Float]]
    /// Optional offline geo-prior store for local observation lookup and GPS-less national cross-checking.
    public let geoPrior: OfflineGeoPriorStore
    /// Canonical-key lookup index into `taxa`.
    public let indexByCanonicalKey: [String: Int]
    /// Precomputed Latin-normalized canonical keys aligned 1:1 with `taxa`.
    public let canonicalKeys: [String]
    /// Precomputed default prior boosts `Float(0.3 * log(1.0 + obs))` aligned 1:1 with `taxa`,
    /// using national occurrence counts when available or `globalObservationCount` otherwise.
    ///
    /// Eliminates `36,059` `Double` `log()` evaluations on every non-GPS or out-of-range photo.
    public let defaultPriorBoosts: [Float]

    /// Creates an in-memory species taxonomy and embedding bank.
    ///
    /// Args:
    ///   taxa: Ordered species taxonomy metadata records.
    ///   embeddingDimension: Width of each unit-normalized embedding vector (default `1024`).
    ///   embeddingsRowMajor: Flat row-major `[Float]` matrix of size `taxa.count * embeddingDimension`.
    ///   negativePromptEmbeddings: Optional negative-prompt unit vectors for non-wildlife gating.
    ///   geoPrior: Optional offline geographic occurrence store.
    ///
    /// Throws:
    ///   `SpeciesIDError.invalidTaxonomyBank` if matrix dimensions do not match `taxa.count * embeddingDimension`.
    public init(
        taxa: [SpeciesTaxonRecord],
        embeddingDimension: Int = BioCLIPNeuralEngineEncoder.embeddingDimension,
        embeddingsRowMajor: [Float],
        negativePromptEmbeddings: [[Float]] = [],
        geoPrior: OfflineGeoPriorStore = OfflineGeoPriorStore()
    ) throws {
        guard !taxa.isEmpty, embeddingDimension > 0 else {
            throw SpeciesIDError.invalidTaxonomyBank("Species bank must contain at least one taxon with positive embedding dimension.")
        }
        guard embeddingsRowMajor.count == taxa.count * embeddingDimension else {
            throw SpeciesIDError.invalidTaxonomyBank(
                "Embedding matrix length \(embeddingsRowMajor.count) does not match \(taxa.count) × \(embeddingDimension)."
            )
        }

        self.taxa = taxa
        self.embeddingDimension = embeddingDimension
        self.embeddingsRowMajor = embeddingsRowMajor
        self.negativePromptEmbeddings = negativePromptEmbeddings
        self.geoPrior = geoPrior

        var lookup: [String: Int] = [:]
        lookup.reserveCapacity(taxa.count)
        var keys: [String] = []
        keys.reserveCapacity(taxa.count)
        var priorBoosts = [Float](repeating: 0, count: taxa.count)

        let nationalMap = geoPrior.nationalCountsByCanonicalKey
        let hasNationalCounts = !nationalMap.isEmpty

        for (idx, taxon) in taxa.enumerated() {
            let key = taxon.canonicalKey
            keys.append(key)
            if !key.isEmpty, lookup[key] == nil {
                lookup[key] = idx
            }
            if hasNationalCounts, let natObs = nationalMap[key], natObs > 0 {
                priorBoosts[idx] = Float(0.3 * log(1.0 + Double(natObs)))
            } else if taxon.globalObservationCount > 0 {
                priorBoosts[idx] = Float(0.3 * log(1.0 + Double(taxon.globalObservationCount)))
            } else {
                priorBoosts[idx] = 0.0
            }
        }
        self.indexByCanonicalKey = lookup
        self.canonicalKeys = keys
        self.defaultPriorBoosts = priorBoosts
    }

    /// Loads a `SpeciesTaxonomyBank` from an installed model pack directory.
    ///
    /// Supports both:
    /// - Binary FP16/FP32 embedding matrix (`species_embeddings.fp16` / `species_embeddings.bin` / `species_embeddings.f32`)
    ///   paired with `species_taxonomy.json` (plus optional `geo_prior.json` / `negative_prompts.json`).
    /// - Self-contained JSON bank (`species_bank.json`) for lightweight or test packs.
    ///
    /// Args:
    ///   directoryURL: Installed model pack directory.
    ///
    /// Returns:
    ///   Loaded `SpeciesTaxonomyBank` ready for Accelerate dot-product scoring.
    ///
    /// Throws:
    ///   `SpeciesIDError.invalidTaxonomyBank` if no valid taxonomy/embedding files exist or dimensions mismatch.
    public static func load(from directoryURL: URL) throws -> SpeciesTaxonomyBank {
        let fm = FileManager.default
        let canonicalRoot = directoryURL.resolvingSymlinksInPath()

        let manifest: SpeciesModelPackManifest?
        let manifestURL = try validatedPackFileURL(relativePath: "manifest.json", in: canonicalRoot)
        if fm.fileExists(atPath: manifestURL.path) {
            let manifestData = try Data(contentsOf: manifestURL)
            manifest = try? JSONDecoder().decode(SpeciesModelPackManifest.self, from: manifestData)
        } else {
            manifest = nil
        }

        // Validate all manifest-referenced relative paths up front to block traversal/symlink escapes.
        if let relTax = manifest?.taxonomyFilename {
            _ = try validatedPackFileURL(relativePath: relTax, in: canonicalRoot)
        }
        if let relEmb = manifest?.embeddingsFilename {
            _ = try validatedPackFileURL(relativePath: relEmb, in: canonicalRoot)
        }
        if let relGeo = manifest?.geoPriorFilename {
            _ = try validatedPackFileURL(relativePath: relGeo, in: canonicalRoot)
        }

        let dim = manifest?.embeddingDimension ?? BioCLIPNeuralEngineEncoder.embeddingDimension

        // Option A: Combined JSON bank (`species_bank.json`).
        let combinedURL = try validatedPackFileURL(relativePath: "species_bank.json", in: canonicalRoot)
        if fm.fileExists(atPath: combinedURL.path) {
            let data = try Data(contentsOf: combinedURL)
            let decoded = try JSONDecoder().decode(CombinedJSONBank.self, from: data)
            var flat: [Float] = []
            flat.reserveCapacity(decoded.entries.count * (decoded.embeddingDimension ?? dim))
            var taxa: [SpeciesTaxonRecord] = []
            taxa.reserveCapacity(decoded.entries.count)
            let resolvedDim = decoded.embeddingDimension ?? decoded.entries.first?.embedding.count ?? dim

            for entry in decoded.entries {
                guard entry.embedding.count == resolvedDim else {
                    throw SpeciesIDError.invalidTaxonomyBank("Entry \(entry.taxon.scientificName) embedding length mismatch.")
                }
                let normalized = try BioCLIPNeuralEngineEncoder.l2Normalize(entry.embedding)
                flat.append(contentsOf: normalized)
                taxa.append(entry.taxon)
            }

            let geo: OfflineGeoPriorStore
            if let inlineGeo = decoded.geoPrior {
                geo = OfflineGeoPriorStore(cells: inlineGeo.cells ?? [], nationalCounts: inlineGeo.nationalCounts ?? [:])
            } else {
                geo = try loadOptionalGeoPrior(in: canonicalRoot, manifest: manifest)
            }

            return try SpeciesTaxonomyBank(
                taxa: taxa,
                embeddingDimension: resolvedDim,
                embeddingsRowMajor: flat,
                negativePromptEmbeddings: decoded.negativePromptEmbeddings ?? [],
                geoPrior: geo
            )
        }

        // Option B: Separate `species_taxonomy.json` + binary FP16/FP32 matrix.
        let taxonomyRelativePath = manifest?.taxonomyFilename ?? "species_taxonomy.json"
        let taxonomyURL = try validatedPackFileURL(relativePath: taxonomyRelativePath, in: canonicalRoot)
        guard fm.fileExists(atPath: taxonomyURL.path) else {
            throw SpeciesIDError.invalidTaxonomyBank("No species_bank.json or species_taxonomy.json found in \(directoryURL.path).")
        }
        let taxonomyData = try Data(contentsOf: taxonomyURL)
        let taxa = try JSONDecoder().decode([SpeciesTaxonRecord].self, from: taxonomyData)

        let candidateEmbeddingNames = [
            manifest?.embeddingsFilename,
            "species_embeddings.fp16",
            "species_embeddings.bin",
            "species_embeddings.f32"
        ].compactMap { $0 }

        var resolvedEmbeddingsURL: URL?
        for candidateName in candidateEmbeddingNames {
            let candidateURL = try validatedPackFileURL(relativePath: candidateName, in: canonicalRoot)
            if fm.fileExists(atPath: candidateURL.path) {
                resolvedEmbeddingsURL = candidateURL
                break
            }
        }
        guard let embeddingsURL = resolvedEmbeddingsURL else {
            throw SpeciesIDError.invalidTaxonomyBank("No binary species embeddings file found in \(directoryURL.path).")
        }

        let rawMatrixData = try Data(contentsOf: embeddingsURL, options: .mappedIfSafe)
        let expectedFloats = taxa.count * dim
        let matrixFloats: [Float]

        if rawMatrixData.count == expectedFloats * MemoryLayout<Float>.size {
            matrixFloats = rawMatrixData.withUnsafeBytes { raw in
                Array(raw.bindMemory(to: Float.self))
            }
        } else if rawMatrixData.count == expectedFloats * MemoryLayout<Float16>.size {
            var out = [Float](repeating: 0, count: expectedFloats)
            let convError: vImage_Error = rawMatrixData.withUnsafeBytes { srcRaw in
                out.withUnsafeMutableBytes { dstRaw in
                    guard let srcBase = srcRaw.baseAddress, let dstBase = dstRaw.baseAddress else {
                        return kvImageNullPointerArgument
                    }
                    var srcBuffer = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: srcBase),
                        height: vImagePixelCount(taxa.count),
                        width: vImagePixelCount(dim),
                        rowBytes: dim * MemoryLayout<Float16>.stride
                    )
                    var dstBuffer = vImage_Buffer(
                        data: dstBase,
                        height: vImagePixelCount(taxa.count),
                        width: vImagePixelCount(dim),
                        rowBytes: dim * MemoryLayout<Float>.stride
                    )
                    return vImageConvert_Planar16FtoPlanarF(&srcBuffer, &dstBuffer, 0)
                }
            }
            if convError != kvImageNoError {
                rawMatrixData.withUnsafeBytes { raw in
                    let fp16 = raw.bindMemory(to: Float16.self)
                    for i in 0..<expectedFloats {
                        out[i] = Float(fp16[i])
                    }
                }
            }
            matrixFloats = out
        } else {
            throw SpeciesIDError.invalidTaxonomyBank(
                "Binary embeddings size \(rawMatrixData.count) bytes does not match \(taxa.count) × \(dim) in FP16 or FP32."
            )
        }

        let geo = try loadOptionalGeoPrior(in: canonicalRoot, manifest: manifest)
        let negURL = try validatedPackFileURL(relativePath: "negative_prompts.json", in: canonicalRoot)
        let negatives = (try? Data(contentsOf: negURL)).flatMap {
            try? JSONDecoder().decode([[Float]].self, from: $0)
        } ?? []

        return try SpeciesTaxonomyBank(
            taxa: taxa,
            embeddingDimension: dim,
            embeddingsRowMajor: matrixFloats,
            negativePromptEmbeddings: negatives,
            geoPrior: geo
        )
    }

    /// Computes multi-crop cosine similarity scores `s_i = 0.5 * (max_c(E_c · X_i) + mean_c(E_c · X_i))`
    /// across all species in the bank using `Accelerate` (`vDSP_mmul`).
    ///
    /// Args:
    ///   cropEmbeddings: One or more L2-normalized `embeddingDimension`-d crop embeddings.
    ///
    /// Returns:
    ///   Array of aggregated similarity scores `s_i` aligned 1:1 with `taxa`.
    ///
    /// Throws:
    ///   `SpeciesIDError.invalidEmbeddingOutput` if `cropEmbeddings` is empty or any vector has the wrong dimension.
    public func aggregateMultiCropSimilarities(for cropEmbeddings: [[Float]]) throws -> [Float] {
        guard !cropEmbeddings.isEmpty else {
            throw SpeciesIDError.invalidEmbeddingOutput("At least one crop embedding is required.")
        }
        for emb in cropEmbeddings where emb.count != embeddingDimension {
            throw SpeciesIDError.invalidEmbeddingOutput(
                "Crop embedding dimension \(emb.count) does not match bank dimension \(embeddingDimension)."
            )
        }

        let speciesCount = taxa.count
        let cropCount = cropEmbeddings.count
        var maxSims = [Float](repeating: -.greatestFiniteMagnitude, count: speciesCount)
        var sumSims = [Float](repeating: 0, count: speciesCount)
        var singleCropScores = [Float](repeating: 0, count: speciesCount)

        for crop in cropEmbeddings {
            // Matrix-vector multiply: [speciesCount × dim] * [dim × 1] -> [speciesCount × 1]
            vDSP_mmul(
                embeddingsRowMajor, 1,
                crop, 1,
                &singleCropScores, 1,
                vDSP_Length(speciesCount),
                1,
                vDSP_Length(embeddingDimension)
            )
            vDSP_vmax(maxSims, 1, singleCropScores, 1, &maxSims, 1, vDSP_Length(speciesCount))
            vDSP_vadd(sumSims, 1, singleCropScores, 1, &sumSims, 1, vDSP_Length(speciesCount))
        }

        var meanSims = [Float](repeating: 0, count: speciesCount)
        var invCropCount = Float(cropCount)
        vDSP_vsdiv(sumSims, 1, &invCropCount, &meanSims, 1, vDSP_Length(speciesCount))

        var combined = [Float](repeating: 0, count: speciesCount)
        vDSP_vadd(maxSims, 1, meanSims, 1, &combined, 1, vDSP_Length(speciesCount))
        var half: Float = 0.5
        vDSP_vsmul(combined, 1, &half, &combined, 1, vDSP_Length(speciesCount))
        return combined
    }

    /// Computes maximum negative-prompt cosine similarity across all crops for non-wildlife gating.
    ///
    /// Args:
    ///   cropEmbeddings: Unit-normalized crop embeddings.
    ///
    /// Returns:
    ///   Highest cosine similarity against negative prompts (e.g., `"a building"`, `"a person"`), or `nil` if no negative prompts are loaded.
    public func maxNegativePromptSimilarity(for cropEmbeddings: [[Float]]) -> Float? {
        guard !negativePromptEmbeddings.isEmpty, !cropEmbeddings.isEmpty else { return nil }
        var best: Float = -.greatestFiniteMagnitude
        for neg in negativePromptEmbeddings where neg.count == embeddingDimension {
            for crop in cropEmbeddings where crop.count == embeddingDimension {
                var dot: Float = 0
                vDSP_dotpr(neg, 1, crop, 1, &dot, vDSP_Length(embeddingDimension))
                if dot > best { best = dot }
            }
        }
        return best.isFinite ? best : nil
    }

    /// Selects the candidate subject crop index whose embedding has the highest cosine similarity
    /// (`vDSP_dotpr`) to `taxa[taxonIndex]`'s row in `embeddingsRowMajor`.
    ///
    /// Args:
    ///   taxonIndex: Zero-based row index into `taxa` and `embeddingsRowMajor`.
    ///   cropEmbeddings: Unit-normalized crop embeddings aligned with the extracted multi-crop list.
    ///   subjectCropIndices: Candidate indices into `cropEmbeddings` corresponding to detected subject crops.
    ///
    /// Returns:
    ///   The crop index in `subjectCropIndices` with the highest cosine similarity to `taxa[taxonIndex]`,
    ///   or `nil` if `taxonIndex` is out of bounds or no valid subject embeddings exist.
    public func bestSubjectCropIndex(
        forTaxonIndex taxonIndex: Int,
        cropEmbeddings: [[Float]],
        subjectCropIndices: [Int]
    ) -> Int? {
        guard taxonIndex >= 0, taxonIndex < taxa.count, !subjectCropIndices.isEmpty else {
            return nil
        }
        let rowOffset = taxonIndex * embeddingDimension
        guard rowOffset + embeddingDimension <= embeddingsRowMajor.count else {
            return nil
        }

        var bestIndex: Int?
        var bestScore: Float = -.greatestFiniteMagnitude

        embeddingsRowMajor.withUnsafeBufferPointer { matrixPtr in
            guard let matrixBase = matrixPtr.baseAddress else { return }
            let taxonRow = matrixBase.advanced(by: rowOffset)
            for cropIdx in subjectCropIndices {
                guard cropIdx >= 0, cropIdx < cropEmbeddings.count else { continue }
                let embedding = cropEmbeddings[cropIdx]
                guard embedding.count == embeddingDimension else { continue }
                var dot: Float = 0
                embedding.withUnsafeBufferPointer { embPtr in
                    guard let embBase = embPtr.baseAddress else { return }
                    vDSP_dotpr(taxonRow, 1, embBase, 1, &dot, vDSP_Length(embeddingDimension))
                }
                if dot.isFinite, dot > bestScore {
                    bestScore = dot
                    bestIndex = cropIdx
                }
            }
        }

        return bestIndex
    }

    /// Computes cosine similarity (`vDSP_dotpr`) between a single unit-normalized crop embedding
    /// and `taxa[taxonIndex]`'s row in `embeddingsRowMajor`.
    public func taxonSimilarity(taxonIndex: Int, cropEmbedding: [Float]) -> Float? {
        guard taxonIndex >= 0, taxonIndex < taxa.count, cropEmbedding.count == embeddingDimension else {
            return nil
        }
        let rowOffset = taxonIndex * embeddingDimension
        guard rowOffset + embeddingDimension <= embeddingsRowMajor.count else {
            return nil
        }
        var dot: Float = 0
        embeddingsRowMajor.withUnsafeBufferPointer { matrixPtr in
            guard let matrixBase = matrixPtr.baseAddress else { return }
            let taxonRow = matrixBase.advanced(by: rowOffset)
            cropEmbedding.withUnsafeBufferPointer { embPtr in
                guard let embBase = embPtr.baseAddress else { return }
                vDSP_dotpr(taxonRow, 1, embBase, 1, &dot, vDSP_Length(embeddingDimension))
            }
        }
        return dot.isFinite ? dot : nil
    }

    /// Validates that a manifest-referenced relative path contains no traversal/backslash/absolute prefixes
    /// and resolves strictly inside `canonicalRoot` after symlink resolution.
    internal static func validatedPackFileURL(relativePath: String, in rootDirectory: URL) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw SpeciesIDError.invalidTaxonomyBank("Unsafe model pack relative path '\(relativePath)'.")
        }
        let components = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        for comp in components {
            if comp.isEmpty || comp == "." || comp == ".." {
                throw SpeciesIDError.invalidTaxonomyBank("Unsafe path traversal component in '\(relativePath)'.")
            }
        }

        let canonicalRootURL = rootDirectory.resolvingSymlinksInPath()
        let canonicalRootPath = canonicalRootURL.path
        let requiredPrefix = canonicalRootPath.hasSuffix("/") ? canonicalRootPath : canonicalRootPath + "/"
        let candidateURL = canonicalRootURL.appendingPathComponent(trimmed)
        let resolvedPath = candidateURL.resolvingSymlinksInPath().path
        guard resolvedPath.hasPrefix(requiredPrefix) else {
            throw SpeciesIDError.invalidTaxonomyBank("Path '\(relativePath)' escapes model pack directory.")
        }
        return candidateURL
    }

    private static func loadOptionalGeoPrior(
        in directoryURL: URL,
        manifest: SpeciesModelPackManifest?
    ) throws -> OfflineGeoPriorStore {
        let filename = manifest?.geoPriorFilename ?? "geo_prior.json"
        let url = try validatedPackFileURL(relativePath: filename, in: directoryURL)
        guard let data = try? Data(contentsOf: url),
              let payload = try? JSONDecoder().decode(GeoPriorFilePayload.self, from: data) else {
            return OfflineGeoPriorStore()
        }
        return OfflineGeoPriorStore(cells: payload.cells ?? [], nationalCounts: payload.nationalCounts ?? [:])
    }

    private struct CombinedJSONBank: Codable {
        struct Entry: Codable {
            let taxon: SpeciesTaxonRecord
            let embedding: [Float]
        }

        let embeddingDimension: Int?
        let entries: [Entry]
        let negativePromptEmbeddings: [[Float]]?
        let geoPrior: GeoPriorFilePayload?
    }

    private struct GeoPriorFilePayload: Codable {
        let cells: [GeoPriorCell]?
        let nationalCounts: [String: Int]?
    }
}
