import Foundation

/// Small, reviewed relationships; the larger credited-tag lookup stays optional.
/// Sources and ambiguity policy are recorded in TAXONOMY-v0.9.md.
enum TasteConcepts {
    // Versions the per-favorite metadata/appearance cache. New action facets
    // must be revisited after an in-place IPA upgrade.
    static let version = "concepts-2026-10-25-alias-identity-v6"
    // Offline, reviewed exact aliases inspired by booru tag-alias records.
    // Alias == same entity, NEVER "related franchise" or an inferred face.
    // This deliberately does not turn a liked Street Fighter character into
    // approval for every other character from the series. Provider queries
    // retain their native spelling; canonical names are for local matching.
    static let aliases: [String: String] = [
        "chunli": "chun_li", "chun_li_(street_fighter)": "chun_li",
        "chun_li_(street_fighter_series)": "chun_li", "streetfighter": "street_fighter",
        "chun_li_(sf)": "chun_li", "chun_li_(street_fighter_ii)": "chun_li",
        "juri": "juri_han", "han_juri": "juri_han",
        "juri_(street_fighter)": "juri_han", "juri_han_(street_fighter)": "juri_han",
        "cammy": "cammy_white", "cammy_(street_fighter)": "cammy_white",
        "cammy_white_(street_fighter)": "cammy_white",
        "ryu_(street_fighter)": "ryu_street_fighter",
        "ken_masters_(street_fighter)": "ken_masters",
        "juri_han_(street_fighter_iv)": "juri_han",
        "street_fighter_(series)": "street_fighter", "brawlstars": "brawl_stars",
        "street_fighter_series": "street_fighter",
        "brawl_stars_(game)": "brawl_stars", "fortnite_battle_royale": "fortnite",
        "shelly_(brawl_stars)": "shelly_brawl_stars", "colette_(brawl_stars)": "colette_brawl_stars",
        "shelly_(brawlstars)": "shelly_brawl_stars",
        "colette_(brawlstars)": "colette_brawl_stars",
        "fishstick_(fortnite)": "fishstick_fortnite",
        "fishstick_(fortnite_battle_royale)": "fishstick_fortnite",
        "rouge_(sonic)": "rouge_the_bat", "rouge_the_bat_(sonic)": "rouge_the_bat",
        "rouge_the_bat_(sonic_the_hedgehog)": "rouge_the_bat",
        "rouge_(sonic_the_hedgehog)": "rouge_the_bat",
        "princess_peach_(mario)": "princess_peach",
        "peach_(mario)": "princess_peach", "peach_(super_mario_bros.)": "princess_peach",
        "kratos_(god_of_war)": "kratos",
        "shadow_(sonic)": "shadow_the_hedgehog",
        "shadow_(sonic_the_hedgehog)": "shadow_the_hedgehog",
        "knuckles_(sonic)": "knuckles_the_echidna",
        "knuckles_(sonic_the_hedgehog)": "knuckles_the_echidna",
        "sonic_the_hedgehog_(series)": "sonic_the_hedgehog",
        "sonic_the_hedgehog_(franchise)": "sonic_the_hedgehog",
        "tifa": "tifa_lockhart", "tifa_(final_fantasy_vii)": "tifa_lockhart",
        "tifa_lockhart_(final_fantasy_vii)": "tifa_lockhart",
        "aerith": "aerith_gainsborough", "aeris": "aerith_gainsborough",
        "aeris_gainsborough": "aerith_gainsborough",
        "aerith_(final_fantasy_vii)": "aerith_gainsborough",
        "aerith_gainsborough_(final_fantasy_vii)": "aerith_gainsborough",
        "samus": "samus_aran", "samus_(metroid)": "samus_aran",
        "samus_aran_(metroid)": "samus_aran",
        "lara_croft_(tomb_raider)": "lara_croft",
        "kratos_(god_of_war_series)": "kratos",
        "squall_(final_fantasy_viii)": "squall_leonhart",
        "cloud_(final_fantasy_vii)": "cloud_strife",
        "cloud_strife_(final_fantasy_vii)": "cloud_strife",
        "2d_artwork": "2d", "2d_(artwork)": "2d",
        "3d_artwork": "3d", "3d_(artwork)": "3d",
        "looking_at_camera": "looking_at_viewer",
        "eye_contact": "looking_at_viewer",
        "bent_over": "leaning_over", "bending_forward": "leaning_over",
        "lying_down": "lying", "seated": "sitting"
    ]
    static let franchises: Set<String> = [
        "street_fighter", "brawl_stars", "fortnite", "sonic_the_hedgehog",
        "final_fantasy", "metroid", "tomb_raider", "super_mario_bros", "god_of_war"
    ]
    static let characterFranchises: [String: Set<String>] = [
        "chun_li": ["street_fighter"], "cammy_white": ["street_fighter"],
        "juri_han": ["street_fighter"], "ryu_street_fighter": ["street_fighter"],
        "ken_masters": ["street_fighter"],
        "tifa_lockhart": ["final_fantasy"], "aerith_gainsborough": ["final_fantasy"],
        "squall_leonhart": ["final_fantasy"], "cloud_strife": ["final_fantasy"],
        "samus_aran": ["metroid"], "lara_croft": ["tomb_raider"],
        "princess_peach": ["super_mario_bros"], "bowser": ["super_mario_bros"],
        "kratos": ["god_of_war"], "knuckles_the_echidna": ["sonic_the_hedgehog"],
        "shadow_the_hedgehog": ["sonic_the_hedgehog"],
        "shelly_brawl_stars": ["brawl_stars"], "colette_brawl_stars": ["brawl_stars"],
        "fishstick_fortnite": ["fortnite"], "rouge_the_bat": ["sonic_the_hedgehog"]
    ]
    static func canonical(_ raw: String) -> String {
        let value = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
        return aliases[value] ?? value
    }
    static func resolve(_ tags: [String], taxonomy: VisualTagTaxonomy? = nil) -> (characters: [String], franchises: [String], evidence: [String: ConceptEvidence]) {
        let normalized = Set(tags.prefix(128).map(canonical))
        var characters = Set<String>(), found = normalized.intersection(franchises)
        found.formUnion(normalized.filter { $0.hasPrefix("franchise:") }.map { canonical(String($0.dropFirst(10))) }.filter { !$0.isEmpty })
        var evidence = Dictionary(uniqueKeysWithValues: found.map { ("franchise:" + $0, ConceptEvidence(confidence: 1, origin: "explicit")) })
        for tag in normalized {
            var character: String?
            if characterFranchises[tag] != nil { character = tag }
            else if taxonomy?.kind(of: tag) == .character { character = canonical(tag) }
            else if found.contains("brawl_stars"), ["shelly", "colette"].contains(tag) { character = tag + "_brawl_stars" }
            else if found.contains("sonic_the_hedgehog"), tag == "rouge" { character = "rouge_the_bat" }
            else if tag.hasPrefix("character:") { character = canonical(String(tag.dropFirst(10))) }
            guard let character, !character.isEmpty else { continue }
            characters.insert(character)
            evidence["character:" + character] = ConceptEvidence(confidence: 0.98, origin: tag == character ? "explicit" : "alias_with_context")
            for franchise in characterFranchises[character] ?? [] {
                found.insert(franchise)
                if evidence["franchise:" + franchise] == nil { evidence["franchise:" + franchise] = ConceptEvidence(confidence: 0.95, origin: "reviewed_mapping") }
            }
        }
        // Crossovers retain both explicit and mapped franchises. Bare ambiguous
        // names such as Shelly, Colette or Raven never imply a franchise.
        return (characters.sorted(), found.sorted(), evidence)
    }
    static func profileKey(_ post: Post) -> String {
        (post.providerKey?.rawValue ?? post.provider.lowercased()) + "|" + (VisualDomain.classify(post)?.rawValue ?? "uncertain")
    }
    static func dimensions(_ features: VisualFeatures) -> [String: Double] {
        var result = features.attributes
        result["medium:" + features.domain.rawValue] = features.domain == .uncertain || features.domain == .mixed ? 0.5 : 1
        for subject in features.subjects { result[subject.hasPrefix("performer:") ? subject : "character:" + subject] = features.conceptEvidence?["character:" + subject]?.confidence ?? 0.9 }
        for artist in features.artists ?? [] { result["artist:" + artist] = 0.95 }
        for franchise in features.franchises ?? [] { result["franchise:" + franchise] = features.conceptEvidence?["franchise:" + franchise]?.confidence ?? 0.9 }
        for creator in features.creators ?? [] { result["uploader:" + creator] = 0.75 }
        return result
    }
    static func identity(_ key: String) -> Bool { ["character:", "artist:", "franchise:", "performer:", "uploader:"].contains(where: key.hasPrefix) }
    static func relationship(_ key: String) -> Bool {
        ["power:", "role:", "tone:", "persona:"].contains(where: key.hasPrefix)
    }
    static func pairs(_ dimensions: [String: Double]) -> [(String, Double)] {
        let anchors = dimensions.keys.filter(identity).sorted().prefix(8)
        // Keep consented relationship and tone preferences represented even
        // when a post contains dozens of generic WD appearance labels.
        let presentation = dimensions.keys.filter { !identity($0) }.sorted {
            if relationship($0) != relationship($1) { return relationship($0) }
            return $0 < $1
        }.prefix(16)
        var result: [(String, Double)] = []
        for anchor in anchors {
            for item in presentation { result.append((anchor + "|" + item, min(dimensions[anchor] ?? 0, dimensions[item] ?? 0))) }
            for other in anchors where anchor < other { result.append((anchor + "|" + other, min(dimensions[anchor] ?? 0, dimensions[other] ?? 0))) }
        }
        return result
    }
}

/// Only explicit title/tag phrases, never inferred identities or activities.
/// Real-world video providers commonly supply a title instead of booru tags;
/// retain its useful *presentation* details without treating every word in a
/// promotional caption as a reliable subject or an action classifier.
enum RealLifePresentation {
    private static let videoSources: Set<String> = ["pornhub", "eporner", "redgifs", "erome", "spankbang"]
    private static let phrases: [String: String] = [
        "pov": "camera:pov", "point of view": "camera:pov",
        "first person": "camera:pov", "first person view": "camera:pov",
        "selfie": "camera:selfie", "webcam": "camera:webcam",
        "close up": "camera:close_up", "closeup": "camera:close_up",
        "mirror": "camera:mirror", "handheld": "camera:handheld",
        "tripod": "camera:tripod", "wide angle": "camera:wide_angle",
        "full body": "camera:full_body", "slow motion": "motion:slow_motion",
        "slowmo": "motion:slow_motion", "time lapse": "motion:timelapse",
        "cosplay": "scene:cosplay", "roleplay": "scene:roleplay", "role play": "scene:roleplay",
        "dancing": "scene:dancing", "dance": "scene:dancing",
        "workout": "scene:workout", "yoga": "scene:yoga",
        "interview": "scene:interview", "vlog": "scene:vlog",
        "tutorial": "scene:tutorial", "live stream": "scene:livestream",
        "natural light": "scene:natural_light", "studio lighting": "scene:studio_lighting",
        "outdoors": "setting:outdoor", "outdoor": "setting:outdoor",
        "indoors": "setting:indoor", "indoor": "setting:indoor",
        "beach": "setting:beach", "forest": "setting:forest",
        "office": "setting:office", "kitchen": "setting:kitchen",
        "bedroom": "setting:bedroom", "gym": "setting:gym",
        "city": "setting:city", "street": "setting:street",
        "garden": "setting:garden", "pool": "setting:pool"
    ]

    static func tags(_ post: Post) -> Set<String> {
        let medium = VisualDomain.classify(post)
        guard medium == .realLife || (medium == .uncertain
            && videoSources.contains(post.provider.lowercased())) else { return [] }
        // Word boundaries stop accidental substring matches (e.g. "gym" in a
        // creator name). Do not mine uploader handles or unverified identities.
        let raw = (Array(post.tags.prefix(64)) + [post.caption, post.category].compactMap { $0 })
            .joined(separator: " ").lowercased()
        let normalized = raw.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .joined(separator: " ")
        let padded = " " + normalized + " "
        return Set(phrases.compactMap { phrase, facet in
            padded.contains(" " + phrase + " ") ? facet : nil
        })
    }
}

/// Provider tags and high-confidence WD visual labels share an action taxonomy.
/// These are relationships, not identities; missing labels stay unknown.
enum ActionSemantics {
    static let aliases: [String: String] = [
        "leaning_over": "pose:leaning_forward", "leaning_forward": "pose:leaning_forward",
        "bending_forward": "pose:leaning_forward", "bent_over": "pose:leaning_forward",
        "leaning_back": "pose:leaning_back", "leaning_backwards": "pose:leaning_back",
        "looking_at_viewer": "gaze:at_viewer", "looking_at_camera": "gaze:at_viewer",
        "eye_contact": "gaze:at_viewer", "looking_away": "gaze:away",
        "looking_to_the_side": "gaze:away", "looking_to_side": "gaze:away",
        "looking_down": "gaze:down", "looking_up": "gaze:up",
        "sitting": "pose:sitting", "seated": "pose:sitting",
        "standing": "pose:standing", "kneeling": "pose:kneeling",
        "lying": "pose:lying", "lying_down": "pose:lying",
        "running": "pose:running", "dancing": "pose:dancing",
        // Canonical booru action tags, matched as whole tags only. Never infer
        // these from an artist, character, uploader or unverified video title.
        "kissing": "act:kissing", "kiss": "act:kissing", "deep_kiss": "act:kissing",
        "hugging": "act:hugging", "hug": "act:hugging",
        "sex": "act:intercourse", "vaginal": "act:intercourse", "vaginal_sex": "act:intercourse",
        "anal": "act:anal", "anal_sex": "act:anal",
        "oral": "act:oral", "oral_sex": "act:oral", "fellatio": "act:oral", "cunnilingus": "act:oral",
        "masturbation": "act:masturbation", "female_masturbation": "act:masturbation",
        "male_masturbation": "act:masturbation",
        "handjob": "act:manual_stimulation", "fingering": "act:manual_stimulation",
        "footjob": "act:footjob", "paizuri": "act:paizuri",
        "spanking": "act:spanking", "bondage": "act:bondage", "shibari": "act:bondage",
        "groping": "act:groping", "breast_grab": "act:groping",
        "grabbing_breast": "act:groping",
        "penetration": "act:penetration", "double_penetration": "act:double_penetration",
        "riding": "position:riding", "cowgirl_position": "position:riding",
        "reverse_cowgirl_position": "position:reverse_riding",
        "missionary": "position:missionary", "missionary_position": "position:missionary",
        "doggystyle": "position:rear_entry", "doggy_style": "position:rear_entry",
        "standing_sex": "position:standing", "standing_position": "position:standing",
        // Relationship dynamics are independent of positions, characters and
        // artists. Do not collapse female domination into generic domination,
        // or assume that a motherly persona is a family relationship.
        "femdom": "power:female_dominant", "female_domination": "power:female_dominant",
        "female_dominant": "power:female_dominant", "dominant_female": "power:female_dominant",
        "dominatrix": "power:female_dominant", "female_dom": "power:female_dominant",
        "maledom": "power:male_dominant", "male_dom": "power:male_dominant",
        "male_domination": "power:male_dominant", "male_dominant": "power:male_dominant",
        "dominant_male": "power:male_dominant",
        "male_submissive": "role:male_submissive", "submissive_male": "role:male_submissive",
        "female_submissive": "role:female_submissive", "submissive_female": "role:female_submissive",
        "gentle_femdom": "power:female_dominant", "gentle_maledom": "power:male_dominant",
        "praise_kink": "tone:praise", "praise": "tone:praise", "verbal_praise": "tone:praise",
        "positive_reinforcement": "tone:praise", "good_girl": "tone:praise",
        "good_boy": "tone:praise", "degradation": "tone:degradation",
        "verbal_humiliation": "tone:degradation", "humiliation": "tone:degradation",
        "mommy_dom": "persona:mommy", "mommy_dommy": "persona:mommy",
        "mommy_kink": "persona:mommy", "mommy": "persona:mommy",
        "mommy_gf": "persona:mommy", "mommy_girlfriend": "persona:mommy",
        "daddy_dom": "persona:daddy", "daddy_kink": "persona:daddy",
        "daddy": "persona:daddy"
    ]

    static func facet(_ raw: String) -> String? { aliases[TasteConcepts.canonical(raw)] }
    static func facets(_ tags: [String]) -> Set<String> { Set(tags.compactMap(facet)) }
    private static let keywordPhrases: [String: String] = [
        "femdom": "power:female_dominant", "female domination": "power:female_dominant",
        "dominatrix": "power:female_dominant", "female dom": "power:female_dominant",
        "male dom": "power:male_dominant", "maledom": "power:male_dominant",
        "male domination": "power:male_dominant", "dominant male": "power:male_dominant",
        "praise kink": "tone:praise", "verbal praise": "tone:praise",
        "positive reinforcement": "tone:praise", "verbal humiliation": "tone:degradation",
        "mommy dom": "persona:mommy", "mommy kink": "persona:mommy",
        "mommy dommy": "persona:mommy", "daddy dom": "persona:daddy",
        "male submissive": "role:male_submissive", "female submissive": "role:female_submissive"
    ]
    /// Titles from keyword/video sources can carry unambiguous relationship
    /// phrases, but creator names must never imply the depicted context.
    static func facets(_ post: Post) -> Set<String> {
        var result = facets(post.tags)
        guard post.providerKey != .rule34 else { return result }
        let words = [post.caption, post.category].compactMap { $0 }.joined(separator: " ")
            .lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        guard !words.isEmpty else { return result }
        let text = " " + words.joined(separator: " ") + " "
        for (phrase, facet) in keywordPhrases where text.contains(" " + phrase + " ") { result.insert(facet) }
        return result
    }
    static func axis(_ facet: String) -> String { String(facet.split(separator: ":").first ?? "") }
    /// Only a known opposite *power direction* is an explicit contradiction.
    /// Missing tags are unknown, and praise/mommy are orthogonal to power.
    static func conflicts(selected: Set<String>, observed: Set<String>) -> Bool {
        let wanted = selected.filter { axis($0) == "power" }
        let present = observed.filter { axis($0) == "power" }
        return !wanted.isEmpty && !present.isEmpty && wanted.isDisjoint(with: present)
    }
}

struct ConceptEvidence: Codable, Sendable, Equatable {
    var confidence: Double
    var origin: String
}

struct ContextTasteProfile: Codable, Sendable, Equatable {
    var dimensions: [String: VisualEvidence] = [:]
    var relationships: [String: VisualEvidence] = [:]
    var negativePresentations: [String: Set<String>] = [:]
    mutating func record(_ event: RecommendationEvent, features: VisualFeatures) {
        let positive: Double, negative: Double, exposure: Double
        switch event {
        case .like: positive = 1; negative = 0; exposure = 0
        case .unlike: positive = -1; negative = 0; exposure = 0
        case .less: positive = 0; negative = 0.6; exposure = 0
        case .download: positive = 0.7; negative = 0; exposure = 0
        case .replay, .complete: positive = 0.2; negative = 0; exposure = 0
        case .watched(let seconds, let completion): positive = completion >= 0.8 ? min(0.25, max(0, seconds) / 120) : 0; negative = 0; exposure = 0
        case .quickSkip: positive = 0; negative = 0.05; exposure = 0
        case .impression: positive = 0; negative = 0; exposure = 1
        }
        let values = TasteConcepts.dimensions(features)
        let signature = values.keys.filter { !TasteConcepts.identity($0) }.sorted().joined(separator: ",")
        func update(_ value: inout VisualEvidence, confidence: Double, penalize: Bool) {
            value.positive = min(1000, max(0, value.positive + positive * confidence))
            value.negative = min(1000, value.negative + (penalize ? negative * confidence : 0))
            value.impressions = min(4000, value.impressions + exposure * confidence)
        }
        for (key, confidence) in values where confidence >= 0.5 && confidence.isFinite {
            if TasteConcepts.identity(key), negative > 0, !signature.isEmpty, (negativePresentations[key]?.count ?? 0) < 8 {
                negativePresentations[key, default: []].insert(signature)
            }
            let penalize = !TasteConcepts.identity(key) || (negativePresentations[key]?.count ?? 0) >= 4
            update(&dimensions[key, default: VisualEvidence()], confidence: confidence, penalize: penalize)
        }
        for (key, confidence) in TasteConcepts.pairs(values) {
            // Identity-to-identity edges also require varied negative evidence.
            let identitiesOnly = key.split(separator: "|").allSatisfy { TasteConcepts.identity(String($0)) }
            update(&relationships[key, default: VisualEvidence()], confidence: confidence, penalize: !identitiesOnly)
        }
        func bound(_ source: [String: VisualEvidence], _ limit: Int) -> [String: VisualEvidence] {
            guard source.count > limit else { return source }
            return Dictionary(uniqueKeysWithValues: source.sorted {
                let a = $0.value.positive + $0.value.negative, b = $1.value.positive + $1.value.negative
                return a == b ? $0.key < $1.key : a > b
            }.prefix(limit).map { ($0.key, $0.value) })
        }
        dimensions = bound(dimensions, 512); relationships = bound(relationships, 2048)
        negativePresentations = negativePresentations.filter { dimensions[$0.key] != nil }
    }
    func score(_ features: VisualFeatures) -> Double {
        let values = TasteConcepts.dimensions(features)
        let singles = values.reduce(0.0) { total, value in
            let weight = TasteConcepts.identity(value.key) ? 0.5 : (TasteConcepts.relationship(value.key) ? 0.8 : 0.15)
            return total + (dimensions[value.key]?.affinity ?? 0) * value.value * weight
        }
        let pairs = TasteConcepts.pairs(values).reduce(0.0) { total, pair in
            // Motion and style:3d repeat medium evidence. A known franchise
            // also repeats its character identity; neither should drown out an
            // independently preferred artist, outfit or presentation.
            var weight = 3.0
            if ["|power:", "|tone:", "|role:", "|persona:"].contains(where: pair.0.contains) { weight = 7.0 }
            if pair.0.contains("|motion:") { weight = 0.15 }
            if ["|style:2d", "|style:3d", "|style:animation", "|style:animated", "|style:3d_animation"].contains(where: pair.0.hasSuffix) { weight = 0.3 }
            if !features.subjects.isEmpty && pair.0.contains("franchise:") { weight *= 0.25 }
            return total + (relationships[pair.0]?.affinity ?? 0) * pair.1 * weight
        }
        return 8 * tanh((singles + pairs) / 8)
    }
    func discoveryQueries() -> [[String]] {
        relationships.filter { $0.value.positive >= 1.5 && $0.value.affinity > 0.08 }.sorted {
            $0.value.affinity == $1.value.affinity ? $0.key < $1.key : $0.value.affinity > $1.value.affinity
        }.prefix(12).compactMap { entry in
            let parts = entry.key.components(separatedBy: "|")
            guard parts.count == 2 else { return nil }
            let terms = parts.map { part -> String in
                let value = String(part.split(separator: ":", maxSplits: 1).last ?? "")
                if part.hasPrefix("medium:") { return ["anime": "2d", "threeD": "3d", "realLife": "photo"][value] ?? "" }
                // Typed concepts are ranking features. Discovery must ask
                // providers for real tags, not internal `power:` names.
                if part.hasPrefix("power:") { return ["female_dominant": "femdom", "male_dominant": "maledom"][value] ?? "" }
                if part.hasPrefix("tone:") { return ["praise": "praise_kink", "degradation": "humiliation"][value] ?? "" }
                if part.hasPrefix("persona:") { return ["mommy": "mommy", "daddy": "daddy"][value] ?? "" }
                if part.hasPrefix("role:") { return ["male_submissive": "submissive_male", "female_submissive": "submissive_female"][value] ?? "" }
                if value == "chun_li" { return "chun-li" }
                if value.hasSuffix("_brawl_stars") { return value.replacingOccurrences(of: "_brawl_stars", with: "_(brawl_stars)") }
                return value
            }
            return terms.allSatisfy { !$0.isEmpty && !$0.contains(":") } ? terms : nil
        }
    }
}
