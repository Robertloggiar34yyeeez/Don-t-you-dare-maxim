import Foundation

struct ProviderCredentials: Sendable {
    var rule34User = ""
    var rule34Key = ""
    var pornhubSession = ""
}

struct ArchiveCreator: Codable, Sendable {
    let name: String
    let service: String
    let id: String
    let favorites: Int
    var reference: String { "creator:\(service):\(id)" }

    static func explicitName(_ query: String) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("artist:") else { return nil }
        return String(trimmed.dropFirst("artist:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func exactMatches(in entries: [ArchiveCreator], query: String) -> [ArchiveCreator] {
        let needle = DirectorySearch.normalized(query)
        guard needle.count >= 2 else { return [] }
        var seen = Set<String>()
        return entries.filter { creator in
            let name = DirectorySearch.normalized(creator.name)
            let id = DirectorySearch.normalized(creator.id)
            let service = creator.service.lowercased()
            guard [name, id, name + service, service + id].contains(needle) else { return false }
            return seen.insert(creator.reference).inserted
        }
    }

    static func exactReference(in entries: [ArchiveCreator], query: String) -> String? {
        let matches = exactMatches(in: entries, query: query)
        return matches.count == 1 ? matches.first?.reference : nil
    }

    static func predictionTerms(_ query: String) -> [String] {
        let included = QueryParser.parse(query).included.joined(separator: " ")
        let name = explicitName(included) ?? included
        return name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .map { DirectorySearch.normalized(String($0)) }
            .filter { !$0.isEmpty }
    }

    func avatarURL(for provider: Provider) -> URL? {
        // Construct the public profile icon URL from a validated creator
        // identity. Never trust an arbitrary avatar URL from a directory row.
        guard let route = NativeProviderAPI.archiveCreatorRoute(reference) else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        switch provider {
        case .coomer: components.host = "img.coomer.st"
        case .kemono: components.host = "img.kemono.cr"
        default: return nil
        }
        components.path = "/icons/\(route.service)/\(route.id)"
        return components.url
    }

    private func prediction(provider: Provider?) -> TagSuggestion {
        TagSuggestion(value: reference, label: "\(name) · \(service)", count: favorites,
                      avatarURL: provider.flatMap { avatarURL(for: $0) })
    }

    static func popular(in entries: [ArchiveCreator], provider: Provider) -> [TagSuggestion] {
        let ranked = entries.sorted { left, right in
            if left.favorites != right.favorites { return left.favorites > right.favorites }
            return left.reference < right.reference
        }
        var seen = Set<String>()
        var result: [TagSuggestion] = []
        for artist in ranked where seen.insert(artist.reference).inserted {
            result.append(artist.prediction(provider: provider))
            if result.count == 8 { break }
        }
        return result
    }

    // Bounded single-edit prefix matching, never used to resolve an identity automatically.
    static func typoPrefix(_ needle: String, name: String) -> Bool {
        let query = Array(needle)
        guard query.count >= 4, query.count <= 40 else { return false }
        let prefix = Array(name.prefix(query.count + 1))
        for length in [query.count - 1, query.count, query.count + 1] where length <= prefix.count {
            let candidate = Array(prefix.prefix(length))
            var i = 0, j = 0, edits = 0
            while i < query.count && j < candidate.count {
                if query[i] == candidate[j] { i += 1; j += 1; continue }
                edits += 1
                if edits > 1 { break }
                if query.count >= candidate.count { i += 1 }
                if candidate.count >= query.count { j += 1 }
            }
            if edits + query.count - i + candidate.count - j <= 1 { return true }
        }
        return false
    }

    static func suggestions(in entries: [ArchiveCreator], query: String, provider: Provider? = nil) -> [TagSuggestion] {
        let terms = predictionTerms(query)
        let needle = terms.joined()
        guard needle.count >= 2 else { return [] }
        let ranked = entries.compactMap { creator -> (ArchiveCreator, Int)? in
            let name = DirectorySearch.normalized(creator.name)
            let identifier = DirectorySearch.normalized(creator.id)
            let service = DirectorySearch.normalized(creator.service)
            let rank: Int
            if [name, identifier, name + service, service + identifier].contains(needle) { rank = 0 }
            else if name.hasPrefix(needle) { rank = 1 }
            else if identifier.hasPrefix(needle) { rank = 2 }
            else if name.contains(needle) || (name + service).contains(needle) { rank = 3 }
            else if (service + identifier).hasPrefix(needle) { rank = 4 }
            else if terms.count > 1 {
                // Completes separate words (e.g. "fix art" → "Fixture Artist")
                // without matching every creator that shares just one word.
                var words = (creator.name + " " + creator.service + " " + creator.id)
                    .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                    .map { DirectorySearch.normalized(String($0)) }
                for term in terms {
                    guard let index = words.firstIndex(where: { $0.hasPrefix(term) }) else { return nil }
                    words.remove(at: index)
                }
                rank = 5
            } else if identifier.contains(needle) { rank = 6 }
            else if terms.count == 1, needle.count >= 4, needle.count <= 40,
                    typoPrefix(needle, name: name) { rank = 7 }
            else { return nil }
            return (creator, rank)
        }.sorted { a, b in
            if a.1 != b.1 { return a.1 < b.1 }
            if a.0.favorites != b.0.favorites { return a.0.favorites > b.0.favorites }
            return a.0.reference < b.0.reference
        }
        var seen = Set<String>()
        return ranked.filter { seen.insert($0.0.reference).inserted }.prefix(15).map {
            $0.0.prediction(provider: provider)
        }
    }

}

enum APIError: LocalizedError {
    case missingBaseURL, invalidResponse, server(String), providerStatus(Provider, Int)
    case rateLimited(Provider, Date)
    var retryAfter: Date? {
        if case .rateLimited(_, let date) = self { return date }
        return nil
    }
    var errorDescription: String? {
        switch self {
        case .missingBaseURL: "Optional website Sync has no configured HTTPS server. Feeds do not need it."
        case .invalidResponse: "Invalid server response."
        case .server(let value): value
        case .rateLimited(let provider, let date): "\(provider.displayName) is temporarily limiting requests. \(date.timeIntervalSinceNow > 86400 ? "Please try again later." : "Try again in \(max(1, Int(ceil(date.timeIntervalSinceNow)))) seconds.")"
        case .providerStatus(let provider, let status): "\(provider.displayName) returned HTTP \(status). Check provider access or try again later."
        }
    }
}

/// HHaven's Warden token is scoped to the Hentai Haven API. Coalesce initial
/// requests so search, Home and Immersive never compete to obtain a token.
actor HavenAuthentication {
    private var token: String?
    private var expires = Date.distantPast
    private var flight: Task<String, Error>?
    private var unavailableUntil = Date.distantPast

    func value(session: URLSession) async throws -> String {
        if let token, expires > .now { return token }
        if let flight { return try await flight.value }
        // The Warden endpoint often fails independently of the public site.
        // Do not spend another six seconds and another request on each Home
        // refresh while the first failure is still fresh.
        if unavailableUntil > .now {
            throw APIError.server("Hentai Haven authentication is temporarily unavailable; checking its public catalog.")
        }
        let pending = Task { try await NativeProviderAPI.havenToken(session: session) }
        flight = pending
        defer { flight = nil }
        do {
            let issued = try await pending.value
            token = issued
            expires = .now.addingTimeInterval(20 * 60)
            unavailableUntil = .distantPast
            return issued
        } catch {
            if !Task.isCancelled { unavailableUntil = .now.addingTimeInterval(30) }
            throw error
        }
    }

    func invalidate(expecting stale: String) {
        guard token == stale else { return }
        token = nil; expires = .distantPast
    }
}

actor QuicktickAPIClient {
    let baseURL: URL?
    let session: URLSession
    var credentials = ProviderCredentials()
    private var cloudSyncEnabled = false
    private let redgifsAuth = RedgifsAuthentication()
    private var nicheDirectorySnapshot: (items: [RedgifsNiche], expiry: Date)?
    private var nicheDirectoryFlight: Task<[RedgifsNiche], Error>?
    private let havenAuth = HavenAuthentication()
    private var havenPages: [String: (page: PostPage, expiry: Date)] = [:]
    private var havenPageTasks: [String: Task<PostPage, Error>] = [:]
    private var nhentaiPages: [String: (page: PostPage, expiry: Date)] = [:]
    private var nhentaiPageTasks: [String: Task<PostPage, Error>] = [:]
    private var spankBangPages: [String: (page: PostPage, expiry: Date)] = [:]
    private var spankBangTasks: [String: Task<PostPage, Error>] = [:]
    private var eromePages: [String: (page: PostPage, expiry: Date)] = [:]
    private var eromePageTasks: [String: Task<PostPage, Error>] = [:]
    private var hanimeCatalogSnapshot: (posts: [Post], expiry: Date)?
    private var hanimeCatalogTask: Task<[Post], Error>?
    private var archivePages: [String: (page: PostPage, expiry: Date)] = [:]
    private var archivePageTasks: [String: Task<PostPage, Error>] = [:]
    private var archiveCreators: [Provider: (entries: [ArchiveCreator], modified: Date)] = [:]
    private var archiveCreatorTasks: [Provider: Task<[ArchiveCreator], Error>] = [:]

    init(baseURL: URL? = QuicktickAPIClient.configuredBaseURL(), session: URLSession = .shared, credentials: ProviderCredentials = ProviderCredentials(), cloudSyncEnabled: Bool = false) {
        self.credentials = credentials
        self.cloudSyncEnabled = cloudSyncEnabled
        self.baseURL = baseURL
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-testing-sync-login") {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [UITestSyncProtocol.self]
            self.session = URLSession(configuration: configuration)
        } else { self.session = session }
        #else
        self.session = session
        #endif
    }

    static func configuredBaseURL() -> URL? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "QUICKTICK_API_BASE_URL") as? String,
              !raw.contains("YOUR-QUICKTICK"), let url = URL(string: raw) else { return nil }
        return url
    }

    func setCredentials(_ value: ProviderCredentials) { credentials = value }
    func setCloudSyncEnabled(_ value: Bool) { cloudSyncEnabled = value }

    func pornhubCategories() async throws -> [String] {
        try await NativeProviderAPI.pornhubCategories(session: session, credentials: credentials)
    }

    func request(path: String, query: [URLQueryItem] = [], method: String = "GET", jsonBody: Data? = nil) async throws -> Data {
        guard path == "/api/sync", cloudSyncEnabled else { throw APIError.server("Website Sync is off. Enable it explicitly in Settings.") }
        guard let baseURL else { throw APIError.missingBaseURL }
        guard var components = URLComponents(url: baseURL.appendingPathComponent(path.hasPrefix("/") ? String(path.dropFirst()) : path), resolvingAgainstBaseURL: false) else { throw APIError.invalidResponse }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw APIError.invalidResponse }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.httpBody = jsonBody
        req.timeoutInterval = 20
        if jsonBody != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        #if DEBUG
        // URLProtocol may receive POST bodies as inaccessible streams. Preserve the
        // operation for the in-process UI test server, before Foundation adapts it.
        if ProcessInfo.processInfo.arguments.contains("--ui-testing-sync-login"), path == "/api/sync", let jsonBody,
           let body = (try? JSONSerialization.jsonObject(with: jsonBody)) as? [String: Any], let action = body["action"] as? String {
            req.setValue(action, forHTTPHeaderField: "x-quicktick-test-action")
        }
        #endif
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw APIError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw APIError.server(message ?? "HTTP \(http.statusCode)")
        }
        return data
    }

    func posts(provider: Provider, query: ParsedQuery, page: Int, sort: String = "recommended", immersive: Bool = false) async throws -> PostPage {
        switch provider {
        case .rule34: return try await NativeProviderAPI.rule34(session: session, credentials: credentials, query: query, page: page, sort: sort, immersive: immersive)
        case .nhentai: return try await cachedNHentaiPosts(query: query, page: page, sort: sort, immersive: immersive)
        case .coomer, .kemono:
            return try await cachedArchivePosts(provider: provider, query: query, page: page, immersive: immersive)
        case .eporner: return try await NativeProviderAPI.eporner(session: session, query: query, page: page, sort: sort, immersive: immersive)
        case .spankbang: return try await cachedSpankBangPosts(query: query, page: page, immersive: immersive)
        case .erome:
            if let base = EromeGeneratedAPI.configuredURL {
                return try await EromeGeneratedAPI.posts(session: session, base: base,
                                                         query: query, page: page, sort: sort, immersive: immersive)
            }
            return try await cachedEromePosts(query: query, page: page, sort: sort, immersive: immersive)
        case .pornhub: return try await NativeProviderAPI.pornhub(session: session, credentials: credentials, query: query, page: page, sort: sort, immersive: immersive)
        case .hanime:
            if let base = HanimeGeneratedAPI.configuredURL {
                return try await HanimeGeneratedAPI.posts(session: session, base: base,
                                                          query: query, page: page, sort: sort, immersive: immersive)
            }
            return try await cachedHanimePosts(query: query, page: page, sort: sort, immersive: immersive)
        case .hhaven:
            return try await cachedHavenPosts(query: query, page: page, sort: sort, immersive: immersive)
        case .redgifs:
            let token = try await redgifsAuth.value(session: session)
            do { return try await NativeProviderAPI.redgifs(session: session, token: token, query: query, page: page, sort: sort, immersive: immersive) }
            catch {
                guard !Task.isCancelled, let failure = error as? APIError, case .providerStatus(.redgifs, 401) = failure else { throw error }
                await redgifsAuth.invalidate(expecting: token)
                return try await NativeProviderAPI.redgifs(session: session, token: redgifsAuth.value(session: session), query: query, page: page, sort: sort, immersive: immersive)
            }
        }
    }

    func redgifsNiches(limit: Int = 8) async throws -> [RedgifsNiche] {
        let token = try await redgifsAuth.value(session: session)
        do {
            return try await NativeProviderAPI.redgifsNiches(session: session, token: token, limit: limit)
        } catch APIError.providerStatus(.redgifs, 401) {
            await redgifsAuth.invalidate(expecting: token)
            let refreshed = try await redgifsAuth.value(session: session)
            return try await NativeProviderAPI.redgifsNiches(session: session, token: refreshed, limit: limit)
        }
    }

    func pornhubCategoryPreview(token: String) async throws -> String? {
        try await NativeProviderAPI.pornhubCategoryPreview(session: session,
            credentials: credentials, token: token)
    }

    func redgifsNichesPage(page: Int, limit: Int = 24, includeArtwork: Bool = true,
                          matching: String? = nil) async throws -> RedgifsNichePage {
        let token = try await redgifsAuth.value(session: session)
        do {
            return try await NativeProviderAPI.redgifsNichesPage(session: session, token: token,
                                                                 page: page, limit: limit, includeArtwork: includeArtwork,
                                                                 matching: matching)
        } catch APIError.providerStatus(.redgifs, 401) {
            await redgifsAuth.invalidate(expecting: token)
            let refreshed = try await redgifsAuth.value(session: session)
            return try await NativeProviderAPI.redgifsNichesPage(session: session, token: refreshed,
                                                                 page: page, limit: limit, includeArtwork: includeArtwork,
                                                                 matching: matching)
        }
    }

    // Query the server's niche index instead of scanning the entire catalog
    // for every new search. Keep this separate from clip/keyword search.
    func searchRedgifsNiches(_ search: String) async throws -> [RedgifsNiche] {
        let term = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !DirectorySearch.normalized(term).isEmpty else { return [] }
        var matches: [RedgifsNiche] = []
        var seen = Set<String>()
        for page in 1...1000 {
            try Task.checkCancellation()
            let result: RedgifsNichePage
            do {
                result = try await redgifsNichesPage(page: page, limit: 32, includeArtwork: false, matching: term)
            } catch APIError.providerStatus(.redgifs, let status)
                where page == 1 && [404, 405, 501].contains(status) {
                // Older API deployments may not expose niche search. Never
                // use catalog fallback to get around a denial or rate limit.
                return DirectorySearch.niches(try await redgifsNicheDirectory(), matching: term)
            }
            let fresh = result.items.filter { seen.insert($0.id).inserted }
            matches.append(contentsOf: fresh)
            if !result.hasMore { return matches }
            guard !fresh.isEmpty else {
                throw APIError.server("RedGIFs repeated a page of niche results. Retry search.")
            }
        }
        throw APIError.server("RedGIFs returned more niche search pages than supported.")
    }

    // Search the provider directory independently of the visible gallery.
    // Avoid per-niche artwork requests while indexing and share the scan
    // across search fields/keystrokes. Do not silently truncate the results.
    func redgifsNicheDirectory() async throws -> [RedgifsNiche] {
        if let saved = nicheDirectorySnapshot, saved.expiry > .now { return saved.items }
        if let running = nicheDirectoryFlight { return try await running.value }
        let running = Task { () throws -> [RedgifsNiche] in
            var entries: [RedgifsNiche] = []
            var seen = Set<String>()
            for page in 1...1000 {
                try Task.checkCancellation()
                let result = try await self.redgifsNichesPage(page: page, limit: 32, includeArtwork: false)
                let fresh = result.items.filter { seen.insert($0.id).inserted }
                entries.append(contentsOf: fresh)
                if !result.hasMore { return entries }
                guard !fresh.isEmpty else {
                    throw APIError.server("The niche directory repeated a page before reaching its end. Retry search.")
                }
            }
            throw APIError.server("The niche directory exceeded its supported page range.")
        }
        nicheDirectoryFlight = running
        defer { nicheDirectoryFlight = nil }
        let entries = try await running.value
        nicheDirectorySnapshot = (entries, .now.addingTimeInterval(600))
        return entries
    }

    func mangaPages(bookID: String) async throws -> [URL] {
        try await NativeProviderAPI.nhentaiPages(session: session, bookID: bookID)
    }

    private func cachedSpankBangPosts(query: ParsedQuery, page: Int, immersive: Bool) async throws -> PostPage {
        let key = "\(page)|\(immersive)|\(QueryParser.formatted(query))"
        if let saved = spankBangPages[key], saved.expiry > .now { return saved.page }
        if let pending = spankBangTasks[key] { return try await pending.value }
        let clientSession = session
        let request = Task<PostPage, Error> {
            try await SpankBangPublicCatalog.posts(session: clientSession, query: query, page: page, immersive: immersive)
        }
        spankBangTasks[key] = request
        defer { spankBangTasks[key] = nil }
        do {
            let result = try await request.value
            try Task.checkCancellation()
            if !result.items.isEmpty {
                spankBangPages[key] = (result, .now.addingTimeInterval(60))
                if spankBangPages.count > 16,
                   let oldest = spankBangPages.min(by: { $0.value.expiry < $1.value.expiry })?.key {
                    spankBangPages.removeValue(forKey: oldest)
                }
            }
            return result
        } catch {
            let transient: Bool
            if let failure = error as? APIError, case .providerStatus(_, let status) = failure {
                transient = (500...599).contains(status)
            } else if let network = error as? URLError {
                transient = [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost].contains(network.code)
            } else { transient = false }
            if !Task.isCancelled, transient, let saved = spankBangPages[key],
               saved.expiry > .now.addingTimeInterval(-5 * 60) { return saved.page }
            throw error
        }
    }

    private func cachedEromePosts(query: ParsedQuery, page: Int, sort: String,
                                  immersive: Bool) async throws -> PostPage {
        let key = "\(page)|\(sort)|\(immersive)|\(QueryParser.formatted(query))"
        if let cached = eromePages[key], cached.expiry > .now { return cached.page }
        if let pending = eromePageTasks[key] { return try await pending.value }
        let clientSession = session
        let request = Task<PostPage, Error> {
            try await NativeProviderAPI.erome(session: clientSession, query: query,
                                              page: page, sort: sort, immersive: immersive)
        }
        eromePageTasks[key] = request
        defer { eromePageTasks[key] = nil }
        let result = try await request.value
        eromePages[key] = (result, .now.addingTimeInterval(90))
        if eromePages.count > 20 { eromePages = eromePages.filter { $0.value.expiry > .now } }
        return result
    }

    private func cachedHanimePosts(query: ParsedQuery, page: Int, sort: String,
                                    immersive: Bool) async throws -> PostPage {
        let catalog = try await cachedHanimeCatalog()
        try Task.checkCancellation()
        return try NativeProviderAPI.hanimePage(catalog, query: query, page: page,
                                                sort: sort, immersive: immersive)
    }

    private func cachedHanimeCatalog() async throws -> [Post] {
        if let saved = hanimeCatalogSnapshot, saved.expiry > .now { return saved.posts }
        if let running = hanimeCatalogTask {
            do { return try await running.value }
            catch { return try hanimeCatalogFallback(error) }
        }
        let clientSession = session
        let pending = Task { try await NativeProviderAPI.hanimeCatalog(session: clientSession) }
        hanimeCatalogTask = pending
        defer { hanimeCatalogTask = nil }
        do {
            let catalog = try await pending.value
            if !catalog.isEmpty {
                hanimeCatalogSnapshot = (catalog, .now.addingTimeInterval(120))
            }
            return catalog
        } catch { return try hanimeCatalogFallback(error) }
    }

    private func hanimeCatalogFallback(_ error: Error) throws -> [Post] {
        // Cached metadata may survive ordinary server or transport outages.
        // Access restrictions and rate limits still surface.
        let transient: Bool
        if let failure = error as? APIError, case .providerStatus(_, let status) = failure {
            transient = (500...599).contains(status)
        } else if let network = error as? URLError {
            transient = [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost].contains(network.code)
        } else { transient = false }
        if !Task.isCancelled, transient, let saved = hanimeCatalogSnapshot,
           saved.expiry > .now.addingTimeInterval(-15 * 60) { return saved.posts }
        throw error
    }

    private func cachedNHentaiPosts(query: ParsedQuery, page: Int, sort: String,
                                    immersive: Bool) async throws -> PostPage {
        if immersive { return PostPage(items: [], hasMore: false) }
        let key = "\(page)|\(sort)|\(QueryParser.formatted(query))"
        if let saved = nhentaiPages[key], saved.expiry > .now { return saved.page }
        if let running = nhentaiPageTasks[key] { return try await running.value }
        let clientSession = session
        let request = Task<PostPage, Error> {
            try await NativeProviderAPI.nhentai(session: clientSession, query: query,
                page: page, sort: sort, immersive: false)
        }
        nhentaiPageTasks[key] = request
        defer { nhentaiPageTasks[key] = nil }
        do {
            let page = try await request.value
            nhentaiPages[key] = (page, .now.addingTimeInterval(90))
            if nhentaiPages.count > 32 {
                nhentaiPages = nhentaiPages.filter { $0.value.expiry > .now }
            }
            return page
        } catch {
            // A short outage must not immediately blank a catalog that was
            // fetched successfully during this app session.
            if let saved = nhentaiPages[key], saved.expiry > .now.addingTimeInterval(-15 * 60) {
                return saved.page
            }
            throw error
        }
    }

    private func cachedHavenPosts(query: ParsedQuery, page: Int, sort: String,
                                  immersive: Bool) async throws -> PostPage {
        let key = "\(page)|\(sort)|\(immersive)|\(QueryParser.formatted(query))"
        if let saved = havenPages[key], saved.expiry > .now { return saved.page }
        if let running = havenPageTasks[key] { return try await running.value }
        let session = self.session
        let auth = havenAuth
        let request = Task<PostPage, Error> {
            do {
                let token = try await auth.value(session: session)
                do {
                    let result = try await NativeProviderAPI.haven(session: session, token: token,
                        query: query, page: page, sort: sort, immersive: immersive)
                    // Some Warden deployments answer HTTP 200 with an empty
                    // catalog despite public website titles being available.
                    // Don't cache that as a successful first page.
                    if result.items.isEmpty && page == 1 && !immersive {
                        throw APIError.server("Hentai Haven's API returned an empty catalog.")
                    }
                    return result
                } catch APIError.providerStatus(.hhaven, 401) {
                    await auth.invalidate(expecting: token)
                    let replacement = try await auth.value(session: session)
                    let result = try await NativeProviderAPI.haven(session: session, token: replacement,
                        query: query, page: page, sort: sort, immersive: immersive)
                    if result.items.isEmpty && page == 1 && !immersive {
                        throw APIError.server("Hentai Haven's API returned an empty catalog.")
                    }
                    return result
                }
            } catch let apiFailure {
                try Task.checkCancellation()
                guard !immersive, NativeProviderAPI.havenWebsiteURL(sort: sort, query: query, page: page) != nil else { throw apiFailure }
                // API Anything's read-only strategy: try plain HTTP first,
                // then load the actual public site in iOS WebKit. The latter
                // can succeed when an upstream proxy replaces URLSession's
                // response with HTML saying "Site Unavailable".
                do {
                    let page = try await NativeProviderAPI.havenWebsiteCatalog(session: session,
                        query: query, page: page, sort: sort, immersive: immersive)
                    if !page.items.isEmpty { return page }
                } catch is CancellationError { throw CancellationError() }
                catch { }
                try Task.checkCancellation()
                // Injected URLProtocol sessions are deterministic unit/UI
                // tests. Do not escape their fixture transport by opening a
                // real WKWebView against the public internet.
                guard session.configuration.protocolClasses?.isEmpty != false else { throw apiFailure }
                do {
                    let html = try await HavenBrowserCatalog.html(query: query, sort: sort, page: page)
                    let webPage = try NativeProviderAPI.havenWebsitePage(html, query: query,
                        page: page, sort: sort)
                    if !webPage.items.isEmpty { return webPage }
                } catch is CancellationError { throw CancellationError() }
                catch { }
                // An inaccessible website is not proof the user searched
                // for something nonexistent. Preserve the upstream reason.
                throw APIError.server("Hentai Haven's API and public website could not load a usable catalog. Try Browse inside QuickTick. \(apiFailure.localizedDescription)")
            }
        }
        havenPageTasks[key] = request
        defer { havenPageTasks[key] = nil }
        do {
            let response = try await request.value
            // Successful catalogs remain usable for a short outage while
            // token refreshes and the source's upstream API recover.
            havenPages[key] = (response, .now.addingTimeInterval(90))
            if havenPages.count > 24 {
                havenPages = havenPages.filter { $0.value.expiry > .now.addingTimeInterval(-20 * 60) }
            }
            return response
        } catch {
            if let saved = havenPages[key], saved.expiry > .now.addingTimeInterval(-20 * 60) {
                return saved.page
            }
            throw error
        }
    }

    private func cachedArchivePosts(provider: Provider, query: ParsedQuery, page: Int,
                                    immersive: Bool) async throws -> PostPage {
        let key = "\(provider.rawValue)|\(page)|\(immersive)|\(QueryParser.formatted(query))"
        if let entry = archivePages[key], entry.expiry > .now { return entry.page }
        if let running = archivePageTasks[key] { return try await running.value }
        let session = self.session
        let task = Task {
            var resolved = query
            if NativeProviderAPI.archiveVideoTerms(query) == nil,
               !query.included.isEmpty && !query.included.contains(where: {
                NativeProviderAPI.archiveCreatorRoute($0) != nil
            }) {
                let input = query.included.joined(separator: " ")
                let explicit = ArchiveCreator.explicitName(input)
                let name = explicit ?? input
                if DirectorySearch.normalized(name).count >= 2 {
                    // Plain keyword searches fall back to titles when the
                    // creator index is unavailable or the name isn't unique.
                    let directory: [ArchiveCreator]
                    if explicit != nil { directory = try await self.creators(for: provider) }
                    else { directory = (try? await self.creators(for: provider)) ?? [] }
                    if let reference = ArchiveCreator.exactReference(in: directory, query: name) {
                        resolved.included = [reference]
                    } else if explicit != nil {
                        throw APIError.server("Choose a matching artist from the suggestions to search that creator's posts.")
                    }
                } else if explicit != nil {
                    throw APIError.server("Enter at least two characters of the artist's name.")
                }
            }
            return try await NativeProviderAPI.archivePosts(session: session, provider: provider,
                                                             query: resolved, page: page, immersive: immersive)
        }
        archivePageTasks[key] = task
        defer { archivePageTasks.removeValue(forKey: key) }
        do {
            let result = try await task.value
            // Archive APIs and attachment normalization can be slow. Keep a
            // short window for instant tab returns and intermittent outages.
            archivePages[key] = (result, .now.addingTimeInterval(120))
            if archivePages.count > 40 {
                // A burst of fresh queries must not grow the cache without bound.
                // Keep the newest entries, including the short transient-failure fallback.
                let newest = archivePages.sorted { $0.value.expiry > $1.value.expiry }.prefix(40)
                archivePages = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
            }
            return result
        } catch {
            if let saved = archivePages[key], saved.expiry > .now.addingTimeInterval(-20 * 60) {
                return saved.page
            }
            throw error
        }
    }

    func archiveVideoSuggestions(provider: Provider, query: String, knownPosts: [Post] = []) -> [TagSuggestion] {
        guard provider == .kemono || provider == .coomer else { return [] }
        let query = QueryParser.parse(query)
        guard !query.included.contains(where: { $0.lowercased().hasPrefix("artist:") ||
                                                $0.lowercased().hasPrefix("creator:") }) else { return [] }
        let words = NativeProviderAPI.archiveVideoTerms(query) ?? query.included
        let needle = DirectorySearch.normalized(words.joined(separator: " "))
        guard needle.count >= 2 else { return [] }
        let threshold = Date.now.addingTimeInterval(-20 * 60)
        let cached = archivePages.values.filter { $0.expiry > threshold }
            .sorted { $0.expiry > $1.expiry }.prefix(40).flatMap { $0.page.items }
        let titles = (Array(knownPosts.prefix(250)) + cached).compactMap { post -> String? in
            guard post.providerKey == provider, post.type.lowercased() == "video",
                  let caption = post.caption else { return nil }
            let title = caption.replacingOccurrences(of: "\"", with: "")
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let key = DirectorySearch.normalized(title)
            return title.count <= 160 && key.contains(needle) ? title : nil
        }
        let matching = titles.sorted { left, right in
            let a = DirectorySearch.normalized(left), b = DirectorySearch.normalized(right)
            if a.hasPrefix(needle) != b.hasPrefix(needle) { return a.hasPrefix(needle) }
            return a == b ? left < right : a < b
        }
        var seen = Set<String>()
        return matching.filter { seen.insert(DirectorySearch.normalized($0)).inserted }.prefix(6).map { title in
            let video = ParsedQuery(included: ["video:" + title], excluded: [])
            return TagSuggestion(value: QueryParser.formatted(video), label: title, count: 0)
        }
    }

    private func creatorCacheURL(for provider: Provider) -> URL? {
        // Injected sessions have their own provider namespace (including tests).
        guard session === URLSession.shared else { return nil }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("quicktick-\(provider.rawValue)-creators-v1.json")
    }

    private func creators(for provider: Provider) async throws -> [ArchiveCreator] {
        let freshFor: TimeInterval = 3 * 86_400
        let now = Date()
        if let cached = archiveCreators[provider], now.timeIntervalSince(cached.modified) < freshFor {
            return cached.entries
        }
        if let running = archiveCreatorTasks[provider] { return try await running.value }
        if archiveCreators[provider] == nil,
           let file = creatorCacheURL(for: provider),
           let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
           let modified = attributes[.modificationDate] as? Date,
           now.timeIntervalSince(modified) < freshFor,
           let data = try? Data(contentsOf: file),
           let cached = try? JSONDecoder().decode([ArchiveCreator].self, from: data), !cached.isEmpty {
            archiveCreators[provider] = (cached, modified)
            return cached
        }
        let session = self.session
        let running = Task { try await NativeProviderAPI.archiveCreators(session: session, provider: provider) }
        archiveCreatorTasks[provider] = running
        defer { archiveCreatorTasks[provider] = nil }
        let result = try await running.value
        archiveCreators[provider] = (result, .now)
        if let file = creatorCacheURL(for: provider), let data = try? JSONEncoder().encode(result) {
            try? data.write(to: file, options: .atomic)
        }
        return result
    }

    func prefetchArchiveCreators(for provider: Provider) async {
        guard provider == .kemono || provider == .coomer else { return }
        _ = try? await creators(for: provider)
    }

    func absoluteMediaURL(_ value: String, provider: Provider? = nil) throws -> URL {
        guard let url = NativeProviderAPI.mediaURL(value, provider: provider) else { throw APIError.invalidResponse }
        return url
    }

    func resolveMedia(_ post: Post, hanimeVariant: Int = 0) async throws -> ResolvedMedia {
        if post.providerKey == .hanime, post.mediaUrl.isEmpty,
           let base = HanimeGeneratedAPI.configuredURL {
            return try await HanimeGeneratedAPI.resolve(session: session, base: base, post: post)
        }
        if post.providerKey == .erome, post.mediaUrl.isEmpty,
           let base = EromeGeneratedAPI.configuredURL {
            return try await EromeGeneratedAPI.resolve(session: session, base: base, post: post)
        }
        // Public Haven catalog entries use stable watch-page slugs, not the
        // numeric IDs expected by Warden. Resolve the public player directly
        // inside QuickTick; never redirect the user to a website sheet.
        if post.providerKey == .hhaven, !post.id.isEmpty,
           !post.id.allSatisfy(\.isNumber), post.mediaUrl.isEmpty {
            return try await NativeProviderAPI.havenPublicResolve(session: session, post: post)
        }
        let token = post.providerKey == .redgifs && NativeProviderAPI.mediaURL(post.mediaUrl, provider: .redgifs) == nil ? try await redgifsAuth.value(session: session) : nil
        let havenToken = post.providerKey == .hhaven && NativeProviderAPI.mediaURL(post.mediaUrl, provider: .hhaven) == nil
            ? try await havenAuth.value(session: session) : nil
        do {
            return try await NativeProviderAPI.resolve(session: session, credentials: credentials,
                post: post, redgifsToken: token, havenToken: havenToken,
                hanimeVariant: hanimeVariant)
        } catch APIError.providerStatus(.hhaven, 401) {
            guard let havenToken else { throw APIError.invalidResponse }
            await havenAuth.invalidate(expecting: havenToken)
            let refreshed = try await havenAuth.value(session: session)
            return try await NativeProviderAPI.resolve(session: session, credentials: credentials,
                post: post, redgifsToken: token, havenToken: refreshed)
        }
    }

    func comments(_ post: Post) async throws -> CommentPage {
        try await NativeProviderAPI.comments(session: session, credentials: credentials, post: post)
    }

    func suggestions(provider: Provider, query: String) async throws -> [TagSuggestion] {
        if provider == .coomer || provider == .kemono {
            let wantsPopular = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard wantsPopular || ArchiveCreator.predictionTerms(query).joined().count >= 2 else { return [] }
            let entries = try await creators(for: provider)
            try Task.checkCancellation()
            return wantsPopular ? ArchiveCreator.popular(in: entries, provider: provider)
                : ArchiveCreator.suggestions(in: entries, query: query, provider: provider)
        }
        guard !query.isEmpty else { return [] }
        guard provider == .rule34 else { return [] }
        let bytes = try await NativeProviderAPI.data(session: session, url: NativeProviderAPI.url("https://api.rule34.xxx/autocomplete.php", [.init(name: "q", value: query.replacingOccurrences(of: " ", with: "_"))]), provider: provider)
        let rows = NativeProviderAPI.rows(try JSONSerialization.jsonObject(with: bytes))
        return rows.prefix(10).compactMap { row in
            guard let value = row["value"] as? String, !value.isEmpty else { return nil }
            return TagSuggestion(value: value, label: row["label"] as? String ?? value, count: Int(NativeProviderAPI.number(row["count"])))
        }
    }

    // Retained for decoding old test/profile identities. Remote ranking and
    // feedback are disabled: the app's recommender is entirely local.
    func recommend<T: Encodable>(_ body: T) async throws -> Data {
        throw APIError.server("Remote recommendation uploads are disabled.")
    }

    func sync(action: String, recordID: String, verifier: String, payload: SyncEnvelope? = nil) async throws -> Data {
        var obj: [String: Any] = ["action": action, "id": recordID, "verifier": verifier]
        if let payload {
            let encoded = try JSONEncoder().encode(payload)
            obj["payload"] = try JSONSerialization.jsonObject(with: encoded)
        }
        let body = try JSONSerialization.data(withJSONObject: obj)
        return try await request(path: "/api/sync", method: "POST", jsonBody: body)
    }
}
