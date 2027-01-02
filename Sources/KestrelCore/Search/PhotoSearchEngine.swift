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
/// `"bird 600mm"`, `"Sony"`, `"favorite"`, or `"Falco sparverius"` across `Gallery`, `Loupe`, and `Insights`
/// without coupling `KestrelUI` to Core ML or Vision frameworks.
///
/// Aligned with Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines/search-fields) for responsive instant filtering.
public enum PhotoSearchEngine {
    /// Parsed query token carrying its raw term plus expanded biological, family, and scene synonyms.
    public struct ParsedQueryToken: Equatable, Sendable {
        public let raw: String
        public let matchingTaxonGroups: Set<String>
        public let matchingFamilies: Set<String>
        public let matchingSceneTags: Set<String>
        public let focalMillimetersQuery: Double?
        public let isBiologicalTerm: Bool
        public let rawIsASCII: Bool

        public init(
            raw: String,
            matchingTaxonGroups: Set<String>,
            matchingFamilies: Set<String>,
            matchingSceneTags: Set<String>,
            focalMillimetersQuery: Double?,
            isBiologicalTerm: Bool
        ) {
            self.raw = raw
            self.matchingTaxonGroups = matchingTaxonGroups
            self.matchingFamilies = matchingFamilies
            self.matchingSceneTags = matchingSceneTags
            self.focalMillimetersQuery = focalMillimetersQuery
            self.isBiologicalTerm = isBiologicalTerm
            self.rawIsASCII = !raw.utf8.contains(where: { $0 >= 0x80 })
        }
    }

    private final class ParallelChunkBuffer<Element>: @unchecked Sendable {
        let count: Int
        private let buffer: UnsafeMutableBufferPointer<Element>

        init(repeating initial: Element, count: Int) {
            self.count = count
            let ptr = UnsafeMutablePointer<Element>.allocate(capacity: max(1, count))
            for i in 0..<count {
                ptr.advanced(by: i).initialize(to: initial)
            }
            self.buffer = UnsafeMutableBufferPointer(start: ptr, count: count)
        }

        deinit {
            if let base = buffer.baseAddress {
                base.deinitialize(count: count)
                base.deallocate()
            }
        }

        @inline(__always)
        subscript(index: Int) -> Element {
            get { buffer[index] }
            set { buffer[index] = newValue }
        }
    }

    private struct ChipCountAccumulator: Sendable {
        var bird: Int = 0
        var plant: Int = 0
        var mammal: Int = 0
        var insect: Int = 0
        var reptile: Int = 0
        var favorite: Int = 0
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

        "fungus": (["fungi"], fungiSceneTags),
        "fungi": (["fungi"], fungiSceneTags),
        "mushroom": (["fungi"], fungiSceneTags),
        "mushrooms": (["fungi"], fungiSceneTags)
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

    // MARK: - Shared Scene Category Tag Sets

    private static let peopleSceneTags: Set<String> = [
        "person", "people", "human", "portrait", "selfie", "crowd",
        "adult", "child", "baby", "toddler", "teen", "man", "woman",
        "hiker", "walker", "runner", "cyclist", "climber", "face", "pedestrian"
    ]

    private static let fungiSceneTags: Set<String> = [
        "fungi", "fungus", "mushroom", "toadstool", "lichen"
    ]

    private static let architectureSceneTags: Set<String> = [
        "architecture", "building", "structure", "house", "home", "cabin",
        "cottage", "bridge", "tower", "lighthouse", "barn", "church",
        "cathedral", "temple", "castle", "skyscraper", "monument", "ruins"
    ]

    private static let trailSceneTags: Set<String> = [
        "trail", "path", "pathway", "footpath", "hiking", "boardwalk", "dirt_road", "walkway"
    ]

    private static let roadSceneTags: Set<String> = [
        "road", "street", "highway", "lane", "alley", "sidewalk", "dirt_road", "pavement", "asphalt"
    ]

    private static let campingSceneTags: Set<String> = [
        "camp", "camping", "campsite", "tent", "campfire", "backpack", "backpacker", "lantern"
    ]

    private static let vehicleSceneTags: Set<String> = [
        "vehicle", "car", "automobile", "sedan", "suv", "truck", "pickup", "van", "bus",
        "motorcycle", "motorbike", "bike", "bicycle", "cycling", "cyclist",
        "train", "locomotive", "railroad", "subway", "tram",
        "plane", "airplane", "aircraft", "jet", "helicopter", "aviation",
        "boat", "ship", "ferry", "yacht", "kayak", "canoe", "sailboat", "watercraft"
    ]

    private static let milkyWaySceneTags: Set<String> = [
        "milky_way", "milkyway", "night_sky", "star", "stars",
        "constellation", "astro", "astrophotography"
    ]

    private static let nightSkySceneTags: Set<String> = [
        "night", "night_sky", "nightsky", "star", "stars", "moon", "aurora",
        "milky_way", "milkyway", "astro", "astrophotography", "constellation"
    ]

    private static let weatherSceneTags: Set<String> = [
        "weather", "fog", "foggy", "mist", "misty", "haze", "rain", "rainy",
        "rainbow", "storm", "stormy", "thunderstorm", "lightning",
        "cloud", "clouds", "cloudy", "hail", "overcast", "snow"
    ]

    private static let foodSceneTags: Set<String> = [
        "food", "seafood", "meal", "dish", "cuisine", "drink", "beverage",
        "coffee", "espresso", "latte", "tea", "fruit", "bread",
        "bakery", "dessert", "cake", "pastry", "picnic", "salad", "soup"
    ]

    private static let documentSceneTags: Set<String> = [
        "document", "text", "sign", "signage", "screenshot", "screen",
        "display", "monitor", "book", "paper", "page", "map", "poster",
        "letter", "notebook", "receipt", "menu", "newspaper", "magazine", "printed_page"
    ]

    /// Coarse landscape, human-presence, and non-animal scene synonyms matching Apple Vision `sceneTags`.
    private static let sceneSynonyms: [String: Set<String>] = [
        // Landscapes & water
        "mountain": ["mountain", "hill", "peak", "alpine", "ridge", "cliff"],
        "mountains": ["mountain", "hill", "peak", "alpine", "ridge", "cliff"],
        "water": ["water", "water_body", "lake", "river", "ocean", "sea", "pond", "waterfall", "stream", "beach"],
        "ocean": ["ocean", "sea", "beach", "coast", "marine_life", "water_body"],
        "lake": ["lake", "pond", "water_body"],
        "river": ["river", "stream", "waterfall", "creek"],
        "waterfall": ["waterfall", "water"],
        "sunset": ["sunset", "sunrise", "dusk", "dawn", "sky"],
        "sky": ["sky", "cloud", "clouds", "cloudy", "overcast", "sunset", "sunrise", "night_sky"],
        "snow": ["snow", "ice", "glacier", "winter"],
        "desert": ["desert", "cactus", "canyon", "sand", "arid"],
        "forest": ["forest", "woods", "tree", "foliage", "jungle", "rainforest"],

        // People / Human presence
        "person": peopleSceneTags,
        "people": peopleSceneTags,
        "human": peopleSceneTags,
        "portrait": ["portrait", "selfie", "headshot", "face"],
        "selfie": ["portrait", "selfie", "headshot", "face"],
        "hiker": ["hiker", "hiking", "walker", "climber", "backpacker"],
        "crowd": ["crowd", "people", "person"],
        "face": ["face", "portrait", "selfie"],

        // Fungi (kept consistent with `broadKindExpansions`)
        "fungi": fungiSceneTags,
        "fungus": fungiSceneTags,
        "mushroom": fungiSceneTags,
        "toadstool": fungiSceneTags,
        "lichen": fungiSceneTags,

        // Architecture / Structures
        "architecture": architectureSceneTags,
        "building": architectureSceneTags,
        "structure": architectureSceneTags,
        "house": ["house", "home", "cabin", "cottage"],
        "cabin": ["cabin", "hut", "cottage", "lodge", "house"],
        "bridge": ["bridge", "overpass", "viaduct"],
        "tower": ["tower", "lighthouse", "spire", "skyscraper"],
        "lighthouse": ["lighthouse", "tower", "beacon"],
        "barn": ["barn", "farm", "silo", "shed"],
        "church": ["church", "cathedral", "chapel", "temple"],
        "temple": ["temple", "shrine", "pagoda", "church"],
        "castle": ["castle", "fort", "fortress", "palace"],
        "skyscraper": ["skyscraper", "highrise", "tower", "cityscape"],

        // Trails / Roads
        "trail": trailSceneTags,
        "path": trailSceneTags,
        "hiking": ["hiking", "hiker", "trail", "path", "backpacker"],
        "road": roadSceneTags,
        "street": ["street", "road", "sidewalk", "alley", "urban"],
        "sidewalk": ["sidewalk", "walkway", "street", "path", "pavement"],
        "boardwalk": ["boardwalk", "walkway", "trail", "path", "pier"],
        "dirt_road": ["dirt_road", "road", "trail", "path"],

        // Camping / Outdoor gear
        "camp": campingSceneTags,
        "camping": campingSceneTags,
        "campsite": campingSceneTags,
        "tent": ["tent", "camping", "campsite", "camp"],
        "campfire": ["campfire", "bonfire", "fire", "camping", "campsite"],
        "backpack": ["backpack", "backpacker", "hiker", "hiking", "camping"],

        // Vehicles / Transport
        "vehicle": vehicleSceneTags,
        "car": ["car", "automobile", "sedan", "suv", "vehicle"],
        "automobile": ["car", "automobile", "sedan", "suv", "vehicle"],
        "truck": ["truck", "pickup", "van", "vehicle"],
        "van": ["van", "minivan", "campervan", "truck", "vehicle"],
        "bus": ["bus", "coach", "vehicle"],
        "motorcycle": ["motorcycle", "motorbike", "bike", "vehicle"],
        "bike": ["bike", "bicycle", "cycling", "cyclist", "motorcycle", "motorbike"],
        "bicycle": ["bicycle", "bike", "cycling", "cyclist"],
        "train": ["train", "locomotive", "railroad", "subway", "tram", "railway"],
        "plane": ["plane", "airplane", "aircraft", "jet", "aviation"],
        "airplane": ["plane", "airplane", "aircraft", "jet", "aviation"],
        "aircraft": ["aircraft", "airplane", "plane", "jet", "helicopter", "aviation"],
        "helicopter": ["helicopter", "aircraft", "aviation"],
        "boat": ["boat", "ship", "ferry", "yacht", "kayak", "canoe", "sailboat", "watercraft"],
        "ship": ["ship", "boat", "ferry", "yacht", "watercraft"],
        "kayak": ["kayak", "canoe", "boat", "watercraft"],
        "canoe": ["canoe", "kayak", "boat", "watercraft"],
        "sailboat": ["sailboat", "yacht", "boat", "ship", "watercraft"],

        // Landforms / Geology
        "rock": ["rock", "rocks", "boulder", "stone", "cliff", "canyon", "geology"],
        "rocks": ["rock", "rocks", "boulder", "stone", "cliff", "canyon", "geology"],
        "boulder": ["boulder", "rock", "rocks", "stone", "cliff"],
        "canyon": ["canyon", "gorge", "ravine", "cliff", "rock", "desert"],
        "cliff": ["cliff", "rock", "ridge", "canyon", "bluff", "mountain"],
        "sand": ["sand", "dune", "beach", "desert", "shore"],
        "dune": ["dune", "sand", "desert", "beach"],
        "beach": ["beach", "coast", "shore", "shoreline", "sand", "ocean", "sea"],
        "coast": ["coast", "coastal", "coastline", "shore", "shoreline", "beach", "ocean", "sea"],
        "cave": ["cave", "cavern", "grotto", "rock"],

        // Night Sky / Astro
        "night": nightSkySceneTags,
        "nightsky": nightSkySceneTags,
        "star": milkyWaySceneTags,
        "stars": milkyWaySceneTags,
        "constellation": milkyWaySceneTags,
        "moon": ["moon", "lunar", "night_sky", "eclipse"],
        "aurora": ["aurora", "northern_lights", "night_sky", "star", "stars"],
        "milkyway": milkyWaySceneTags,
        "astro": nightSkySceneTags,
        "astrophotography": nightSkySceneTags,

        // Weather / Sky
        "weather": weatherSceneTags,
        "fog": ["fog", "foggy", "mist", "misty", "haze"],
        "mist": ["mist", "misty", "fog", "foggy", "haze"],
        "rain": ["rain", "rainy", "storm", "stormy", "drizzle", "shower", "overcast"],
        "rainbow": ["rainbow", "rain", "storm"],
        "storm": ["storm", "stormy", "thunderstorm", "lightning", "rain", "hail", "overcast", "clouds", "cloud"],
        "lightning": ["lightning", "thunderstorm", "storm", "stormy"],
        "cloud": ["cloud", "clouds", "cloudy", "overcast", "sky"],
        "clouds": ["cloud", "clouds", "cloudy", "overcast", "sky"],
        "hail": ["hail", "storm", "stormy", "ice", "rain"],
        "overcast": ["overcast", "cloudy", "clouds", "cloud", "fog", "rain"],

        // Food / Drink
        "food": foodSceneTags,
        "meal": foodSceneTags,
        "dish": ["dish", "meal", "food", "cuisine", "plate"],
        "drink": ["drink", "beverage", "coffee", "espresso", "latte", "tea", "juice", "wine", "beer", "cocktail"],
        "beverage": ["drink", "beverage", "coffee", "espresso", "latte", "tea", "juice", "wine", "beer", "cocktail"],
        "coffee": ["coffee", "espresso", "latte", "cafe", "drink", "beverage"],
        "tea": ["tea", "drink", "beverage", "cafe"],
        "fruit": ["fruit", "berry", "apple", "citrus", "food"],
        "bread": ["bread", "bakery", "loaf", "toast", "pastry", "food"],
        "dessert": ["dessert", "cake", "pastry", "sweet", "cookie", "ice_cream", "food"],
        "picnic": ["picnic", "meal", "food", "basket"],

        // Documents / Text / Signs
        "document": documentSceneTags,
        "text": ["text", "document", "sign", "signage", "letter", "book", "paper", "printed_page", "handwriting"],
        "sign": ["sign", "signage", "billboard", "poster", "street_sign", "text"],
        "screenshot": ["screenshot", "screen", "display", "monitor"],
        "screen": ["screen", "screenshot", "display", "monitor"],
        "book": ["book", "notebook", "page", "paper", "document", "printed_page", "magazine"],
        "paper": ["paper", "document", "page", "letter", "notebook", "receipt", "printed_page"],
        "map": ["map", "chart", "atlas", "document"],
        "poster": ["poster", "sign", "signage", "flyer", "billboard"],
        "letter": ["letter", "document", "paper", "envelope", "text", "handwriting"],
        "notebook": ["notebook", "journal", "book", "paper", "handwriting"]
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
        "agaricaceae", "amanitaceae", "auriculariaceae", "boletaceae", "caliciaceae",
        "cantharellaceae", "cladoniaceae", "clavariaceae", "cortinariaceae", "entolomataceae",
        "fomitopsidaceae", "geastraceae", "graphidaceae", "hydnaceae", "hygrophoraceae",
        "lecanoraceae", "lycoperdaceae", "morchellaceae", "parmeliaceae", "phallaceae",
        "physciaceae", "pleurotaceae", "pluteaceae", "polyporaceae", "psathyrellaceae",
        "ramariaceae", "russulaceae", "sclerodermataceae", "strophariaceae", "suillaceae",
        "teloschistaceae", "tremellaceae", "tricholomataceae", "umbilicariaceae", "verrucariaceae"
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

    /// Returns `s` without allocating when all ASCII letters are already lowercase.
    @inline(__always)
    private static func lowercasedIfNeeded(_ s: String) -> String {
        for b in s.utf8 where b >= 0x41 && b <= 0x5A {
            return s.lowercased()
        }
        return s
    }

    /// Single-pass zero-allocation ASCII/UTF-8 case-insensitive substring check (`haystack` contains `lowerNeedle`),
    /// falling back to Foundation `.caseInsensitive` / diacritic-insensitive matching for non-ASCII (NFC/NFD) text
    /// and curly-apostrophe folding.
    @inline(__always)
    private static func containsCaseInsensitive(
        _ haystack: String,
        lowerNeedle: String,
        needleIsASCII: Bool = true
    ) -> Bool {
        let needleUTF8 = lowerNeedle.utf8
        let needleCount = needleUTF8.count
        if needleCount == 0 { return true }
        if !needleIsASCII {
            return haystack.range(of: lowerNeedle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        let hayUTF8 = haystack.utf8
        let hayCount = hayUTF8.count
        if hayCount < needleCount { return false }

        let firstNeedle = needleUTF8[needleUTF8.startIndex]
        var hStart = hayUTF8.startIndex
        var remaining = hayCount
        while remaining >= needleCount {
            var hb = hayUTF8[hStart]
            if hb >= 0x80 {
                let normalizedHay = haystack.contains("\u{2019}") || haystack.contains("\u{2018}")
                    ? haystack.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
                    : haystack
                return normalizedHay.range(of: lowerNeedle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
            if hb >= 0x41 && hb <= 0x5A { hb &+= 32 }
            if hb == firstNeedle {
                var hCur = hayUTF8.index(after: hStart)
                var nCur = needleUTF8.index(after: needleUTF8.startIndex)
                var matched = true
                while nCur != needleUTF8.endIndex {
                    var cb = hayUTF8[hCur]
                    if cb >= 0x80 {
                        let normalizedHay = haystack.contains("\u{2019}") || haystack.contains("\u{2018}")
                            ? haystack.replacingOccurrences(of: "\u{2019}", with: "'").replacingOccurrences(of: "\u{2018}", with: "'")
                            : haystack
                        return normalizedHay.range(of: lowerNeedle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                    }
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
    ///   query: Raw user search text (e.g., `"bird 600mm"` or `"bird of prey"`).
    ///
    /// Returns:
    ///   Array of `ParsedQueryToken` items (`[]` when `query` is blank).
    public static func parseQuery(_ query: String) -> [ParsedQueryToken] {
        var trimmed = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .lowercased()
        guard !trimmed.isEmpty else { return [] }

        var phraseTokens: [ParsedQueryToken] = []
        if trimmed.contains(" ") {
            if trimmed.contains("bird of prey"), let fams = vernacularToFamilies["bird of prey"] {
                trimmed = trimmed.replacingOccurrences(of: "bird of prey", with: " ")
                phraseTokens.append(
                    ParsedQueryToken(
                        raw: "bird of prey",
                        matchingTaxonGroups: [],
                        matchingFamilies: fams,
                        matchingSceneTags: ["bird of prey", "raptor"],
                        focalMillimetersQuery: nil,
                        isBiologicalTerm: true
                    )
                )
            }
            if trimmed.contains("night sky") {
                trimmed = trimmed.replacingOccurrences(of: "night sky", with: " ")
                phraseTokens.append(
                    ParsedQueryToken(
                        raw: "night sky",
                        matchingTaxonGroups: [],
                        matchingFamilies: [],
                        matchingSceneTags: nightSkySceneTags,
                        focalMillimetersQuery: nil,
                        isBiologicalTerm: false
                    )
                )
            }
            if trimmed.contains("milky way") {
                trimmed = trimmed.replacingOccurrences(of: "milky way", with: " ")
                phraseTokens.append(
                    ParsedQueryToken(
                        raw: "milky way",
                        matchingTaxonGroups: [],
                        matchingFamilies: [],
                        matchingSceneTags: milkyWaySceneTags,
                        focalMillimetersQuery: nil,
                        isBiologicalTerm: false
                    )
                )
            }
        }

        let rawTokens = trimmed
            .components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: CharacterSet.punctuationCharacters.subtracting(CharacterSet(charactersIn: "-+.'"))) }
            .filter { !$0.isEmpty }

        let wordTokens = rawTokens.map { raw in
            var taxonGroups = Set<String>()
            var families = Set<String>()
            var sceneTags = Set<String>([raw])
            var isBio = false

            // Generate English singular candidates (`foxes` -> `fox`, `butterflies` -> `butterfly`, `thrushes` -> `thrush`).
            var candidates: [String] = [raw]
            if raw != "species" && raw != "series" && raw != "aves" {
                if raw.count > 4 && raw.hasSuffix("ies") {
                    candidates.append(String(raw.dropLast(3)) + "y")
                }
                if raw.count > 4 && raw.hasSuffix("es") {
                    candidates.append(String(raw.dropLast(2)))
                }
                if raw.count > 3 && raw.hasSuffix("s") && !raw.hasSuffix("ss") {
                    candidates.append(String(raw.dropLast()))
                }
            }

            for candidate in candidates {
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
        return phraseTokens + wordTokens
    }

    @inline(__always)
    private static func tokenEvaluationPriority(_ token: ParsedQueryToken) -> Int {
        if token.focalMillimetersQuery != nil { return 0 }
        switch token.raw {
        case "burst", "bursts", "stack", "stacks", "focus", "focusstack", "bracket",
             "pano", "panos", "panorama", "panoramas", "single", "singles",
             "favorite", "favorites", "fav", "heart", "raw":
            return 0
        default:
            return token.isBiologicalTerm ? 1 : 2
        }
    }

    private static func orderedTokensForEvaluation(_ tokens: [ParsedQueryToken]) -> [ParsedQueryToken] {
        guard tokens.count > 1 else { return tokens }
        return tokens.sorted { tokenEvaluationPriority($0) < tokenEvaluationPriority($1) }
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
        let parsed = parseQuery(query)
        guard !parsed.isEmpty else { return groups }
        let tokens = orderedTokensForEvaluation(parsed)

        let total = groups.count
        if total < 4_096 {
            return groups.filter { grp in
                matchesGroupOrdered(grp, orderedTokens: tokens, assetsByID: assetsByID, predictionsByAssetID: predictionsByAssetID)
            }
        }

        let chunkCount = 8
        let chunkSize = (total + chunkCount - 1) / chunkCount
        let chunkBuffer = ParallelChunkBuffer<[PhotoGroup]>(repeating: [], count: chunkCount)
        DispatchQueue.concurrentPerform(iterations: chunkCount) { chunkIdx in
            let start = chunkIdx * chunkSize
            guard start < total else { return }
            let end = min(total, start + chunkSize)
            var localMatches: [PhotoGroup] = []
            for i in start..<end {
                let grp = groups[i]
                if matchesGroupOrdered(grp, orderedTokens: tokens, assetsByID: assetsByID, predictionsByAssetID: predictionsByAssetID) {
                    localMatches.append(grp)
                }
            }
            chunkBuffer[chunkIdx] = localMatches
        }

        var totalMatched = 0
        for idx in 0..<chunkCount {
            totalMatched &+= chunkBuffer[idx].count
        }
        var combined: [PhotoGroup] = []
        combined.reserveCapacity(totalMatched)
        for idx in 0..<chunkCount {
            let slot = chunkBuffer[idx]
            if !slot.isEmpty {
                combined.append(contentsOf: slot)
            }
        }
        return combined
    }

    /// Evaluates whether `group` satisfies every token in `parsedTokens` without allocating intermediate arrays.
    public static func matchesGroup(
        _ group: PhotoGroup,
        parsedTokens: [ParsedQueryToken],
        assetsByID: [String: PhotoAsset],
        predictionsByAssetID: [String: SpeciesPrediction]
    ) -> Bool {
        guard !parsedTokens.isEmpty else { return true }
        return matchesGroupOrdered(
            group,
            orderedTokens: parsedTokens.count > 1 ? orderedTokensForEvaluation(parsedTokens) : parsedTokens,
            assetsByID: assetsByID,
            predictionsByAssetID: predictionsByAssetID
        )
    }

    @inline(__always)
    private static func groupHasAnyLiveAsset(_ group: PhotoGroup, assetsByID: [String: PhotoAsset]) -> Bool {
        for id in group.assetIDs where assetsByID[id] != nil {
            return true
        }
        return false
    }

    @inline(__always)
    private static func matchesGroupOrdered(
        _ group: PhotoGroup,
        orderedTokens: [ParsedQueryToken],
        assetsByID: [String: PhotoAsset],
        predictionsByAssetID: [String: SpeciesPrediction]
    ) -> Bool {
        for token in orderedTokens {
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

    /// Builds non-empty quick-suggestion chips (`Birds`, `Plants`, `Mammals`, `Insects`, `Reptiles`, `Favorites`)
    /// in a single zero-array-allocation `O(N)` pass across `groups` (parallelized across cores for 100k libraries).
    public static func buildSuggestionChips(
        groups: [PhotoGroup],
        assetsByID: [String: PhotoAsset],
        predictionsByAssetID: [String: SpeciesPrediction]
    ) -> [SearchSuggestionChip] {
        let total = groups.count
        guard total > 0 else { return [] }

        let birdToken = parseQuery("bird")[0]
        let plantToken = parseQuery("plant")[0]
        let mammalToken = parseQuery("mammal")[0]
        let insectToken = parseQuery("insect")[0]
        let reptileToken = parseQuery("reptile")[0]

        let totals: ChipCountAccumulator
        if total < 4_096 {
            totals = accumulateChipCounts(
                groups: groups,
                range: 0..<total,
                assetsByID: assetsByID,
                predictionsByAssetID: predictionsByAssetID,
                birdToken: birdToken,
                plantToken: plantToken,
                mammalToken: mammalToken,
                insectToken: insectToken,
                reptileToken: reptileToken
            )
        } else {
            let chunkCount = 8
            let chunkSize = (total + chunkCount - 1) / chunkCount
            let chunkBuffer = ParallelChunkBuffer<ChipCountAccumulator>(repeating: ChipCountAccumulator(), count: chunkCount)
            DispatchQueue.concurrentPerform(iterations: chunkCount) { chunkIdx in
                let start = chunkIdx * chunkSize
                guard start < total else { return }
                let end = min(total, start + chunkSize)
                chunkBuffer[chunkIdx] = accumulateChipCounts(
                    groups: groups,
                    range: start..<end,
                    assetsByID: assetsByID,
                    predictionsByAssetID: predictionsByAssetID,
                    birdToken: birdToken,
                    plantToken: plantToken,
                    mammalToken: mammalToken,
                    insectToken: insectToken,
                    reptileToken: reptileToken
                )
            }
            var sum = ChipCountAccumulator()
            for idx in 0..<chunkCount {
                let slot = chunkBuffer[idx]
                sum.bird &+= slot.bird
                sum.plant &+= slot.plant
                sum.mammal &+= slot.mammal
                sum.insect &+= slot.insect
                sum.reptile &+= slot.reptile
                sum.favorite &+= slot.favorite
            }
            totals = sum
        }

        let results: [(String, String, String, Int)] = [
            ("Birds", "bird", "bird", totals.bird),
            ("Plants", "plant", "leaf", totals.plant),
            ("Mammals", "mammal", "pawprint", totals.mammal),
            ("Insects", "insect", "ladybug", totals.insect),
            ("Reptiles", "reptile", "lizard", totals.reptile),
            ("Favorites", "favorite", "heart.fill", totals.favorite)
        ]

        return results.compactMap { title, query, icon, count in
            guard count > 0 else { return nil }
            return SearchSuggestionChip(title: title, query: query, systemImage: icon, matchCount: count)
        }
    }

    private static func accumulateChipCounts(
        groups: [PhotoGroup],
        range: Range<Int>,
        assetsByID: [String: PhotoAsset],
        predictionsByAssetID: [String: SpeciesPrediction],
        birdToken: ParsedQueryToken,
        plantToken: ParsedQueryToken,
        mammalToken: ParsedQueryToken,
        insectToken: ParsedQueryToken,
        reptileToken: ParsedQueryToken
    ) -> ChipCountAccumulator {
        var acc = ChipCountAccumulator()
        for idx in range {
            let grp = groups[idx]
            var hasAnyMember = false
            var hasFav = false
            var hasBird = false
            var hasPlant = false
            var hasMammal = false
            var hasInsect = false
            var hasReptile = false

            for id in grp.assetIDs {
                guard let asset = assetsByID[id] else { continue }
                hasAnyMember = true
                if !hasFav && asset.isFavorite { hasFav = true }

                let maybePred = predictionsByAssetID[id]
                let hasBioOnAsset = asset.speciesLabel != nil
                    || asset.speciesFamily != nil
                    || !asset.sceneTags.isEmpty
                    || maybePred != nil
                guard hasBioOnAsset else { continue }

                let lowerPredGroup: String? = (maybePred?.primary.isWildlife == true)
                    ? lowercasedIfNeeded(maybePred!.primary.taxonomicGroup)
                    : nil
                let inferredFamGroup: String? = {
                    guard let fam = asset.speciesFamily, !fam.isEmpty else { return nil }
                    return inferredTaxonGroup(fromLowerFamily: lowercasedIfNeeded(fam))
                }()

                if !hasBird && assetMatchesBiologicalChip(
                    asset: asset,
                    lowerPredGroup: lowerPredGroup,
                    inferredFamGroup: inferredFamGroup,
                    token: birdToken
                ) { hasBird = true }
                if !hasPlant && assetMatchesBiologicalChip(
                    asset: asset,
                    lowerPredGroup: lowerPredGroup,
                    inferredFamGroup: inferredFamGroup,
                    token: plantToken
                ) { hasPlant = true }
                if !hasMammal && assetMatchesBiologicalChip(
                    asset: asset,
                    lowerPredGroup: lowerPredGroup,
                    inferredFamGroup: inferredFamGroup,
                    token: mammalToken
                ) { hasMammal = true }
                if !hasInsect && assetMatchesBiologicalChip(
                    asset: asset,
                    lowerPredGroup: lowerPredGroup,
                    inferredFamGroup: inferredFamGroup,
                    token: insectToken
                ) { hasInsect = true }
                if !hasReptile && assetMatchesBiologicalChip(
                    asset: asset,
                    lowerPredGroup: lowerPredGroup,
                    inferredFamGroup: inferredFamGroup,
                    token: reptileToken
                ) { hasReptile = true }
            }

            guard hasAnyMember else { continue }
            if hasFav { acc.favorite &+= 1 }
            if hasBird { acc.bird &+= 1 }
            if hasPlant { acc.plant &+= 1 }
            if hasMammal { acc.mammal &+= 1 }
            if hasInsect { acc.insect &+= 1 }
            if hasReptile { acc.reptile &+= 1 }
        }
        return acc
    }

    /// Matches a single Apple Vision `sceneTags` entry against `token` without false substring hits on short terms
    /// (`"face"` vs `"surface"`, `"car"` vs `"cardinal"`, `"star"` vs `"starling"`, `"rain"` vs `"train"`, `"sign"` vs `"design"`),
    /// while skipping legacy boilerplate tags (`"no_person"`, `"nobody"`).
    @inline(__always)
    private static func sceneTagMatches(
        _ tag: String,
        token: ParsedQueryToken,
        allowPrefix: Bool
    ) -> Bool {
        let lowerTag = lowercasedIfNeeded(tag)
        if lowerTag == "no_person" || lowerTag == "nobody" {
            return false
        }
        if token.matchingSceneTags.contains(lowerTag) {
            return true
        }
        let q = token.raw
        if allowPrefix && lowerTag.hasPrefix(q) {
            return true
        }
        if lowerTag.contains("_") {
            for part in lowerTag.split(separator: "_") {
                let s = String(part)
                if s == q || token.matchingSceneTags.contains(s) {
                    return true
                }
                if allowPrefix && s.hasPrefix(q) {
                    return true
                }
            }
        }
        if !token.rawIsASCII {
            return lowerTag.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        }
        return false
    }

    @inline(__always)
    private static func assetMatchesBiologicalChip(
        asset: PhotoAsset,
        lowerPredGroup: String?,
        inferredFamGroup: String?,
        token: ParsedQueryToken
    ) -> Bool {
        if let lowerPredGroup, token.matchingTaxonGroups.contains(lowerPredGroup) {
            return true
        }
        if let inferredFamGroup, token.matchingTaxonGroups.contains(inferredFamGroup) {
            return true
        }
        let q = token.raw
        if let sp = asset.speciesLabel, !sp.isEmpty,
           containsCaseInsensitive(sp, lowerNeedle: q, needleIsASCII: token.rawIsASCII) {
            return true
        }
        if !asset.sceneTags.isEmpty {
            let allowPrefix = token.rawIsASCII && token.matchingSceneTags.count == 1 && q.utf8.count >= 5
            for tag in asset.sceneTags where sceneTagMatches(tag, token: token, allowPrefix: allowPrefix) {
                return true
            }
        }
        return false
    }

    // MARK: - Internal Token Matcher

    @inline(__always)
    private static func assetMatchesBiologicalFields(
        asset: PhotoAsset,
        token: ParsedQueryToken,
        predictionsByAssetID: [String: SpeciesPrediction],
        prevCheckedFamily: inout String?
    ) -> Bool {
        let q = token.raw
        let qASCII = token.rawIsASCII

        if let sp = asset.speciesLabel, !sp.isEmpty {
            if containsCaseInsensitive(sp, lowerNeedle: q, needleIsASCII: qASCII) { return true }
        }
        if let fam = asset.speciesFamily, !fam.isEmpty, fam != prevCheckedFamily {
            let lowerFam = lowercasedIfNeeded(fam)
            if containsCaseInsensitive(lowerFam, lowerNeedle: q, needleIsASCII: qASCII)
                || token.matchingFamilies.contains(lowerFam) {
                return true
            }
            if !token.matchingTaxonGroups.isEmpty,
               let inferredGroup = inferredTaxonGroup(fromLowerFamily: lowerFam),
               token.matchingTaxonGroups.contains(inferredGroup) {
                return true
            }
            prevCheckedFamily = fam
        }
        if let pred = predictionsByAssetID[asset.id], pred.primary.isWildlife {
            let c = pred.primary
            let cGroup = lowercasedIfNeeded(c.taxonomicGroup)
            if !token.matchingTaxonGroups.isEmpty && token.matchingTaxonGroups.contains(cGroup) {
                return true
            }
            if let rawCFam = c.familyName {
                let cFam = lowercasedIfNeeded(rawCFam)
                if containsCaseInsensitive(cFam, lowerNeedle: q, needleIsASCII: qASCII)
                    || token.matchingFamilies.contains(cFam) {
                    return true
                }
            }
            if containsCaseInsensitive(c.commonName, lowerNeedle: q, needleIsASCII: qASCII)
                || containsCaseInsensitive(c.scientificName, lowerNeedle: q, needleIsASCII: qASCII)
                || containsCaseInsensitive(cGroup, lowerNeedle: q, needleIsASCII: qASCII) {
                return true
            }
        }
        if !asset.sceneTags.isEmpty {
            let allowPrefix = qASCII && token.matchingSceneTags.count == 1 && q.utf8.count >= 5
            for tag in asset.sceneTags where sceneTagMatches(tag, token: token, allowPrefix: allowPrefix) {
                return true
            }
        }
        return false
    }

    @inline(__always)
    private static func assetMatchesMetadataFields(
        asset: PhotoAsset,
        token: ParsedQueryToken,
        prevCheckedMake: inout String?,
        prevCheckedModel: inout String?,
        prevCheckedLens: inout String?
    ) -> Bool {
        let q = token.raw
        let qASCII = token.rawIsASCII

        if containsCaseInsensitive(asset.filename, lowerNeedle: q, needleIsASCII: qASCII) {
            return true
        }
        if let make = asset.metadata.cameraMake, make != prevCheckedMake {
            if containsCaseInsensitive(make, lowerNeedle: q, needleIsASCII: qASCII) {
                return true
            }
            prevCheckedMake = make
        }
        if let model = asset.metadata.cameraModel, model != prevCheckedModel {
            if containsCaseInsensitive(model, lowerNeedle: q, needleIsASCII: qASCII) {
                return true
            }
            prevCheckedModel = model
        }
        if let lens = asset.metadata.lensModel, lens != prevCheckedLens {
            if containsCaseInsensitive(lens, lowerNeedle: q, needleIsASCII: qASCII) {
                return true
            }
            prevCheckedLens = lens
        }
        return false
    }

    private static func groupMatchesSingleToken(
        group: PhotoGroup,
        assetsByID: [String: PhotoAsset],
        token: ParsedQueryToken,
        predictionsByAssetID: [String: SpeciesPrediction]
    ) -> Bool {
        let q = token.raw

        // 1. Group-kind & custom-title match (verifying live membership only on hit)
        switch q {
        case "burst", "bursts":
            if group.kind == .burst && groupHasAnyLiveAsset(group, assetsByID: assetsByID) { return true }
        case "stack", "stacks", "focus", "focusstack", "bracket":
            if group.kind == .focusBracket && groupHasAnyLiveAsset(group, assetsByID: assetsByID) { return true }
        case "pano", "panos", "panorama", "panoramas":
            if group.kind == .panorama && groupHasAnyLiveAsset(group, assetsByID: assetsByID) { return true }
        case "single", "singles":
            if group.kind == .single && groupHasAnyLiveAsset(group, assetsByID: assetsByID) { return true }
        default:
            break
        }
        if let custom = group.customTitle,
           containsCaseInsensitive(custom, lowerNeedle: q, needleIsASCII: token.rawIsASCII),
           groupHasAnyLiveAsset(group, assetsByID: assetsByID) {
            return true
        }

        let isFavoriteKeyword = (q == "favorite" || q == "favorites" || q == "fav" || q == "heart")
        let isRAWKeyword = (q == "raw")
        let targetMM = token.focalMillimetersQuery
        let isBioToken = token.isBiologicalTerm

        var prevCheckedMake: String?
        var prevCheckedModel: String?
        var prevCheckedLens: String?
        var prevCheckedFamily: String?

        // 2. Member-level triage, optical, scene-tag, and taxonomic match (zero array copy, burst-deduplicated)
        for assetID in group.assetIDs {
            guard let asset = assetsByID[assetID] else { continue }
            if isFavoriteKeyword && asset.isFavorite {
                return true
            }
            if isRAWKeyword && asset.metadata.isRAW {
                return true
            }
            if let targetMM,
               let assetMM = asset.metadata.focalLengthMM,
               abs(assetMM - targetMM) <= 5.0 {
                return true
            }

            if isBioToken {
                if assetMatchesBiologicalFields(
                    asset: asset,
                    token: token,
                    predictionsByAssetID: predictionsByAssetID,
                    prevCheckedFamily: &prevCheckedFamily
                ) {
                    return true
                }
                if assetMatchesMetadataFields(
                    asset: asset,
                    token: token,
                    prevCheckedMake: &prevCheckedMake,
                    prevCheckedModel: &prevCheckedModel,
                    prevCheckedLens: &prevCheckedLens
                ) {
                    return true
                }
            } else {
                if assetMatchesMetadataFields(
                    asset: asset,
                    token: token,
                    prevCheckedMake: &prevCheckedMake,
                    prevCheckedModel: &prevCheckedModel,
                    prevCheckedLens: &prevCheckedLens
                ) {
                    return true
                }
                if assetMatchesBiologicalFields(
                    asset: asset,
                    token: token,
                    predictionsByAssetID: predictionsByAssetID,
                    prevCheckedFamily: &prevCheckedFamily
                ) {
                    return true
                }
            }
        }

        return false
    }
}
