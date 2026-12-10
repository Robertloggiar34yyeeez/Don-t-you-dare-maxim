import Foundation
import CoreGraphics

enum TopicDisplayIdentity {
    static func key(_ raw: String) -> String {
        raw.lowercased().replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { value in
            let normalized = key(value)
            return !normalized.isEmpty && seen.insert(normalized).inserted
        }
    }
}

/// Metadata only: opaque attachments are opened through the original post.
struct PostAttachmentSummary: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let kind: String
}

struct Post: Codable, Identifiable, Hashable, Sendable, Equatable {
    let key: String
    let id: String
    let provider: String
    var score: Double = 0
    var tags: [String] = []
    var mediaUrl: String = ""
    var previewUrl: String = ""
    var thumbUrl: String = ""
    var pageUrl: String = ""
    var type: String = ""
    var embedUrl: String? = nil
    var attachmentSummaries: [PostAttachmentSummary]? = nil

    var isImmersiveMedia: Bool {
        ["video", "gif"].contains(type.lowercased()) ||
            (providerKey == .hhaven && type.lowercased() == "web")
    }
    /// Erome's Home listing contains album thumbnails, not video file URLs.
    /// Resolve these on explicit Play only; otherwise each scroll impression
    /// launches another album request and stalls the moving feed.
    var isUnresolvedEromePreview: Bool {
        providerKey == .erome && mediaUrl.isEmpty && isImmersiveMedia
    }
    var isAudio: Bool { type.lowercased() == "audio" }

    /// The existing caption field carries the source's real title. Rule34 is
    /// intentionally title-free; other providers show an honest fallback when
    /// their API omits a title instead of fabricating one.
    var displayTitle: String? {
        guard providerKey != .rule34 else { return nil }
        let title = caption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !title.isEmpty { return title }
        if providerKey == .redgifs {
            let topics = TopicDisplayIdentity.unique(tags)
                .prefix(3)
                .map { $0.replacingOccurrences(of: "_", with: " ") }
            if !topics.isEmpty { return "Topics: " + topics.joined(separator: " · ") }
        }
        return "Untitled post"
    }

    var cardPreviewURL: String {
        if type.lowercased() == "image" {
            // Prefer the provider's bounded preview in scrolling feeds;
            // full-screen still loads the actual original mediaUrl.
            return !previewUrl.isEmpty ? previewUrl : (!thumbUrl.isEmpty ? thumbUrl : mediaUrl)
        }
        let candidates = [previewUrl, thumbUrl].filter { !$0.isEmpty }
        return candidates.first(where: { url in
            let ext = URL(string: url)?.pathExtension.lowercased() ?? ""
            return !["mp4", "webm", "mov", "m3u8", "gif"].contains(ext)
        }) ?? thumbUrl
    }

    /// Preserve every genuine image candidate from the provider. A video can
    /// have a broken large preview but a working small thumbnail; the UI must
    /// try both without accidentally downloading a movie as an image.
    var previewImageURLs: [String] {
        let candidates = [cardPreviewURL, thumbUrl, previewUrl]
            + (type.lowercased() == "image" ? [mediaUrl] : [])
        var seen = Set<String>()
        return candidates.filter { raw in
            guard !raw.isEmpty, seen.insert(raw).inserted,
                  let url = URL(string: raw), ["https", "file"].contains(url.scheme?.lowercased() ?? "") else { return false }
            return !["mp4", "webm", "mov", "m4v", "m3u8", "mp3", "m4a", "wav"].contains(url.pathExtension.lowercased())
        }
    }

    var width: Double?
    var height: Double?
    var caption: String?
    var creator: String?
    var category: String?
    var createdAt: Double?
    var seriesID: String?
    var seriesTitle: String?
    var seriesPosterURL: String?
    var episodePosterURL: String?
    var episodeCoverURL: String?
    var hanimeEpisodeNumber: Int? {
        guard id.contains("-"), let suffix = id.split(separator: "-").last else { return nil }
        return Int(suffix)
    }
    var hanimeSeriesKey: String {
        if let seriesID, !seriesID.isEmpty { return seriesID }
        return id.replacingOccurrences(of: #"-[0-9]+$"#, with: "", options: .regularExpression)
    }
    var hanimeShowTitle: String {
        if let seriesTitle, !seriesTitle.isEmpty { return seriesTitle }
        return (caption ?? hanimeSeriesKey.replacingOccurrences(of: "-", with: " ")).replacingOccurrences(of: #"\s+[0-9]+$"#, with: "", options: .regularExpression)
    }
    /// Title posters and video stills are separate fields in the Hanime catalog.
    /// Never fall back to a general-purpose thumbnail or playback media.
    func hanimeEpisodeArtwork(showPoster: String) -> String {
        hanimeEpisodeArtworkCandidates(showPosters: [showPoster]).first ?? ""
    }

    /// Keep a distinct series fallback when an episode poster fails decoding.
    func hanimeEpisodeArtworkCandidates(showPosters: [String]) -> [String] {
        var seen = Set<String>()
        return ([episodePosterURL, seriesPosterURL] + showPosters.map { Optional($0) })
            .compactMap { hanimeTitleArtwork($0) }
            .filter { seen.insert($0).inserted }
    }

    /// Provider-designated artwork can be portrait, square or landscape.
    static func isHanimeTitleArtworkSize(width: Int, height: Int) -> Bool {
        width > 0 && height > 0
    }

    private func hanimeTitleArtwork(_ candidate: String?) -> String? {
        guard let candidate, !candidate.isEmpty,
              let url = URL(string: candidate), url.scheme?.lowercased() == "https",
              url.host != nil, url.user == nil, url.password == nil,
              candidate != episodeCoverURL,
              !["mp4", "m4v", "m3u8", "webm", "mov", "gif"].contains(url.pathExtension.lowercased())
        else { return nil }
        return candidate
    }

    /// Keep explicit artwork metadata when a later listing omits those fields.
    func retainingHanimeArtwork(from previous: Post) -> Post {
        guard providerKey == .hanime, previous.providerKey == .hanime,
              stableID == previous.stableID else { return self }
        var result = self
        if let oldID = previous.seriesID, let newID = seriesID, !oldID.isEmpty,
           !newID.isEmpty, oldID != newID { return self }
        if result.seriesID?.isEmpty != false { result.seriesID = previous.seriesID }
        if result.seriesTitle?.isEmpty != false { result.seriesTitle = previous.seriesTitle }
        if result.episodeCoverURL?.isEmpty != false { result.episodeCoverURL = previous.episodeCoverURL }
        if result.hanimeTitleArtwork(result.seriesPosterURL) == nil {
            result.seriesPosterURL = previous.hanimeTitleArtwork(previous.seriesPosterURL)
        }
        if result.hanimeTitleArtwork(result.episodePosterURL) == nil {
            result.episodePosterURL = previous.hanimeTitleArtwork(previous.episodePosterURL)
        }
        return result
    }

    static func hanimeShowPoster(in episodes: [Post]) -> String {
        hanimeShowArtworkCandidates(in: episodes).first ?? ""
    }

    static func hanimeShowArtworkCandidates(in episodes: [Post]) -> [String] {
        let stills = Set(episodes.compactMap(\.episodeCoverURL))
        var candidates = episodes.compactMap { $0.hanimeTitleArtwork($0.seriesPosterURL) }
        if let first = episodes.first(where: { $0.hanimeEpisodeNumber == 1 })
            ?? episodes.first(where: { $0.hanimeEpisodeNumber == nil }),
           let poster = first.hanimeTitleArtwork(first.episodePosterURL) {
            candidates.append(poster)
        }
        var seen = Set<String>()
        return candidates.filter { !stills.contains($0) && seen.insert($0).inserted }
    }
    var nativeSize: CGSize? { guard let width, let height, width > 0, height > 0 else { return nil }; return CGSize(width: width, height: height) }

    var stableID: String { key.isEmpty ? "\(provider):\(id)" : key }
    var providerKey: Provider? {
        Provider.identify(provider)
            ?? Provider.identify(String(stableID.split(separator: ":", maxSplits: 1).first ?? ""))
            ?? Provider.identifyPage(pageUrl)
    }

    enum CodingKeys: String, CodingKey {
        case key, id, provider, score, tags, mediaUrl, previewUrl, thumbUrl, pageUrl, type, embedUrl, width, height, caption, creator, category, createdAt
        case seriesID, seriesTitle, seriesPosterURL, episodePosterURL, episodeCoverURL, attachmentSummaries
    }

    init(key: String, id: String, provider: String, score: Double = 0, tags: [String] = [], mediaUrl: String = "", previewUrl: String = "", thumbUrl: String = "", pageUrl: String = "", type: String = "", embedUrl: String? = nil) {
        self.key = key; self.id = id; self.provider = provider; self.score = score
        self.tags = tags; self.mediaUrl = mediaUrl; self.previewUrl = previewUrl
        self.thumbUrl = thumbUrl; self.pageUrl = pageUrl; self.type = type; self.embedUrl = embedUrl
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        provider = try c.decode(String.self, forKey: .provider)
        key = try c.decodeIfPresent(String.self, forKey: .key) ?? "\(provider.lowercased()):\(id)"
        score = try c.decodeIfPresent(Double.self, forKey: .score) ?? 0
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        mediaUrl = try c.decodeIfPresent(String.self, forKey: .mediaUrl) ?? ""
        previewUrl = try c.decodeIfPresent(String.self, forKey: .previewUrl) ?? ""
        thumbUrl = try c.decodeIfPresent(String.self, forKey: .thumbUrl) ?? ""
        pageUrl = try c.decodeIfPresent(String.self, forKey: .pageUrl) ?? ""
        type = try c.decodeIfPresent(String.self, forKey: .type) ?? ""
        embedUrl = try c.decodeIfPresent(String.self, forKey: .embedUrl)
        attachmentSummaries = try? c.decode([PostAttachmentSummary].self, forKey: .attachmentSummaries)
        width = try? c.decode(Double.self, forKey: .width); height = try? c.decode(Double.self, forKey: .height)
        caption = try? c.decode(String.self, forKey: .caption); creator = try? c.decode(String.self, forKey: .creator); category = try? c.decode(String.self, forKey: .category); createdAt = try? c.decode(Double.self, forKey: .createdAt)
        seriesID = try? c.decode(String.self, forKey: .seriesID)
        seriesTitle = try? c.decode(String.self, forKey: .seriesTitle)
        seriesPosterURL = try? c.decode(String.self, forKey: .seriesPosterURL)
        episodePosterURL = try? c.decode(String.self, forKey: .episodePosterURL)
        episodeCoverURL = try? c.decode(String.self, forKey: .episodeCoverURL)
    }
}

struct PostPage: Codable, Sendable {
    var items: [Post]
    var hasMore: Bool?
}
