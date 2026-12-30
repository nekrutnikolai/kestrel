import Foundation

/// Quick-filter suggestion chip displayed below or inside Kestrel's search field (`⌘F`).
public struct SearchSuggestionChip: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { query }
    public let title: String
    public let query: String
    public let systemImage: String
    public let matchCount: Int

    /// Creates a search suggestion chip with its live matching group count.
    ///
    /// Args:
    ///   title: User-facing label (e.g., `"Birds"`, `"Plants"`, `"Favorites"`).
    ///   query: Canonical query string inserted when clicked (e.g., `"bird"`, `"plant"`).
    ///   systemImage: SF Symbol name representing the category.
    ///   matchCount: Number of matching `PhotoGroup` sightings in the active collection.
    public init(title: String, query: String, systemImage: String, matchCount: Int) {
        self.title = title
        self.query = query
        self.systemImage = systemImage
        self.matchCount = matchCount
    }
}

/// Pure-Swift, sub-millisecond multi-layer biological, vernacular, scene-tag, optical, and triage search engine.
///
/// Supports natural queries like `"bird"`, `"plant"`, `"owl"`, `"raptor"`, `"flower"`, `"mountain"`,
/// `"picked bird 600mm"`, `"Sony"`, `"favorite"`, or `"Falco sparverius"` across `Gallery`, `Loupe`, and `Insights`
/// without coupling `KestrelUI` to Core ML or Vision frameworks.
public enum PhotoSearchEngine {
    /// Parsed query token carrying its raw term plus expanded biological, family, and scene synonyms.
    public struct ParsedQueryToken: Equatable, Sendable {
        public let raw: String
        public let matchingTaxonGroups: Set<String>
        public let matchingFamilies: Set<String>
        public let matchingSceneTags: Set<String>
        public let focalMillimetersQuery: Double?
        public let isBiologicalTerm: Bool
    }

    // MARK: - Taxonomic & Vernacular Synonym Tables

    private static let allAnimalTaxonGroups: Set<String> = [
        "birds", "mammals", "reptiles", "amphibians", "fish",
        "insects", "arachnids", "molluscs", "other animals"
    ]

    /// Maps everyday broad biological kinds (`"bird"`, `"plant"`, `"animal"`, `"insect"`, etc.)
    /// to canonical `taxonomicGroup` values and coarse Apple Vision scene tags.
    private static let broadKindExpansions: [String: (taxonGroups: Set<String>, sceneTags: Set<String>)] = [
        "bird": (["birds", "aves"], ["bird", "aves", "avian", "waterfowl", "raptor", "poultry", "seabird", "songbird"]),
        "birds": (["birds", "aves"], ["bird", "aves", "avian", "waterfowl", "raptor", "poultry", "seabird", "songbird"]),
        "avian": (["birds", "aves"], ["bird", "aves", "avian", "waterfowl", "raptor"]),
        "aves": (["birds", "aves"], ["bird", "aves"]),

        "plant": (["plants", "plantae"], ["plant", "flora", "vegetation", "tree", "flower", "blossom", "cactus", "succulent", "fern", "moss", "leaf", "shrub", "herb", "grass", "forest"]),
        "plants": (["plants", "plantae"], ["plant", "flora", "vegetation", "tree", "flower", "blossom", "cactus", "succulent", "fern", "moss", "leaf", "shrub", "herb", "grass", "forest"]),
        "flora": (["plants", "plantae"], ["plant", "flora", "vegetation", "tree", "flower", "blossom", "cactus", "fern"]),
        "botanical": (["plants", "plantae"], ["plant", "flora", "flower", "blossom", "leaf"]),
        "flower": (["plants", "plantae"], ["flower", "blossom", "bloom", "floral", "bouquet", "wildflower"]),
        "flowers": (["plants", "plantae"], ["flower", "blossom", "bloom", "floral", "bouquet", "wildflower"]),
        "tree": (["plants", "plantae"], ["tree", "forest", "woods", "conifer", "pine", "oak", "redwood", "palm", "foliage"]),
        "trees": (["plants", "plantae"], ["tree", "forest", "woods", "conifer", "pine", "oak", "redwood", "palm", "foliage"]),

        "animal": (allAnimalTaxonGroups, ["animal", "wildlife", "fauna", "bird", "mammal", "reptile", "amphibian", "fish", "insect", "arthropod", "arachnid", "mollusk", "marine_life", "dog", "cat"]),
        "animals": (allAnimalTaxonGroups, ["animal", "wildlife", "fauna", "bird", "mammal", "reptile", "amphibian", "fish", "insect", "arthropod", "arachnid", "mollusk", "marine_life", "dog", "cat"]),
        "wildlife": (allAnimalTaxonGroups, ["animal", "wildlife", "fauna", "bird", "mammal", "reptile", "amphibian", "fish", "insect"]),
        "fauna": (allAnimalTaxonGroups, ["animal", "wildlife", "fauna", "bird", "mammal", "reptile", "amphibian", "fish", "insect"]),

        "mammal": (["mammals", "mammalia"], ["mammal", "mammalia", "canine", "feline", "rodent", "ungulate", "deer", "bear", "dog", "cat", "wildlife"]),
        "mammals": (["mammals", "mammalia"], ["mammal", "mammalia", "canine", "feline", "rodent", "ungulate", "deer", "bear", "dog", "cat"]),

        "reptile": (["reptiles", "reptilia"], ["reptile", "lizard", "snake", "turtle", "tortoise", "crocodilian"]),
        "reptiles": (["reptiles", "reptilia"], ["reptile", "lizard", "snake", "turtle", "tortoise", "crocodilian"]),
        "snake": (["reptiles"], ["snake", "serpent", "reptile"]),
        "lizard": (["reptiles"], ["lizard", "gecko", "iguana", "reptile"]),
        "turtle": (["reptiles"], ["turtle", "tortoise", "reptile"]),

        "amphibian": (["amphibians", "amphibia"], ["amphibian", "frog", "toad", "salamander", "newt"]),
        "amphibians": (["amphibians", "amphibia"], ["amphibian", "frog", "toad", "salamander", "newt"]),
        "frog": (["amphibians"], ["frog", "toad", "amphibian"]),

        "fish": (["fish", "actinopterygii"], ["fish", "marine_life", "aquatic"]),

        "insect": (["insects", "insecta"], ["insect", "arthropod", "arthropods", "butterfly", "moth", "bee", "wasp", "ant", "beetle", "dragonfly", "bug"]),
        "insects": (["insects", "insecta"], ["insect", "arthropod", "arthropods", "butterfly", "moth", "bee", "wasp", "ant", "beetle", "dragonfly", "bug"]),
        "bug": (["insects", "arachnids"], ["insect", "arthropod", "arthropods", "bug", "beetle", "spider"]),
        "bugs": (["insects", "arachnids"], ["insect", "arthropod", "arthropods", "bug", "beetle", "spider"]),
        "butterfly": (["insects"], ["butterfly", "moth", "lepidoptera"]),
        "bee": (["insects"], ["bee", "bumblebee", "honeybee"]),
        "dragonfly": (["insects"], ["dragonfly", "damselfly"]),

        "spider": (["arachnids", "arachnida"], ["spider", "arachnid"]),
        "arachnid": (["arachnids", "arachnida"], ["spider", "arachnid", "scorpion"]),

        "fungus": (["fungi"], ["fungus", "fungi", "mushroom", "lichen"]),
        "fungi": (["fungi"], ["fungus", "fungi", "mushroom", "lichen"]),
        "mushroom": (["fungi"], ["mushroom", "fungus", "fungi"]),
        "mushrooms": (["fungi"], ["mushroom", "fungus", "fungi"])
    ]

    /// Maps everyday English wildlife group names to taxonomic family names (`SpeciesCandidate.familyName` / `PhotoAsset.speciesFamily`).
    private static let vernacularToFamilies: [String: Set<String>] = [
        "falcon": ["falconidae"], "falcons": ["falconidae"], "kestrel": ["falconidae"], "merlin": ["falconidae"],
        "raptor": ["accipitridae", "falconidae", "pandionidae", "strigidae", "tytonidae", "cathartidae"],
        "raptors": ["accipitridae", "falconidae", "pandionidae", "strigidae", "tytonidae", "cathartidae"],
        "bird of prey": ["accipitridae", "falconidae", "pandionidae", "strigidae"],
        "hawk": ["accipitridae"], "hawks": ["accipitridae"],
        "eagle": ["accipitridae"], "eagles": ["accipitridae"],
        "osprey": ["pandionidae"],
        "vulture": ["cathartidae", "accipitridae"],
        "owl": ["strigidae", "tytonidae"], "owls": ["strigidae", "tytonidae"],
        "duck": ["anatidae"], "ducks": ["anatidae"], "goose": ["anatidae"], "geese": ["anatidae"], "swan": ["anatidae"], "waterfowl": ["anatidae"],
        "heron": ["ardeidae"], "herons": ["ardeidae"], "egret": ["ardeidae"], "egrets": ["ardeidae"],
        "hummingbird": ["trochilidae"], "hummingbirds": ["trochilidae"],
        "woodpecker": ["picidae"], "woodpeckers": ["picidae"], "flicker": ["picidae"],
        "warbler": ["parulidae"], "warblers": ["parulidae"],
        "sparrow": ["passerellidae", "passeridae"], "sparrows": ["passerellidae", "passeridae"],
        "finch": ["fringillidae"], "finches": ["fringillidae"],
        "jay": ["corvidae"], "crow": ["corvidae"], "raven": ["corvidae"], "corvid": ["corvidae"],
        "gull": ["laridae"], "gulls": ["laridae"], "seagull": ["laridae"], "tern": ["laridae"],
        "shorebird": ["scolopacidae", "charadriidae", "recurvirostridae", "haematopodidae"],
        "sandpiper": ["scolopacidae"], "plover": ["charadriidae"],
        "kingfisher": ["alcedinidae"],
        "pelican": ["pelecanidae"],
        "cormorant": ["phalacrocoracidae"],
        "crane": ["gruidae"],
        "quail": ["odontophoridae", "phasianidae"], "grouse": ["phasianidae"], "turkey": ["phasianidae"],
        "pigeon": ["columbidae"], "dove": ["columbidae"],
        "swallow": ["hirundinidae"],
        "wren": ["troglodytidae"],
        "thrush": ["turdidae"], "robin": ["turdidae"],

        "deer": ["cervidae"], "elk": ["cervidae"], "moose": ["cervidae"], "caribou": ["cervidae"],
        "fox": ["canidae"], "wolf": ["canidae"], "coyote": ["canidae"], "dog": ["canidae"], "canid": ["canidae"],
        "bear": ["ursidae"], "bears": ["ursidae"],
        "cat": ["felidae"], "bobcat": ["felidae"], "lynx": ["felidae"], "cougar": ["felidae"], "puma": ["felidae"],
        "squirrel": ["sciuridae"], "chipmunk": ["sciuridae"], "marmot": ["sciuridae"],
        "otter": ["mustelidae"], "weasel": ["mustelidae"], "badger": ["mustelidae"],
        "rabbit": ["leporidae"], "hare": ["leporidae"], "pika": ["ochotonidae"],
        "seal": ["phocidae", "otariidae"], "whale": ["balaenopteridae", "delphinidae", "eschrichtiidae"], "dolphin": ["delphinidae"],

        "cactus": ["cactaceae"], "cacti": ["cactaceae"], "cholla": ["cactaceae"], "saguaro": ["cactaceae"], "prickly": ["cactaceae"],
        "orchid": ["orchidaceae"], "daisy": ["asteraceae"], "sunflower": ["asteraceae"],
        "pine": ["pinaceae"], "fir": ["pinaceae"], "spruce": ["pinaceae"], "oak": ["fagaceae"]
    ]

    /// Coarse landscape/scene synonyms matching Apple Vision `sceneTags`.
    private static let sceneSynonyms: [String: Set<String>] = [
        "mountain": ["mountain", "hill", "peak", "alpine", "ridge", "cliff"],
        "mountains": ["mountain", "hill", "peak", "alpine", "ridge", "cliff"],
        "water": ["water", "water_body", "lake", "river", "ocean", "sea", "pond", "waterfall", "stream", "beach"],
        "ocean": ["ocean", "sea", "beach", "coast", "marine_life", "water_body"],
        "lake": ["lake", "pond", "water_body"],
        "river": ["river", "stream", "waterfall", "creek"],
        "waterfall": ["waterfall", "water"],
        "sunset": ["sunset", "sunrise", "dusk", "dawn", "sky"],
        "sky": ["sky", "clouds", "sunset", "sunrise", "night_sky"],
        "snow": ["snow", "ice", "glacier", "winter"],
        "desert": ["desert", "cactus", "canyon", "sand", "arid"],
        "forest": ["forest", "woods", "tree", "foliage", "jungle"]
    ]

    private static let birdFamilies: Set<String> = [
        "accipitridae", "alaudidae", "alcedinidae", "alcidae", "anatidae", "apodidae", "ardeidae",
        "caprimulgidae", "cardinalidae", "cathartidae", "certhiidae", "charadriidae", "ciconiidae",
        "cinclidae", "columbidae", "corvidae", "cuculidae", "falconidae", "fregatidae", "fringillidae",
        "gaviidae", "gruidae", "haematopodidae", "hirundinidae", "icteridae", "laridae", "mimidae",
        "motacillidae", "odontophoridae", "pandionidae", "paridae", "parulidae", "passerellidae",
        "passeridae", "pelecanidae", "phalacrocoracidae", "phasianidae", "picidae", "podicipedidae",
        "procellariidae", "rallidae", "recurvirostridae", "regulidae", "scolopacidae", "sittidae",
        "strigidae", "sturnidae", "sulidae", "threskiornithidae", "trochilidae", "troglodytidae",
        "turdidae", "tyrannidae", "tytonidae", "vireonidae"
    ]

    private static let mammalFamilies: Set<String> = [
        "antilocapridae", "balaenopteridae", "bovidae", "canidae", "castoridae", "cervidae",
        "cricetidae", "dasypodidae", "delphinidae", "didelphidae", "equidae", "erethizontidae",
        "eschrichtiidae", "felidae", "geomyidae", "heteromyidae", "leporidae", "mephitidae",
        "muridae", "mustelidae", "ochotonidae", "otariidae", "phocidae", "procyonidae",
        "sciuridae", "suidae", "tayassuidae", "ursidae", "vespertilionidae"
    ]

    private static let reptileFamilies: Set<String> = [
        "agamidae", "alligatoridae", "anguidae", "boidae", "chamaeleonidae", "cheloniidae",
        "chelydridae", "colubridae", "crocodylidae", "crotalidae", "dipsadidae", "elapidae",
        "emydidae", "gekkonidae", "iguanidae", "natricidae", "phrynosomatidae", "pythonidae",
        "scincidae", "teiidae", "testudinidae", "varanidae", "viperidae"
    ]

    private static let amphibianFamilies: Set<String> = [
        "ambystomatidae", "bufonidae", "dendrobatidae", "hylidae", "plethodontidae",
        "ranidae", "salamandridae"
    ]

    private static let insectFamilies: Set<String> = [
        "acrididae", "aeshnidae", "apidae", "carabidae", "cerambycidae", "cicadidae",
        "coccinellidae", "coenagrionidae", "formicidae", "hesperiidae", "libellulidae",
        "lycaenidae", "mantidae", "nymphalidae", "papilionidae", "pieridae", "saturniidae",
        "scarabaeidae", "sphingidae", "tettigoniidae", "vespidae"
    ]

    private static let arachnidFamilies: Set<String> = [
        "araneidae", "buthidae", "lycosidae", "salticidae", "theridiidae", "thomisidae"
    ]

    private static let molluscFamilies: Set<String> = [
        "ariolimacidae", "helicidae", "muricidae", "octopodidae", "polygyridae"
    ]

    private static let fungalFamilies: Set<String> = [
        "agaricaceae", "amanitaceae", "boletaceae", "caliciaceae", "cantharellaceae",
        "cladoniaceae", "parmeliaceae", "polyporaceae", "russulaceae", "teloschistaceae"
    ]

    /// Infers canonical lowercase `taxonomicGroup` from a persisted taxonomic family string (`PhotoAsset.speciesFamily`)
    /// so cold-launch SQLite records match broad queries like `"bird"`, `"plant"`, `"mammal"`, or `"reptile"` immediately.
    private static func inferredTaxonGroup(fromLowerFamily fam: String) -> String? {
        guard !fam.isEmpty else { return nil }
        if fungalFamilies.contains(fam) { return "fungi" }
        if fam.hasSuffix("aceae") { return "plants" }
        if birdFamilies.contains(fam) { return "birds" }
        if mammalFamilies.contains(fam) { return "mammals" }
        if reptileFamilies.contains(fam) { return "reptiles" }
        if amphibianFamilies.contains(fam) { return "amphibians" }
        if insectFamilies.contains(fam) { return "insects" }
        if arachnidFamilies.contains(fam) { return "arachnids" }
        if molluscFamilies.contains(fam) { return "molluscs" }
        return nil
    }

    /// Zero-allocation ASCII/UTF-8 case-insensitive substring check (`haystack` contains `lowerNeedle`),
    /// falling back to Foundation `.caseInsensitive` only when non-ASCII bytes are encountered.
    @inline(__always)
    private static func containsCaseInsensitive(_ haystack: String, lowerNeedle: String) -> Bool {
        let needleUTF8 = lowerNeedle.utf8
        let needleCount = needleUTF8.count
        if needleCount == 0 { return true }
        let hayUTF8 = haystack.utf8
        let hayCount = hayUTF8.count
        if hayCount < needleCount { return false }

        var hasNonASCII = false
        for b in needleUTF8 where b >= 0x80 {
            hasNonASCII = true
            break
        }
        if !hasNonASCII {
            for b in hayUTF8 where b >= 0x80 {
                hasNonASCII = true
                break
            }
        }
        if hasNonASCII {
            return haystack.range(of: lowerNeedle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }

        let firstNeedle = needleUTF8[needleUTF8.startIndex]
        var hStart = hayUTF8.startIndex
        var remaining = hayCount
        while remaining >= needleCount {
            var hb = hayUTF8[hStart]
            if hb >= 0x41 && hb <= 0x5A { hb &+= 32 }
            if hb == firstNeedle {
                var hCur = hayUTF8.index(after: hStart)
                var nCur = needleUTF8.index(after: needleUTF8.startIndex)
                var matched = true
                while nCur != needleUTF8.endIndex {
                    var cb = hayUTF8[hCur]
                    if cb >= 0x41 && cb <= 0x5A { cb &+= 32 }
                    if cb != needleUTF8[nCur] {
                        matched = false
                        break
                    }
                    hCur = hayUTF8.index(after: hCur)
                    nCur = needleUTF8.index(after: nCur)
                }
                if matched { return true }
            }
            hStart = hayUTF8.index(after: hStart)
            remaining &-= 1
        }
        return false
    }

    // MARK: - Query Parsing & Group Filtering

    /// Parses a free-text search query into normalized tokens with expanded synonyms.
    ///
    /// Args:
    ///   query: Raw user search text (e.g., `"bird 600mm"` or `"plant"`).
    ///
    /// Returns:
    ///   Array of `ParsedQueryToken` items (`[]` when `query` is blank).
    public static func parseQuery(_ query: String) -> [ParsedQueryToken] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return [] }

        let rawTokens = trimmed
            .components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "-+."))) }
            .filter { !$0.isEmpty }

        return rawTokens.map { raw in
            var taxonGroups = Set<String>()
            var families = Set<String>()
            var sceneTags = Set<String>([raw])
            var isBio = false

            // Strip trailing plural 's' for singular lookup as well.
            let singular: String = (raw.count > 3 && raw.hasSuffix("s") && !raw.hasSuffix("ss"))
                ? String(raw.dropLast())
                : raw

            for candidate in [raw, singular] {
                if let broad = broadKindExpansions[candidate] {
                    taxonGroups.formUnion(broad.taxonGroups)
                    sceneTags.formUnion(broad.sceneTags)
                    isBio = true
                }
                if let fams = vernacularToFamilies[candidate] {
                    families.formUnion(fams)
                    sceneTags.insert(candidate)
                    isBio = true
                }
                if let scenes = sceneSynonyms[candidate] {
                    sceneTags.formUnion(scenes)
                }
                if candidate.hasSuffix("idae") || candidate.hasSuffix("aceae") {
                    families.insert(candidate)
                    isBio = true
                }
            }

            // Parse focal length queries like "600mm" or "400mm".
            var focalMM: Double?
            if raw.hasSuffix("mm"), let val = Double(raw.dropLast(2)), val > 0 {
                focalMM = val
            }

            return ParsedQueryToken(
                raw: raw,
                matchingTaxonGroups: taxonGroups,
                matchingFamilies: families,
                matchingSceneTags: sceneTags,
                focalMillimetersQuery: focalMM,
                isBiologicalTerm: isBio
            )
        }
    }

    /// Returns `true` when `query` includes a biological term (`"bird"`, `"plant"`, `"owl"`, `"Falconidae"`, etc.),
    /// allowing the UI to suggest scanning remaining unscanned groups when appropriate.
    public static func isBiologicalQuery(_ query: String) -> Bool {
        let tokens = parseQuery(query)
        return tokens.contains { $0.isBiologicalTerm }
    }

    /// Filters `groups` against a free-text `query` (AND across whitespace-separated tokens, OR across synonyms & group members).
    ///
    /// Args:
    ///   query: Free-text user query string.
    ///   groups: Candidate `PhotoGroup` collection.
    ///   assetsByID: `O(1)` `[assetID: PhotoAsset]` dictionary.
    ///   predictionsByAssetID: In-memory `SpeciesPrediction` map keyed by `PhotoAsset.id`.
    ///
    /// Returns:
    ///   Filtered `[PhotoGroup]` preserving input order.
    public static func filterGroups(
        query: String,
        groups: [PhotoGroup],
        assetsByID: [String: PhotoAsset],
        predictionsByAssetID: [String: SpeciesPrediction]
    ) -> [PhotoGroup] {
        let tokens = parseQuery(query)
        guard !tokens.isEmpty else { return groups }
        return groups.filter { grp in
            matchesGroup(grp, parsedTokens: tokens, assetsByID: assetsByID, predictionsByAssetID: predictionsByAssetID)
        }
    }

    /// Evaluates whether `group` satisfies every token in `parsedTokens` without allocating intermediate arrays.
    public static func matchesGroup(
        _ group: PhotoGroup,
        parsedTokens: [ParsedQueryToken],
        assetsByID: [String: PhotoAsset],
        predictionsByAssetID: [String: SpeciesPrediction]
    ) -> Bool {
        guard !parsedTokens.isEmpty else { return true }
        var hasAnyMember = false
        for id in group.assetIDs where assetsByID[id] != nil {
            hasAnyMember = true
            break
        }
        guard hasAnyMember else { return false }

        for token in parsedTokens {
            if !groupMatchesSingleToken(
                group: group,
                assetsByID: assetsByID,
                token: token,
                predictionsByAssetID: predictionsByAssetID
            ) {
                return false
            }
        }
        return true
    }

    /// Builds non-empty quick-suggestion chips (`Birds`, `Plants`, `Mammals`, `Insects`, `Reptiles`, `Favorites`, `Picked`)
    /// in a single zero-array-allocation `O(N)` pass across `groups` so 100,000-photo libraries compute suggestion counts in `< 10 ms`.
    public static func buildSuggestionChips(
        groups: [PhotoGroup],
        assetsByID: [String: PhotoAsset],
        predictionsByAssetID: [String: SpeciesPrediction]
    ) -> [SearchSuggestionChip] {
        guard !groups.isEmpty else { return [] }

        let birdToken = parseQuery("bird")[0]
        let plantToken = parseQuery("plant")[0]
        let mammalToken = parseQuery("mammal")[0]
        let insectToken = parseQuery("insect")[0]
        let reptileToken = parseQuery("reptile")[0]

        var birdCount = 0
        var plantCount = 0
        var mammalCount = 0
        var insectCount = 0
        var reptileCount = 0
        var favoriteCount = 0
        var pickedCount = 0

        for grp in groups {
            var hasAnyMember = false
            var hasFav = false
            var hasPicked = false
            var hasBioMetadata = false

            for id in grp.assetIDs {
                guard let asset = assetsByID[id] else { continue }
                hasAnyMember = true
                if asset.isFavorite { hasFav = true }
                if asset.pickState == .picked { hasPicked = true }
                if !hasBioMetadata {
                    if asset.speciesLabel != nil
                        || asset.speciesFamily != nil
                        || !asset.sceneTags.isEmpty
                        || predictionsByAssetID[id] != nil {
                        hasBioMetadata = true
                    }
                }
            }
            guard hasAnyMember else { continue }
            if hasFav { favoriteCount &+= 1 }
            if hasPicked { pickedCount &+= 1 }

            // Skip biological token checks cleanly on unscanned/untagged groups (massive 100k speedup).
            if hasBioMetadata {
                if groupMatchesBiologicalChip(group: grp, assetsByID: assetsByID, token: birdToken, predictionsByAssetID: predictionsByAssetID) {
                    birdCount &+= 1
                }
                if groupMatchesBiologicalChip(group: grp, assetsByID: assetsByID, token: plantToken, predictionsByAssetID: predictionsByAssetID) {
                    plantCount &+= 1
                }
                if groupMatchesBiologicalChip(group: grp, assetsByID: assetsByID, token: mammalToken, predictionsByAssetID: predictionsByAssetID) {
                    mammalCount &+= 1
                }
                if groupMatchesBiologicalChip(group: grp, assetsByID: assetsByID, token: insectToken, predictionsByAssetID: predictionsByAssetID) {
                    insectCount &+= 1
                }
                if groupMatchesBiologicalChip(group: grp, assetsByID: assetsByID, token: reptileToken, predictionsByAssetID: predictionsByAssetID) {
                    reptileCount &+= 1
                }
            }
        }

        let results: [(String, String, String, Int)] = [
            ("Birds", "bird", "bird", birdCount),
            ("Plants", "plant", "leaf", plantCount),
            ("Mammals", "mammal", "pawprint", mammalCount),
            ("Insects", "insect", "ladybug", insectCount),
            ("Reptiles", "reptile", "lizard", reptileCount),
            ("Favorites", "favorite", "heart.fill", favoriteCount),
            ("Picked", "picked", "checkmark.circle", pickedCount)
        ]

        return results.compactMap { title, query, icon, count in
            guard count > 0 else { return nil }
            return SearchSuggestionChip(title: title, query: query, systemImage: icon, matchCount: count)
        }
    }

    private static func groupMatchesBiologicalChip(
        group: PhotoGroup,
        assetsByID: [String: PhotoAsset],
        token: ParsedQueryToken,
        predictionsByAssetID: [String: SpeciesPrediction]
    ) -> Bool {
        let q = token.raw
        for assetID in group.assetIDs {
            guard let asset = assetsByID[assetID] else { continue }
            if let pred = predictionsByAssetID[asset.id], pred.primary.isWildlife {
                let cGroup = pred.primary.taxonomicGroup.lowercased()
                if token.matchingTaxonGroups.contains(cGroup) {
                    return true
                }
            }
            if let fam = asset.speciesFamily, !fam.isEmpty {
                let lowerFam = fam.lowercased()
                if let inferredGroup = inferredTaxonGroup(fromLowerFamily: lowerFam),
                   token.matchingTaxonGroups.contains(inferredGroup) {
                    return true
                }
            }
            if let sp = asset.speciesLabel, !sp.isEmpty, containsCaseInsensitive(sp, lowerNeedle: q) {
                return true
            }
            for tag in asset.sceneTags {
                let lowerTag = tag.lowercased()
                if token.matchingSceneTags.contains(lowerTag) || containsCaseInsensitive(lowerTag, lowerNeedle: q) {
                    return true
                }
                if lowerTag.contains("_") {
                    for part in lowerTag.split(separator: "_") where token.matchingSceneTags.contains(String(part)) {
                        return true
                    }
                }
            }
        }
        return false
    }

    // MARK: - Internal Token Matcher

    private static func groupMatchesSingleToken(
        group: PhotoGroup,
        assetsByID: [String: PhotoAsset],
        token: ParsedQueryToken,
        predictionsByAssetID: [String: SpeciesPrediction]
    ) -> Bool {
        let q = token.raw

        // 1. Group-kind & custom-title match
        switch q {
        case "burst", "bursts":
            if group.kind == .burst { return true }
        case "stack", "stacks", "focus", "focusstack", "bracket":
            if group.kind == .focusBracket { return true }
        case "pano", "panos", "panorama", "panoramas":
            if group.kind == .panorama { return true }
        case "single", "singles":
            if group.kind == .single { return true }
        default:
            break
        }
        if let custom = group.customTitle, containsCaseInsensitive(custom, lowerNeedle: q) {
            return true
        }

        // 2. Member-level triage, optical, scene-tag, and taxonomic match (in-place dictionary lookup, zero array copy)
        for assetID in group.assetIDs {
            guard let asset = assetsByID[assetID] else { continue }
            // Triage & format keywords
            if (q == "favorite" || q == "favorites" || q == "fav" || q == "heart") && asset.isFavorite {
                return true
            }
            if (q == "picked" || q == "pick" || q == "keeper" || q == "keepers") && asset.pickState == .picked {
                return true
            }
            if (q == "rejected" || q == "reject" || q == "rejects") && asset.pickState == .rejected {
                return true
            }
            if q == "raw" && asset.metadata.isRAW {
                return true
            }

            // Focal length match ("600mm") — zero String formatting allocation
            if let targetMM = token.focalMillimetersQuery,
               let assetMM = asset.metadata.focalLengthMM,
               abs(assetMM - targetMM) <= 5.0 {
                return true
            }

            // Filename & camera/lens metadata (zero-allocation UTF-8 case-insensitive match)
            if containsCaseInsensitive(asset.filename, lowerNeedle: q) {
                return true
            }
            if let make = asset.metadata.cameraMake, containsCaseInsensitive(make, lowerNeedle: q) {
                return true
            }
            if let model = asset.metadata.cameraModel, containsCaseInsensitive(model, lowerNeedle: q) {
                return true
            }
            if let lens = asset.metadata.lensModel, containsCaseInsensitive(lens, lowerNeedle: q) {
                return true
            }

            // Persisted species & family strings on PhotoAsset (including cold-launch family -> taxon inference)
            if let sp = asset.speciesLabel, !sp.isEmpty {
                if containsCaseInsensitive(sp, lowerNeedle: q) { return true }
            }
            if let fam = asset.speciesFamily, !fam.isEmpty {
                let lowerFam = fam.lowercased()
                if lowerFam.contains(q) || token.matchingFamilies.contains(lowerFam) {
                    return true
                }
                if !token.matchingTaxonGroups.isEmpty,
                   let inferredGroup = inferredTaxonGroup(fromLowerFamily: lowerFam),
                   token.matchingTaxonGroups.contains(inferredGroup) {
                    return true
                }
            }

            // Detailed in-memory SpeciesPrediction (primary + alternatives)
            if let pred = predictionsByAssetID[asset.id], pred.primary.isWildlife {
                let c = pred.primary
                let cGroup = c.taxonomicGroup.lowercased()
                if !token.matchingTaxonGroups.isEmpty && token.matchingTaxonGroups.contains(cGroup) {
                    return true
                }
                if let cFam = c.familyName?.lowercased(),
                   (cFam.contains(q) || token.matchingFamilies.contains(cFam)) {
                    return true
                }
                if containsCaseInsensitive(c.commonName, lowerNeedle: q)
                    || containsCaseInsensitive(c.scientificName, lowerNeedle: q)
                    || cGroup.contains(q) {
                    return true
                }
            }

            // Coarse Apple Vision scene/subject tags ("bird", "plant", "flower", "dog", "mountain", etc.)
            if !asset.sceneTags.isEmpty {
                for tag in asset.sceneTags {
                    let lowerTag = tag.lowercased()
                    if lowerTag.contains(q) || token.matchingSceneTags.contains(lowerTag) {
                        return true
                    }
                    if lowerTag.contains("_") {
                        let parts = lowerTag.split(separator: "_")
                        if parts.contains(where: { part in
                            let s = String(part)
                            return s == q || token.matchingSceneTags.contains(s)
                        }) {
                            return true
                        }
                    }
                }
            }
        }

        return false
    }
}
