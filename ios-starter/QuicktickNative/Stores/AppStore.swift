import Foundation
import SwiftUI
import UIKit
import AVFoundation

struct VisualRefreshProgress: Equatable, Sendable {
    var completed: Int
    var total: Int
    var status: String
    var running: Bool
    var fraction: Double { total == 0 ? (running ? 0 : 1) : Double(completed) / Double(total) }
}

/// Prevent a large focused page (especially an archive post with many files)
/// from filling the ranker's first 384 slots before broad discovery is seen.
/// Keep both streams in their original provider order for stable pagination.
enum CandidatePoolMix {
    static func graceMilliseconds(unique: Int, immersive: Bool) -> Int {
        if unique < 3 { return 720 }
        if immersive { return unique < 10 ? 180 : 80 }
        return unique < 10 ? 420 : 260
    }

    // Consecutive pages share one cursor; a fast second page cannot stand
    // in for an unfinished first page, and the last page decides exhaustion.
    static func consecutiveNextPage(first: Int, firstReceived: Bool, secondReceived: Bool) -> Int {
        guard firstReceived else { return first }
        return first + (secondReceived ? 2 : 1)
    }

    static func consecutiveHasMore(first: PostPage?, second: PostPage?) -> Bool {
        guard let first else { return true }
        let last = second ?? first
        return last.hasMore ?? !last.items.isEmpty
    }

    static func interleave(_ focused: [Post], _ broad: [Post]) -> [Post] {
        var mixed: [Post] = []
        mixed.reserveCapacity(focused.count + broad.count)
        for index in 0..<max(focused.count, broad.count) {
            if index < focused.count { mixed.append(focused[index]) }
            if index < broad.count { mixed.append(broad[index]) }
        }
        return mixed
    }
}

@MainActor
final class AppStore: ObservableObject {
    @Published var selectedProvider: Provider = .rule34 {
        didSet {
            // Keep saved Haven items but migrate the old picker selection to Hanime.
            if selectedProvider == .hhaven { selectedProvider = .hanime }
            guard oldValue != selectedProvider else { return }
            do { try localStorage.saveSelectedProvider(selectedProvider) }
            catch { storageWarning = "Could not save the selected source: \(error.localizedDescription)" }
            savedFeeds.removeAll()
            // Home category chips are scoped to one provider. Never carry a
            // category route into another provider's keyword search.
            let previousQuery = QueryParser.parse(queryText)
            // Do not carry another source's tag vocabulary or niche route
            // into a newly selected catalog. Global exclusions stay intact.
            if selectedProvider == .hanime && !previousQuery.included.isEmpty {
                queryText = QueryParser.formatted(ParsedQuery(included: [], excluded: previousQuery.excluded))
                return
            }
            let retainedTerms = previousQuery.included.filter {
                !ProviderSearchCategories.valid($0, provider: oldValue) &&
                    !(oldValue == .redgifs && $0.hasPrefix("niche:"))
            }
            if retainedTerms.count != previousQuery.included.count {
                queryText = QueryParser.formatted(ParsedQuery(included: retainedTerms,
                                                              excluded: previousQuery.excluded))
                return // queryText's didSet invalidates this feed once.
            }
            // Creator references are scoped to one archive's service/user
            // index. Carrying them into a different provider silently builds
            // invalid routes and can surface as HTTP 404 on a tab switch.
            if QueryParser.parse(queryText).included.contains(where: {
                NativeProviderAPI.archiveCreatorRoute($0) != nil
            }) {
                queryText = ""
                return // queryText's didSet invalidates this feed once.
            }
            // An opaque Pornhub filter token must never become part of a
            // Rule34 tag query or another provider's keyword search.
            if selectedProvider != .rule34 || oldValue == .pornhub {
                let plainQuery = SearchFilters.split(queryText).tags
                if plainQuery != queryText { queryText = plainQuery; return }
            }
            invalidateFeed()
        }
    }
    @Published var posts: [Post] = [] {
        didSet { postsByID = Dictionary(posts.map { ($0.stableID, $0) }, uniquingKeysWith: { first, _ in first }) }
    }
    private var postsByID: [String: Post] = [:]
    func postForID(_ id: String) -> Post? { postsByID[id] }
    @Published var activeTab = 0 { didSet {
        guard oldValue != activeTab else { return }
        idleTask?.cancel()
        fullScreenPlaybackID = nil
        protectedHomePostIDs = []
        inlinePlaybackID = nil
        pausedPlaybackID = nil
        players.pauseAll()
    } }
    @Published var isForeground = true { didSet {
        guard oldValue != isForeground else { return }
        if !isForeground { idleTask?.cancel(); stopActiveLearning(); cancelManualVisualRefresh(); players.suspendActivePlayback() }
        else {
            // A rapid inactive→active transition can coalesce SwiftUI task IDs
            // while the app is suspended. Resume the retained player directly,
            // only if its existing feed and visible-post owners still agree.
            let savedOwner = players.suspendedOwner ?? players.activeOwner
            let owner = savedOwner ?? ([0: "home", 1: "immersive", 2: "favorites", 3: "downloads"][activeTab] ?? "home")
            let allowed: Set<String>
            if activeTab == 1 || (activeTab == 0 && owner == "home-immersive") { allowed = Set(posts.map(\.stableID)) }
            else if activeTab == 2 && owner == "favorites-immersive" { allowed = Set(favorites.keys) }
            else if activeTab == 3 && owner == "offline-immersive" { allowed = Set(downloads.records.compactMap { $0.offlinePost?.stableID }) }
            else { allowed = Set(inlinePlaybackID.map { [$0] } ?? []) }
            players.resumeSuspendedPlayback(allowed: allowed, owner: owner, muted: muted, pausedKey: pausedPlaybackID)
            if bootstrapped { visualScanStatus = visualAnalysisEnabled ? "Updating visual recommendations…" : nil; scheduleIdleIntelligence() }
        }
    } }
    @Published var pausedPlaybackID: String?
    @Published var fullScreenPlaybackID: String?
    @Published private(set) var pipPlayer: AVPlayer?
    @Published private(set) var pipPostID: String?
    @Published var pipFullscreen = false
    @Published var pipMuteFeed = UserDefaults.standard.bool(forKey: "quicktick-pip-mute-feed-v1") {
        didSet {
            UserDefaults.standard.set(pipMuteFeed, forKey: "quicktick-pip-mute-feed-v1")
            updatePiPAudioMix()
        }
    }
    func beginFloatingVideo(post: Post, source: AVPlayer) {
        guard post.type.lowercased() == "video", let asset = source.currentItem?.asset else { return }
        closeFloatingVideo()
        let position = source.currentTime()
        let floating = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        floating.volume = 1
        floating.isMuted = false
        floating.automaticallyWaitsToMinimizeStalling = true
        pipPostID = post.stableID
        pipPlayer = floating
        players.pause(post.stableID)
        updatePiPAudioMix()
        if position.isValid, position.seconds.isFinite, position.seconds > 0 {
            floating.seek(to: position, toleranceBefore: .zero, toleranceAfter: .zero) { finished in
                if finished { Task { @MainActor in if self.pipPlayer === floating { floating.play() } } }
            }
        } else { floating.play() }
    }
    func closeFloatingVideo() {
        pipPlayer?.pause()
        pipPlayer = nil
        pipPostID = nil
        pipFullscreen = false
        updatePiPAudioMix()
    }
    private func updatePiPAudioMix() {
        players.feedVolumeScale = pipPlayer == nil ? 1 : (pipMuteFeed ? 0 : 0.15)
    }
    // The Home stack is unmounted when another tab is opened. Remember the
    // visible media across that gap while its geometry preferences reappear.
    private(set) var retainedHomePlaybackID: String?
    @Published var inlinePlaybackID: String? { didSet {
        if activeTab == 0, let inlinePlaybackID { retainedHomePlaybackID = inlinePlaybackID }
        if oldValue != inlinePlaybackID {
            idleTask?.cancel(); pausedPlaybackID = nil
            if players.activeOwner != "immersive", players.activeOwner?.hasSuffix("-immersive") != true {
                players.transitionVisiblePost()
            }
        }
    } }
    @Published var queryText = "" { didSet { if oldValue != queryText && !committingSearch { invalidateFeed() } } }
    @Published var feedSort = "recommended" { didSet { if oldValue != feedSort && !committingSearch { invalidateFeed() } } }
    @Published private(set) var feedRevision = UUID()
    @Published var favorites: [String: Post] = [:] {
        didSet {
            favoriteExclusionIDs = Set(favorites.values.flatMap { FeedExclusions.identifiers($0) })
            // Refresh from the complete latest snapshot and cancel obsolete
            // updates. Neither model inference nor network work blocks taps.
            favoriteSyncTask?.cancel()
            let snapshot = Array(favorites.values)
            let likedAt = local.snapshot.favoriteMeta.mapValues(\.updatedAt)
            favoriteSyncTask = Task(priority: .utility) { [weak self] in
                guard let self, !Task.isCancelled else { return }
                await self.recommendations.configureFavorites(snapshot, likedAt: likedAt)
                guard !Task.isCancelled else { return }
                await self.visual.reconcileFavorites(snapshot)
            }
        }
    }
    /// Favorites represent the order the user liked them, not the provider's
    /// post IDs or publish dates. Older imported profiles can lack metadata;
    /// those entries are stable at the end until liked again.
    var newestFavorites: [Post] {
        Self.sortFavoritesNewestFirst(favorites, metadata: local.snapshot.favoriteMeta)
    }
    /// The weekly recap uses the time the user liked a post, not the date
    /// an artist uploaded it. Imported favorites with no timestamp remain in
    /// the all-time profile instead of being presented as this week's likes.
    var wrappedWeeklyFavorites: [Post] {
        guard let weekStart = Calendar(identifier: .iso8601)
            .dateInterval(of: .weekOfYear, for: .now)?.start else { return [] }
        let millis = Int64(weekStart.timeIntervalSince1970 * 1_000)
        return newestFavorites.filter { (local.snapshot.favoriteMeta[$0.stableID]?.updatedAt ?? 0) >= millis }
    }
    static func sortFavoritesNewestFirst(_ favorites: [String: Post],
                                         metadata: [String: FavoriteMeta]) -> [Post] {
        favorites.values.sorted { lhs, rhs in
            let left = metadata[lhs.stableID]?.updatedAt ?? 0
            let right = metadata[rhs.stableID]?.updatedAt ?? 0
            return left == right ? lhs.stableID < rhs.stableID : left > right
        }
    }
    private var favoriteSyncTask: Task<Void, Never>?
    private var favoriteExclusionIDs: Set<String> = []
    @Published var exclusions: [String] = []
    @Published var isStudioPresented = false
    @Published var tasteSetup = TasteSetup()
    @Published var lastError: String?
    @Published private(set) var providerCooldowns: [Provider: Date] = [:]
    var feedRetryAfter: Date? { providerCooldowns[selectedProvider] }
    private func recordFeedError(_ error: Error, provider: Provider) {
        if let deadline = (error as? APIError)?.retryAfter { providerCooldowns[provider] = deadline }
        lastError = error.localizedDescription
    }
    @Published private(set) var syncID = ""
    @Published private(set) var cloudSyncEnabled = false
    @Published private(set) var recommendationMode = "On-device recommendations"
    @Published private(set) var recommendationRescanStatus: String?
    @Published private(set) var isUnifiedRecommendationRefreshRunning = false
    private var unifiedRecommendationRefreshTask: Task<Void, Never>?
    private var unifiedRecommendationRefreshID = UUID()
    @Published private(set) var isLoading = false
    @Published private(set) var hasMore = true
    @Published var learnedInterests: [String] = []
    @Published var resetStatus: String?
    @Published var storageWarning: String?
    @Published var pendingProfileImport: RecommendationTransfer?
    @Published var profileTransferError: String?
    @Published var immersionFraming = false { didSet { persistLocal() } }
    @Published var muted = false { didSet { persistLocal() } }
    @Published private(set) var feedMediaOnly = false
    private var candidateContext: String?
    private var nextPage = 1
    private var publishedNextPage = 1
    private var publishedQuery = ""
    private var publishedSort = "recommended"
    private var encountered: Set<String> = []
    private var generation = UUID()
    @Published var visualAnalysisEnabled = (UserDefaults.standard.object(forKey: "quicktick-visual-analysis-v1") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(visualAnalysisEnabled, forKey: "quicktick-visual-analysis-v1"); scheduleIdleIntelligence() }
    }

    func visualModelDidInstall() {
        visualScanStatus = "MobileCLIP installed · refreshing real-life visual preferences when idle"
        if visualAnalysisEnabled { scheduleIdleIntelligence() }
    }
    let visual = VisualAnalysisService()
    @Published private(set) var visualScanStatus: String?
    @Published private(set) var manualVisualProgress: VisualRefreshProgress?
    var isManualVisualScanRunning: Bool { manualVisualProgress?.running == true }
    private var manualVisualTask: Task<Void, Never>?
    private var manualVisualID = UUID()
    private var feedExclusions = FeedExclusions()
    private var visualScores: [String: Double] = [:]
    private var activeLearningTask: Task<Void, Never>?
    private var activeLearningID = UUID()
    private var memoryCooldown = Date.distantPast
    private var idleTask: Task<Void, Never>?
    private var plannedAcquisition: RecommendationEngine.CandidateRequest?
    private var candidateCursors: [String: Int] = [:]
    private var lastFeedMotion = Date.distantPast
    private var motionTask: Task<Void, Never>?
    private var visualDiscoveryRound = 0
    private var persistenceTask: Task<Void, Never>?
    private var pendingSkipIntents: Set<String> = []
    private var semanticTask: Task<Void, Never>?
    private var refreshFlight: Task<Void, Never>?
    private var pageFlight: Task<Void, Never>?
    private var local = LocalAppState()
    private let localStorage: LocalStateStore
    private let feedPreviewPersistence: FeedPreviewPersistence
    private var warmFeedRestored = false
    @Published private(set) var syncStatus = "Not yet synced"
    @Published private(set) var syncFailed = false
    @Published private(set) var isSyncing = false
    private var syncFlight: Task<Void, Error>?
    private var syncRevision = 0
    @Published private(set) var bootstrapped = false
    private var bootstrapInProgress = false
    private var lastSyncAttempt = Date.distantPast
    private var syncTask: Task<Void, Never>?
    private var restoreFailed = false

    let api: QuicktickAPIClient
    let recommendations = RecommendationEngine()
    let players = PlayerPool()
    let audio = BackgroundAudioPlayer()
    let recommendationPersistence = RecommendationPersistence()
    lazy var resolver = MediaResolver(api: api)
    lazy var downloads = DownloadManager(resolver: resolver)
    lazy var sync = QuicktickSyncService(api: api)

    init(api: QuicktickAPIClient = QuicktickAPIClient(), localStorage: LocalStateStore = LocalStateStore()) {
        self.localStorage = localStorage
        self.feedPreviewPersistence = FeedPreviewPersistence(directory: localStorage.url.deletingLastPathComponent())
        self.api = api
        if let saved = localStorage.loadSelectedProvider() { selectedProvider = saved }
        players.onPlaybackStart = { [weak self] in
            self?.idleTask?.cancel()
            self?.stopActiveLearning(); self?.startActiveLearning()
            if self?.visualScanStatus != nil, self?.visualScanStatus != "Visual update paused for playback" { self?.visualScanStatus = "Visual update paused for playback" }
        }
    }

    func bootstrap() async {
        guard !bootstrapped, !bootstrapInProgress else { return }
        bootstrapInProgress = true
        defer { bootstrapInProgress = false }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-testing") {
            if ProcessInfo.processInfo.arguments.contains("--ui-testing-first-run") {
                UserDefaults.standard.removeObject(forKey: "quicktick-first-run-completed-v2")
            }
            pageFlight?.cancel(); hasMore = false; lastError = nil
            if ProcessInfo.processInfo.arguments.contains("--ui-testing-sync-login") { syncID = UITestSyncSupport.syncID; cloudSyncEnabled = true; await api.setCloudSyncEnabled(true) }
            tasteSetup.sources[selectedProvider.rawValue] = TasteChoice(done: true)
            posts = (try? await UITestMediaFactory.shared.posts(sort: feedSort)) ?? []
            if ProcessInfo.processInfo.arguments.contains("--ui-testing-download-images") { downloads.useUITestDownloads(posts) }
            hasMore = false; bootstrapped = true
            FeedFrameMonitor.shared.startIfRequested()
            return
        }
        #endif
        do {
            let savedState = try localStorage.load()
            local = savedState
            // Website Sync is retired from the UI. Never silently keep sending
            // an existing user's profile after the control has been removed.
            cloudSyncEnabled = false
            local.cloudSyncEnabled = false
            await api.setCloudSyncEnabled(false)
            favorites = local.snapshot.favorites; exclusions = local.snapshot.exclusions.tags
            tasteSetup = local.snapshot.preferences.value
            immersionFraming = savedState.immersionFraming
            // Older releases defaulted to muted before audio was configured.
            // Enable audio once on upgrade, then preserve explicit mute choices.
            muted = savedState.audioPreferenceVersion == nil ? false : savedState.muted
        } catch { restoreFailed = true; storageWarning = error.localizedDescription }
        if let saved = KeychainStore.get(account: "quicktick-sync-id"), (try? QuicktickSyncCrypto.parse(saved)) != nil {
            syncID = saved
        } else if cloudSyncEnabled {
            let generated = QuicktickSyncCrypto.generate()
            do { try KeychainStore.set(generated, account: "quicktick-sync-id"); syncID = generated }
            catch { lastError = "Keychain: \(error.localizedDescription)" }
        }
        if let savedRecommendations = await recommendationPersistence.load() {
            let migrated = savedRecommendations.upgradedForCurrentRanking()
            await restoreRecommendationState(migrated)
            let fromLegacyFile = await recommendationPersistence.loadedLegacyFile
            if savedRecommendations.version < RecommendationState.currentVersion || fromLegacyFile {
                // Persist once, rather than resetting cursors on every launch.
                await recommendationPersistence.save(migrated)
            }
        }
        await recommendations.configureFavorites(Array(favorites.values),
            likedAt: local.snapshot.favoriteMeta.mapValues(\.updatedAt))
        await visual.reconcileFavorites(Array(favorites.values))
        let recommendationWarning = await recommendationPersistence.lastError
        if let recommendationWarning { storageWarning = recommendationWarning }
        var credentials = ProviderCredentials()
        credentials.rule34User = KeychainStore.get(account: "rule34-user") ?? ""
        credentials.rule34Key = KeychainStore.get(account: "rule34-key") ?? ""
        credentials.pornhubSession = KeychainStore.get(account: "pornhub-session") ?? ""
        local.snapshot.rule34.credentials = Rule34Credentials(userId: credentials.rule34User, apiKey: credentials.rule34Key, remember: !credentials.rule34Key.isEmpty)
        local.snapshot.pornhub.auth.username = KeychainStore.get(account: "pornhub-username") ?? ""
        local.snapshot.pornhub.auth.session = credentials.pornhubSession
        await api.setCredentials(credentials)
        downloads.onCompleted = { [weak self] post in Task { await self?.record(.download, post: post) } }
        // Migrate older installations only when no explicit selection exists.
        // A late preview write must never override a more recent source choice.
        if localStorage.loadSelectedProvider() == nil,
           let previousProvider = await feedPreviewPersistence.recentProvider(),
           localStorage.loadSelectedProvider() == nil {
            selectedProvider = previousProvider
            do { try localStorage.saveSelectedProvider(selectedProvider) }
            catch { storageWarning = "Could not restore the selected source: \(error.localizedDescription)" }
        }
        let startupProvider = selectedProvider
        let startupQuery = queryText
        let startupSort = feedSort
        let startupMediaOnly = activeTab == 1
        let cached = await feedPreviewPersistence.load(provider: startupProvider, query: startupQuery,
                                                       sort: startupSort, mediaOnly: startupMediaOnly)
        if activeTab < 2, startupProvider == selectedProvider, startupQuery == queryText,
           startupSort == feedSort, startupMediaOnly == (activeTab == 1), !cached.isEmpty {
            let banned = exclusions + QueryParser.parse(queryText).excluded + tasteChoice(for: selectedProvider).notInto
            let visible = cached.filter {
                $0.providerKey == startupProvider && (!startupMediaOnly || $0.isImmersiveMedia)
                    && !RecommendationTagRules.rejects($0, exclusions: banned)
            }
            if !visible.isEmpty {
                posts = visible; encountered = Set(visible.map(\.stableID))
                feedMediaOnly = startupMediaOnly
                warmFeedRestored = true
            }
        }
        bootstrapped = true
        visualScanStatus = visualAnalysisEnabled ? "Updating visual recommendations…" : nil
        if activeTab < 2 { await refresh(immersive: activeTab == 1) }
        FeedFrameMonitor.shared.startIfRequested()
        Task(priority: .utility) { await downloads.restoreTasks(); await syncWhenActive() }
    }

    func setCloudSyncEnabled(_ enabled: Bool) async throws {
        syncTask?.cancel(); syncFlight?.cancel()
        cloudSyncEnabled = enabled
        await api.setCloudSyncEnabled(enabled)
        if enabled, syncID.isEmpty {
            let generated = QuicktickSyncCrypto.generate()
            do { try KeychainStore.set(generated, account: "quicktick-sync-id"); syncID = generated }
            catch { cloudSyncEnabled = false; await api.setCloudSyncEnabled(false); throw error }
        }
        local.cloudSyncEnabled = enabled
        syncFailed = false
        syncStatus = enabled ? "Website Sync enabled. Use Sync now or connect your existing ID." : "Website Sync is off. Your profile stays on this device."
        persistLocal()
    }

    func connectSyncID(_ value: String) async throws {
        guard cloudSyncEnabled else { throw APIError.server("Enable optional website Sync first.") }
        let canonical = try QuicktickSyncCrypto.parse(value).full
        if let flight = syncFlight { _ = try? await flight.value }
        guard !isSyncing else { throw APIError.server("Sync is already running. Please wait.") }
        isSyncing = true; syncFailed = false; syncStatus = "Checking cloud profileÃƒÆ’Ã†â€™Ãƒâ€šÃ‚Â¢ÃƒÆ’Ã‚Â¢ÃƒÂ¢Ã¢â€šÂ¬Ã…Â¡Ãƒâ€šÃ‚Â¬ÃƒÆ’Ã¢â‚¬Å¡Ãƒâ€šÃ‚Â¦"
        defer { isSyncing = false }
        do {
            // Verify the server response and decrypt before replacing a working identity.
            let (remote, _) = try await sync.pull(syncID: canonical)
            try Task.checkCancellation()
            guard cloudSyncEnabled else { throw CancellationError() }
            try KeychainStore.set(canonical, account: "quicktick-sync-id")
            syncID = canonical
            syncTask?.cancel()
            if let remote { try await applySyncSnapshot(remote) }
            syncStatus = "Saving merged profileÃƒÆ’Ã†â€™Ãƒâ€šÃ‚Â¢ÃƒÆ’Ã‚Â¢ÃƒÂ¢Ã¢â€šÂ¬Ã…Â¡Ãƒâ€šÃ‚Â¬ÃƒÆ’Ã¢â‚¬Å¡Ãƒâ€šÃ‚Â¦"
            let revision = syncRevision
            try await sync.push(syncID: canonical, snapshot: currentSnapshot())
            syncStatus = remote == nil ? "Cloud profile created. Use this same ID on your other devices." : "Cloud profile merged and synced."
            syncFailed = false; lastSyncAttempt = .now
            if syncRevision != revision { queueSync() }
        } catch {
            syncFailed = true; syncStatus = error.localizedDescription
            throw error
        }
    }

    func syncWhenActive() async {
        guard cloudSyncEnabled, bootstrapped, !syncID.isEmpty, !isSyncing, Date().timeIntervalSince(lastSyncAttempt) >= 30 else { return }
        lastSyncAttempt = .now
        do {
            try await syncNow()
            if posts.isEmpty { await refresh() }
        } catch { /* syncNow exposes the error in Settings without hiding the feed. */ }
    }

    func handleMemoryPressure() {
        memoryCooldown = .now.addingTimeInterval(30); stopActiveLearning()
        cancelManualVisualRefresh()
        semanticTask?.cancel(); idleTask?.cancel()
        players.retain(Set(players.activeKey.map { [$0] } ?? []))
        Task { await MediaImagePipeline.shared.clearDecoded(); await recommendations.releaseSemanticModel(); await visual.releaseModels() }
    }

    /// Image generation and feed analysis are mutually exclusive heavy tasks.
    /// Await their teardown before Mirage allocates its Metal buffers.
    func prepareForImageGeneration() async {
        stopActiveLearning()
        cancelManualVisualRefresh()
        semanticTask?.cancel(); idleTask?.cancel()
        inlinePlaybackID = nil
        players.releaseAll()
        await MediaImagePipeline.shared.clearDecoded()
        await recommendations.releaseSemanticModel()
        await visual.releaseModels()
    }

    private func invalidateFeed() {
        warmFeedRestored = false
        fullScreenPlaybackID = nil
        idleTask?.cancel(); plannedAcquisition = nil
        refreshFlight?.cancel(); pageFlight?.cancel(); semanticTask?.cancel(); semanticTask = nil
        generation = UUID(); feedRevision = generation; posts = []; encountered = []; nextPage = 1
        publishedNextPage = 1; publishedQuery = queryText; publishedSort = feedSort
        hasMore = true; candidateContext = nil; isLoading = false; lastError = nil; inlinePlaybackID = nil; players.releaseAll()
        learnedInterests = []; recommendationMode = "On-device recommendations"
    }

    func refresh(immersive: Bool = false, trainSearch: Bool = false) async {
        // Only bootstrap itself can start the first feed, after restoring
        // credentials, preferences and the selected source.
        guard !bootstrapInProgress || bootstrapped else { return }
        if let deadline = feedRetryAfter, deadline > .now {
            let mediaOnly = immersive || activeTab == 1
            if feedMediaOnly != mediaOnly { invalidateFeed(); feedMediaOnly = mediaOnly }
            // Preference edits still apply locally while the provider is cooling
            // down. No network retry or model inference is needed for this rank.
            let parsed = QueryParser.parse(queryText)
            let banned = exclusions + parsed.excluded + tasteChoice(for: selectedProvider).notInto
            posts = posts.filter {
                $0.providerKey == selectedProvider && (!mediaOnly || $0.isImmersiveMedia)
                    && !RecommendationTagRules.rejects($0, exclusions: banned)
            }
            if feedSort == "recommended", parsed.included.isEmpty {
                posts = feedExclusions.filter(posts, favorites: Array(favorites.values), recommended: true, favoriteIDs: favoriteExclusionIDs)
            }
            lastError = APIError.rateLimited(selectedProvider, deadline).localizedDescription; return
        }
        refreshFlight?.cancel(); pageFlight?.cancel(); semanticTask?.cancel(); idleTask?.cancel()
        let flight = Task { await performRefresh(immersive: immersive, trainSearch: trainSearch) }
        refreshFlight = flight
        await withTaskCancellationHandler { await flight.value } onCancel: { flight.cancel() }
    }
    private struct SavedFeed {
        var provider: Provider
        var query: String
        var sort: String
        var publishedQuery: String
        var publishedSort: String
        var posts: [Post]
        var encountered: Set<String>
        var nextPage: Int
        var hasMore: Bool
        var context: String?
        var protected: Set<String>
        var topic: String?
    }
    private var savedFeeds: [Int: SavedFeed] = [:]
    private var committingSearch = false
    private(set) var selectedTopicTerm: String?
    var searchDrafts: [Int: SearchDraft] = [:]
    func commitSearch(query: String, sort: String) {
        if query != queryText { selectedTopicTerm = nil }
        committingSearch = true
        queryText = query; feedSort = sort
        committingSearch = false
    }
    /// The topic chip is a curated recommendation filter, distinct from the
    /// user's free-form Search. Popular always keeps the provider's native
    /// ordering; Recommended additionally checks learned affinities.
    func commitSuggestedTopic(_ term: String?, excluded: [String]) {
        let parsed = ParsedQuery(included: term.map { [$0] } ?? [], excluded: excluded)
        commitSearch(query: QueryParser.formatted(parsed), sort: feedSort)
        selectedTopicTerm = term
    }
    func selectFeedTab(_ tab: Int) async {
        if beginFeedTabSelection(tab) { await refresh(immersive: tab == 1) }
    }

    /// Commit tab state before returning to the button's touch handler.
    /// Scheduling the entire selection inside an unstructured Task allowed a
    /// rapid second tap to hit a dock that was being replaced by the first
    /// selection, silently dropping the second button action.
    @discardableResult
    func beginFeedTabSelection(_ tab: Int) -> Bool {
        guard (0...3).contains(tab) else { return false }
        if tab == activeTab {
            // Re-selecting the same tab refreshes its current query and sort.
            // Never discard an explicit user search to force Recommended.
            return tab < 2
        }
        if activeTab < 2 {
            savedFeeds[activeTab] = SavedFeed(provider: selectedProvider, query: queryText, sort: feedSort, publishedQuery: publishedQuery, publishedSort: publishedSort,
                posts: posts, encountered: Set(posts.map(\.stableID)), nextPage: publishedNextPage, hasMore: hasMore,
                context: candidateContext, protected: protectedImmersiveIDs, topic: selectedTopicTerm)
        }
        refreshFlight?.cancel(); pageFlight?.cancel(); semanticTask?.cancel()
        generation = UUID(); feedRevision = generation; isLoading = false
        fullScreenPlaybackID = nil; activeTab = tab
        guard tab < 2 else { return false }
        feedMediaOnly = tab == 1
        if let saved = savedFeeds[tab], saved.provider == selectedProvider {
            commitSearch(query: saved.query, sort: saved.sort)
            selectedTopicTerm = saved.topic
            let blocked = Set((exclusions + QueryParser.parse(saved.query).excluded + tasteChoice(for: selectedProvider).notInto).map { $0.lowercased() })
            posts = saved.posts.filter { !RecommendationTagRules.rejects($0, exclusions: Array(blocked)) }; encountered = saved.encountered; nextPage = saved.nextPage
            publishedNextPage = nextPage; publishedQuery = saved.publishedQuery; publishedSort = saved.publishedSort
            hasMore = saved.hasMore; candidateContext = saved.context
            protectedImmersiveIDs = saved.protected; lastError = nil
            // The outgoing Immersive snapshot may be empty or contain other
            // posts. Validate the remembered Home video only after restoring
            // and filtering Home's own snapshot.
            if tab == 0, let retainedHomePlaybackID,
               postsByID[retainedHomePlaybackID]?.isImmersiveMedia == true {
                inlinePlaybackID = retainedHomePlaybackID
            }
            return (posts.isEmpty && nextPage <= 1) || publishedQuery != queryText || publishedSort != feedSort
        }
        commitSearch(query: "", sort: "recommended")
        posts = []; encountered = []; nextPage = 1; candidateContext = nil; protectedImmersiveIDs = []
        return true
    }
    private func performRefresh(immersive: Bool, trainSearch: Bool) async {
        guard !Task.isCancelled else { return }
        var previousVisible = posts
        let mediaOnly = immersive || activeTab == 1
        var keepWarmFeed = warmFeedRestored && !previousVisible.isEmpty && feedMediaOnly == mediaOnly
        warmFeedRestored = false
        feedMediaOnly = mediaOnly
        protectedImmersiveIDs = []; immersivePlaybackID = nil
        generation = UUID(); feedRevision = generation; inlinePlaybackID = nil; players.pauseAll()
        let token = generation
        let requestedSort = feedSort
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-testing") {
            let fixture = (try? await UITestMediaFactory.shared.posts(sort: requestedSort)) ?? []
            // Fixture creation suspends while media is prepared. An older
            // Popular refresh must never publish after the user has already
            // switched back to Recommended (or left the tab).
            guard !Task.isCancelled, generation == token, feedSort == requestedSort else { return }
            posts = fixture; hasMore = false
            return
        }
        #endif
        plannedAcquisition = nil
        let feedStarted = Date()
        let requestedQuery = queryText
        let provider = selectedProvider
        // A refresh starts with a new feed, but that does not mean the user
        // wants the same character/artist cluster as the previous screen.
        let recentProviderPosts = Array(previousVisible.filter { $0.providerKey == provider }.suffix(12))
        isLoading = true
        var releasedLoading = false
        defer { if generation == token && !releasedLoading { isLoading = false } }
        if mediaOnly, previousVisible.isEmpty, requestedQuery.isEmpty, requestedSort == "recommended" {
            let cached = await feedPreviewPersistence.load(provider: provider, query: requestedQuery,
                                                           sort: requestedSort, mediaOnly: true)
            guard generation == token, !Task.isCancelled else { return }
            let banned = exclusions + tasteChoice(for: provider).notInto
            let visible = feedExclusions.filter(cached.filter {
                $0.providerKey == provider && $0.isImmersiveMedia &&
                    !RecommendationTagRules.rejects($0, exclusions: banned)
            }, favorites: Array(favorites.values), recommended: false, favoriteIDs: favoriteExclusionIDs)
            if !visible.isEmpty {
                previousVisible = visible
                keepWarmFeed = true
                posts = visible
            }
        }
        do {
            let parsed = QueryParser.parse(requestedQuery)
            let explicitRedgifsNiche = provider == .redgifs ? NativeProviderAPI.redgifsSelectedNiche(parsed) : nil
            if trainSearch && !queryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let search = SearchFilters.split(queryText).tags
                Task(priority: .utility) { await recordSearch(provider: provider, query: search) }
            }
            let explicitPornhubFilters = provider == .pornhub && (parsed.pornhub?.normalized ?? PornhubSearchFilters()) != PornhubSearchFilters()
            let personalized = requestedSort == "recommended" && parsed.included.isEmpty && !explicitPornhubFilters
            let topicPersonalized = requestedSort == "recommended" &&
                selectedTopicTerm.map { parsed.included.contains($0) } == true
            let tasteRanked = personalized || topicPersonalized
            // Hentai Haven has a small finite catalog; NHentai's public v2 API
            // permits only 15 anonymous catalog calls/minute. Fetch one real
            // page and rank locally rather than racing focused+broad requests.
            // Erome's album pages have real video URLs but very little tag
            // metadata. A focused, two-lane recommendation search can miss
            // every video and wait for dozens of album fetches. Start with
            // the public video catalog and rank the resulting clips locally.
            let directCatalog = personalized && (provider == .hhaven || provider == .nhentai || provider == .hanime ||
                                                 (provider == .erome && mediaOnly))
            let banned = Set((exclusions + parsed.excluded + tasteChoice(for: provider).notInto).map(RecommendationTagRules.canonical))
            let context = provider.rawValue + "|batch40|" + (mediaOnly ? "clips" : "all") + "|" + banned.sorted().joined(separator: ",")
            candidateContext = personalized && !directCatalog ? context : nil
            var requestedPage = 1
            guard generation == token, !Task.isCancelled else { return }
            encountered = []
            var filtered: [Post] = []
            var havenExploration: [Post] = []
            var havenSafeCatalog: [Post] = []
            var hanimeSafeCatalog: [Post] = []
            var nhentaiDiscovery: [Post] = []
            var epornerDiscovery: [Post] = []
            // Skip consumed/filtered pages; never reinsert them just to fill a batch.
            var broaden = false
            // Keep an interactive refresh bounded; users can explicitly load
            // more after three sparse/filtered pages without a long spinner.
            for _ in 0..<(provider == .nhentai && directCatalog ? 1 : 3) {
                guard generation == token, !Task.isCancelled else { return }
                let response: (page: PostPage, request: RecommendationEngine.CandidateRequest?)
                if directCatalog {
                    response = try await fetchCandidates(provider: provider, parsed: parsed,
                        context: nil, page: requestedPage, sort: requestedSort, mediaOnly: mediaOnly)
                } else if personalized && !broaden {
                    response = try await fetchBlendedCandidates(provider: provider, parsed: parsed,
                        context: context, page: requestedPage, sort: requestedSort, mediaOnly: mediaOnly)
                } else {
                    response = try await fetchCandidates(provider: provider, parsed: parsed,
                        context: personalized ? context : nil, page: requestedPage,
                        sort: requestedSort, mediaOnly: mediaOnly, forceBroad: broaden)
                }
                let acquisition = response.request
                let page = response.page
                requestedPage = acquisition?.page ?? requestedPage
                guard generation == token, !Task.isCancelled else { return }
                requestedPage += 1
                nextPage = requestedPage; hasMore = (page.hasMore ?? !page.items.isEmpty) || acquisition?.focused == true
                var incoming = page.items.filter { post in
                    post.providerKey == provider && encountered.insert(post.stableID).inserted && (!mediaOnly || post.isImmersiveMedia)
                        && !RecommendationTagRules.rejects(post, exclusions: Array(banned))
                        && (provider != .redgifs || parsed.included.isEmpty || explicitRedgifsNiche != nil
                            || parsed.included.allSatisfy { NativeProviderAPI.containsKeyword($0, in: post) })
                }
                if personalized, provider == .hhaven, havenSafeCatalog.count < 48 {
                    havenSafeCatalog.append(contentsOf: incoming.prefix(48 - havenSafeCatalog.count))
                }
                if personalized, provider == .hanime, hanimeSafeCatalog.count < 48 {
                    // The v11 Hanime search endpoint is an entire video catalog,
                    // not an indexed WD-tag search. Retain safe video entries
                    // before novelty/strict taste can empty Immersive.
                    hanimeSafeCatalog.append(contentsOf: incoming.prefix(48 - hanimeSafeCatalog.count))
                }
                if personalized, provider == .eporner, epornerDiscovery.count < 120 {
                    // The Eporner browse API can repeatedly return the same
                    // top pages. Record safe candidates before novelty drops
                    // previously offered (but never watched) videos.
                    epornerDiscovery.append(contentsOf: incoming.prefix(120 - epornerDiscovery.count))
                }
                let visibleBeforeNovelty = incoming
                if personalized { incoming = await recommendations.unseenRecommendations(incoming) }
                // An explicitly selected niche is a browse filter, not an FYP
                // recommendation. Show its real results even if those clips
                // were previously viewed or liked.
                if explicitRedgifsNiche == nil {
                    incoming = feedExclusions.filter(incoming, favorites: Array(favorites.values),
                        recommended: tasteRanked, favoriteIDs: favoriteExclusionIDs)
                } else {
                    incoming = incoming.filter { $0.category == explicitRedgifsNiche }
                }
                if incoming.isEmpty, provider == .erome, mediaOnly {
                    // Revisit public clips when everything has already been
                    // offered. Otherwise Erome can permanently say "No videos"
                    // even while its albums contain playable media.
                    incoming = feedExclusions.filter(visibleBeforeNovelty,
                        favorites: Array(favorites.values), recommended: false)
                }
                if personalized, provider == .nhentai {
                    nhentaiDiscovery.append(contentsOf: incoming.prefix(max(0, 40 - nhentaiDiscovery.count)))
                }
                if personalized, provider == .hhaven, havenExploration.count < 32 {
                    // Haven's title index is sparse and has no WD tags until
                    // the idle visual worker has inspected a poster. Retain a
                    // bounded, already-exclusion-checked discovery pool.
                    havenExploration.append(contentsOf: incoming.prefix(32 - havenExploration.count))
                }
                if tasteRanked {
                    // Metadata and cached appearance vectors only: no model
                    // loading, network requests or pixel decoding on first paint.
                    let cachedAppearance = await visual.scores(incoming)
                    let ranked = await recommendations.rankFast(incoming, taste: tasteChoice(for: provider),
                        recent: recentProviderPosts, visualScores: cachedAppearance,
                        strict: provider != .erome && provider != .redgifs && provider != .hanime &&
                            (!topicPersonalized || (favorites.count >= 5 &&
                                provider != .hhaven && provider != .nhentai)))
                    if provider == .redgifs {
                        let nicheTaste = RedgifsNicheAffinity(liked: Array(favorites.values),
                            observed: incoming + recentProviderPosts)
                        filtered = nicheTaste.rankPosts(ranked)
                    } else { filtered = ranked }
                } else { filtered = incoming }
                let focusedMiss = filtered.isEmpty && acquisition?.focused == true
                if focusedMiss, let acquisition {
                    broaden = true
                    if page.hasMore == false { Task { await recommendations.markCandidateDrained(context: acquisition.context) } }
                }
                // Even if a focused title search says "no more pages", one
                // broad catalog request must run before an empty-screen error.
                if !filtered.isEmpty || (directCatalog && !havenSafeCatalog.isEmpty) || (!hasMore && !focusedMiss) { break }
            }
            var immediate = filtered
            if immediate.isEmpty, personalized, provider == .hanime, !hanimeSafeCatalog.isEmpty {
                // Every previously offered Hanime video can be rejected as
                // "already seen" on a later Immersive visit. Keep hard blocks,
                // dislikes and favorites excluded, but allow the provider's
                // actual playable catalog to reappear instead of a dead feed.
                let eligible = feedExclusions.filter(hanimeSafeCatalog,
                    favorites: Array(favorites.values), recommended: false,
                    favoriteIDs: favoriteExclusionIDs)
                if !eligible.isEmpty {
                    let visualEvidence = await visual.scores(eligible)
                    immediate = Array((await recommendations.rankFast(eligible,
                        taste: tasteChoice(for: provider), recent: recentProviderPosts,
                        visualScores: visualEvidence, strict: false)).prefix(24))
                }
            }
            if immediate.isEmpty, personalized, provider == .hhaven, !havenExploration.isEmpty {
                // A handful of clearly provisional discoveries is preferable
                // to an empty Recommended page while WD poster evidence warms.
                // Hard dislikes and exclusions remain enforced by rankFast.
                let visualEvidence = await visual.scores(havenExploration)
                immediate = Array((await recommendations.rankFast(havenExploration,
                    taste: tasteChoice(for: provider), recent: recentProviderPosts,
                    visualScores: visualEvidence, strict: false)).prefix(12))
            }
            if immediate.isEmpty, personalized, provider == .hhaven, !havenSafeCatalog.isEmpty {
                // Haven has a small catalog and sparse title metadata. Once
                // every post has been offered, novelty filtering previously
                // produced a permanent empty Home screen. Revisit diversified
                // safe entries only after exhausting truly fresh candidates.
                // Explicit dislikes, favorites and hard exclusions still apply.
                let eligible = feedExclusions.filter(havenSafeCatalog.shuffled(),
                    favorites: Array(favorites.values), recommended: false,
                    favoriteIDs: favoriteExclusionIDs)
                let visualEvidence = await visual.scores(eligible)
                immediate = Array((await recommendations.rankFast(eligible,
                    taste: tasteChoice(for: provider), recent: recentProviderPosts,
                    visualScores: visualEvidence, strict: false)).prefix(12))
            }
            if immediate.isEmpty, personalized, provider == .nhentai {
                // V2 list responses contain titles and numeric tag IDs, not
                // human-readable tags. Don't mistake missing WD evidence for
                // a dislike and throw away an otherwise healthy catalog.
                let eligible = feedExclusions.filter(nhentaiDiscovery,
                    favorites: Array(favorites.values), recommended: false,
                    favoriteIDs: favoriteExclusionIDs)
                if !eligible.isEmpty {
                    let visualEvidence = await visual.scores(eligible)
                    immediate = Array((await recommendations.rankFast(eligible,
                        taste: tasteChoice(for: provider), recent: recentProviderPosts,
                        visualScores: visualEvidence, strict: false)).prefix(12))
                }
            }
            if immediate.isEmpty, personalized, provider == .eporner, !epornerDiscovery.isEmpty {
                // Recover a useful Home page when the API repeats already
                // offered catalog entries. Still exclude actual impressions,
                // Favorites, hard dislikes and explicit interest mismatches.
                let eligible = feedExclusions.filter(epornerDiscovery,
                    favorites: Array(favorites.values), recommended: true,
                    favoriteIDs: favoriteExclusionIDs)
                if !eligible.isEmpty {
                    let appearance = await visual.scores(eligible)
                    immediate = Array((await recommendations.rankFast(eligible,
                        taste: tasteChoice(for: provider), recent: recentProviderPosts,
                        visualScores: appearance, strict: true)).prefix(24))
                }
            }
            if immediate.isEmpty, explicitRedgifsNiche == nil, !explicitPornhubFilters, provider != .rule34,
               !parsed.included.isEmpty || !parsed.excluded.isEmpty {
                // Some video providers search titles but omit searchable
                // keywords/tags from their index. Keep *verified* matches
                // already loaded when adding a tag from a visible post.
                let cached = NativeProviderAPI.matchingCachedPosts(
                    previousVisible, provider: provider, query: parsed, immersive: mediaOnly)
                    .filter { !RecommendationTagRules.rejects($0, exclusions: Array(banned)) }
                immediate = feedExclusions.filter(cached,
                    favorites: Array(favorites.values), recommended: false,
                    favoriteIDs: favoriteExclusionIDs)
            }
            guard generation == token, !Task.isCancelled else { return }
            posts = immediate.isEmpty && keepWarmFeed && explicitRedgifsNiche == nil && !explicitPornhubFilters
                ? previousVisible : immediate
            if !immediate.isEmpty {
                let snapshot = immediate
                let persistence = feedPreviewPersistence
                Task(priority: .utility) {
                    await persistence.save(snapshot, provider: provider, query: requestedQuery,
                                           sort: requestedSort, mediaOnly: mediaOnly)
                }
            }
            if tasteRanked {
                await recommendations.recordOffered(immediate)
                scheduleRecommendationPersistence()
            }
            publishedNextPage = nextPage; publishedQuery = requestedQuery; publishedSort = requestedSort
            FeedPerformance.emit("first_posts", started: feedStarted, count: immediate.count)
            isLoading = false
            releasedLoading = true
            recommendationMode = "On-device recommendations"
            scheduleIdleIntelligence()
            if generation == token, !restoreFailed {
                if immediate.isEmpty && keepWarmFeed {
                    lastError = nil // Keep a usable, filtered offline-first screen.
                } else if immediate.isEmpty {
                    if ProviderSearchCategories.split(parsed, provider: provider).category != nil {
                        lastError = "No posts found in this category. Choose a different Home category or clear the filter."
                    } else if directCatalog && provider == .hhaven {
                        lastError = havenSafeCatalog.isEmpty
                            ? "Hentai Haven returned no catalog items. Try again when its catalog is available."
                            : "The available Hentai Haven posts were removed by saved favorites or explicit dislikes."
                    } else if provider == .hanime && parsed.included.isEmpty {
                        lastError = "No catalog posts matched the current filters. Try Popular or review your saved exclusions."
                    } else if provider == .eporner, parsed.included.isEmpty, parsed.excluded.isEmpty {
                        lastError = "Eporner has no available videos after your saved filters. Try Popular, adjust your interests, or refresh."
                    } else {
                        lastError = personalized
                            ? "No fresh matches yet. Try Load more, another source, or refine your interests."
                            : "No matches for these tags. Remove a keyword or exclusion to broaden your search."
                    }
                } else { lastError = nil }
            }
        } catch {
            if generation == token, !Task.isCancelled {
                if !keepWarmFeed || provider == .hanime { recordFeedError(error, provider: provider) }
                if keepWarmFeed { hasMore = false }
            }
        }
    }

    func loadMore(immersive: Bool = false) async {
        if let deadline = feedRetryAfter, deadline > .now { return }
        // The initial page belongs to bootstrap/refresh. Lazy footer appearance
        // must not race credential restoration or start a second page-one request.
        guard nextPage > 1, !isLoading, hasMore, publishedQuery == queryText, publishedSort == feedSort else { return }
        idleTask?.cancel()
        // Reserve loading synchronously, so multiple lazy-cell callbacks share one page request.
        isLoading = true
        let flight = Task { await performLoadMore(immersive: immersive) }; pageFlight = flight
        await withTaskCancellationHandler { await flight.value } onCancel: { flight.cancel() }
    }
    private func performLoadMore(immersive: Bool) async {
        let token = generation
        let pageStarted = Date()
        defer { if token == generation { isLoading = false } }
        guard !Task.isCancelled, hasMore else { return }
        let provider = selectedProvider
        do {
            let parsed = QueryParser.parse(queryText)
            let explicitRedgifsNiche = provider == .redgifs ? NativeProviderAPI.redgifsSelectedNiche(parsed) : nil
            lastError = nil
            let directCatalog = (provider == .hhaven || provider == .nhentai || provider == .hanime ||
                                 (provider == .erome && feedMediaOnly)) &&
                feedSort == "recommended" && parsed.included.isEmpty
            let topicPersonalized = feedSort == "recommended" &&
                selectedTopicTerm.map { parsed.included.contains($0) } == true
            let personalizedPage = candidateContext != nil || directCatalog || topicPersonalized
            // Skip sparse, duplicate and fully filtered pages without waiting for
            // a last-card onAppear that will never fire again.
            var broaden = false
            for attempt in 0..<5 {
            guard generation == token, !Task.isCancelled else { return }
            let response = candidateContext != nil && !broaden
                ? try await fetchBlendedCandidates(provider: provider, parsed: parsed,
                    context: candidateContext!, page: nextPage, sort: feedSort, mediaOnly: feedMediaOnly)
                : try await fetchCandidates(provider: provider, parsed: parsed,
                    context: candidateContext, page: nextPage, sort: feedSort,
                    mediaOnly: feedMediaOnly, forceBroad: broaden)
            let acquisition = response.request
            let requestedPage = acquisition?.page ?? nextPage
            let page = response.page
            guard generation == token, !Task.isCancelled else { return }
            nextPage = requestedPage + 1; hasMore = (page.hasMore ?? !page.items.isEmpty) || acquisition?.focused == true
            let banned = Set((exclusions + parsed.excluded + tasteChoice(for: provider).notInto).map(RecommendationTagRules.canonical))
            var candidates = page.items.filter { post in
                post.providerKey == provider && encountered.insert(post.stableID).inserted && (!feedMediaOnly || post.isImmersiveMedia)
                    && !RecommendationTagRules.rejects(post, exclusions: Array(banned))
                    && (provider != .redgifs || parsed.included.isEmpty || explicitRedgifsNiche != nil
                        || parsed.included.allSatisfy { NativeProviderAPI.containsKeyword($0, in: post) })
            }
            let visibleBeforeNovelty = candidates
            if candidateContext != nil { candidates = await recommendations.unseenRecommendations(candidates) }
            if explicitRedgifsNiche == nil {
                candidates = feedExclusions.filter(candidates, favorites: Array(favorites.values),
                    existing: posts, recommended: personalizedPage, favoriteIDs: favoriteExclusionIDs)
            } else {
                candidates = candidates.filter { $0.category == explicitRedgifsNiche }
            }
            if candidates.isEmpty, provider == .erome, feedMediaOnly {
                candidates = feedExclusions.filter(visibleBeforeNovelty,
                    favorites: Array(favorites.values), existing: posts, recommended: false)
            }
            let ranked: [Post]
            if personalizedPage {
                let cachedAppearance = await visual.scores(candidates)
                let strict = await recommendations.rankFast(candidates, taste: tasteChoice(for: provider),
                    recent: Array(posts.suffix(10)), visualScores: cachedAppearance,
                    strict: provider != .erome && provider != .redgifs && provider != .hanime &&
                        (!topicPersonalized || (favorites.count >= 5 &&
                            provider != .hhaven && provider != .nhentai)))
                if strict.isEmpty && directCatalog {
                    ranked = await recommendations.rankFast(candidates, taste: tasteChoice(for: provider),
                        recent: Array(posts.suffix(10)), visualScores: cachedAppearance, strict: false)
                } else if provider == .redgifs {
                    let nicheTaste = RedgifsNicheAffinity(liked: Array(favorites.values),
                        observed: candidates + Array(posts.suffix(30)))
                    ranked = nicheTaste.rankPosts(strict)
                } else { ranked = strict }
            } else { ranked = candidates }
            guard generation == token, !Task.isCancelled else { return }
            if ranked.isEmpty, let acquisition, acquisition.focused {
                broaden = true
                if page.hasMore == false { Task { await recommendations.markCandidateDrained(context: acquisition.context) } }
                guard generation == token, !Task.isCancelled else { return }
            }
            posts.append(contentsOf: ranked)
            if !ranked.isEmpty {
                let snapshot = Array(posts.prefix(48)), persistence = feedPreviewPersistence
                let query = queryText, sort = feedSort, mediaOnly = feedMediaOnly
                Task(priority: .utility) {
                    await persistence.save(snapshot, provider: provider, query: query,
                                           sort: sort, mediaOnly: mediaOnly)
                }
            }
            if personalizedPage {
                await recommendations.recordOffered(ranked)
                scheduleRecommendationPersistence()
            }
            publishedNextPage = nextPage
            FeedPerformance.emit("pagination", started: pageStarted, count: ranked.count)
            scheduleIdleIntelligence()
            if !hasMore || (!(immersive || feedMediaOnly) && !ranked.isEmpty) || ((immersive || feedMediaOnly) && ranked.contains(where: \.isImmersiveMedia)) { break }
            if attempt == 4 { lastError = "No new posts in the last five pages. Tap Load more to continue." }
            }
            guard generation == token, !Task.isCancelled else { return }
        } catch { if token == generation, !Task.isCancelled { recordFeedError(error, provider: provider) } }
    }

    // Rank across two independent candidate pools rather than rearranging a
    // single 40-post search page. Network fetches run in parallel, and only
    // cached metadata is scored on the first paint. A duplicate focused query
    // is replaced by a broad discovery page to avoid two copies of one source.
    private func fetchBlendedCandidates(provider: Provider, parsed: ParsedQuery, context: String,
                                        page: Int, sort: String, mediaOnly: Bool)
        async throws -> (page: PostPage, request: RecommendationEngine.CandidateRequest?) {
        plannedAcquisition = nil
        let taste = tasteChoice(for: provider)
        let exclusions = self.exclusions + parsed.excluded
        let first = await recommendations.candidateRequest(
            context: context, provider: provider, taste: taste, excluded: exclusions)
        // Every batch includes a broad discovery lane. Previously two focused
        // calls could both fetch the same character, leaving the ranker no
        // alternative subjects to choose from, no matter how strong its
        // diversity penalty was.
        var second = await recommendations.candidateRequest(
            context: context, provider: provider, taste: taste, excluded: exclusions,
            forceBroad: true)
        if first.context == second.context {
            let broadKey = context + "|query:"
            let broadCursor: Int
            if let existing = candidateCursors[broadKey] {
                broadCursor = existing
            } else {
                broadCursor = await recommendations.candidatePage(context: broadKey)
            }
            // With no learned interests, *both* plans may already be broad.
            // Use consecutive pages rather than fetch identical URL twice.
            let firstCursor = candidateCursors[first.context] ?? first.page
            second = RecommendationEngine.CandidateRequest(
                context: broadKey,
                query: ParsedQuery(included: [], excluded: first.query.excluded),
                page: first.context == broadKey ? max(broadCursor, firstCursor + 1) : broadCursor,
                focused: false)
        }
        if provider == .redgifs {
            // Keep the regular broad discovery lane on alternating requests.
            // On other rounds search a co-occurring, not-yet-liked topic to
            // acquire genuinely new niche clips for the local reranker.
            let nicheTaste = RedgifsNicheAffinity(liked: Array(favorites.values),
                observed: posts + Array(favorites.values))
            let blocked = Set(RecommendationTagRules.queryExclusions(
                exclusions + taste.notInto).map(RecommendationTagRules.canonical))
            let related = nicheTaste.relatedSearchTerms().filter { !blocked.contains($0) }
            if !related.isEmpty {
                let roundKey = context + "|redgifs-related-round"
                let round = candidateCursors[roundKey] ?? 0
                candidateCursors[roundKey] = round + 1
                if round % 2 == 1 {
                    let term = related[(round / 2) % related.count]
                    if !first.query.included.contains(term) {
                        let key = context + "|redgifs-related:" + term
                        second = RecommendationEngine.CandidateRequest(
                            context: key,
                            query: ParsedQuery(included: [term], excluded: first.query.excluded),
                            page: candidateCursors[key] ?? 1, focused: true)
                    }
                }
            }
        }
        // A distinct recency lane increases catalog coverage without widening
        // explicit searches or increasing the existing two-request budget.
        var discoverySort = sort
        if sort == "recommended", first.focused, !second.focused,
           [.rule34, .redgifs, .pornhub].contains(provider),
           !UserDefaults.standard.bool(forKey: "quicktick-recommendation-v2-only") {
            let roundKey = context + "|fresh-round"
            let round = candidateCursors[roundKey] ?? 0
            candidateCursors[roundKey] = round + 1
            if round.isMultiple(of: 2) {
                let key = context + "|fresh"
                second = RecommendationEngine.CandidateRequest(
                    context: key, query: second.query, page: candidateCursors[key] ?? 1, focused: false)
                discoverySort = "recent"
            }
        }
        func prepared(_ request: RecommendationEngine.CandidateRequest)
            -> (key: String, query: ParsedQuery, page: Int) {
            let cursor = candidateCursors[request.context] ?? request.page
            var query = request.query
            query.excluded = RecommendationTagRules.queryExclusions(
                query.excluded + exclusions + taste.notInto)
            return (request.context, query, cursor)
        }
        let a = prepared(first)
        var proposedB = prepared(second)
        if a.key == proposedB.key && a.page == proposedB.page {
            proposedB.page += 1
        }
        // Structured concurrent child tasks capture immutable query snapshots
        // rather than AppStore's mutable local, satisfying Swift 6 isolation.
        let b = proposedB
        let consecutive = a.key == b.key && b.page == a.page + 1
        let primaryQuery = a.query
        let primaryPageNumber = a.page
        let secondaryQuery = b.query
        let secondaryPageNumber = b.page
        let secondarySort = discoverySort
        let requestedGeneration = generation
        // Provider requests are independent: an archive cache miss can keep
        // fetching after its waiter is cancelled. A structured task group
        // *still waits for that child* before returning, defeating its grace
        // deadline. Use an async completion stream so the first usable page
        // can paint while a late archive request warms the provider cache.
        enum CandidateBatch: Sendable {
            case first(PostPage?)
            case second(PostPage?)
            case graceExpired
        }
        let client = api
        let fetchStarted = Date()
        let (batches, emitter) = AsyncStream.makeStream(
            of: CandidateBatch.self, bufferingPolicy: .bufferingNewest(4))
        let primaryFlight = Task(priority: .userInitiated) {
            let response = try? await client.posts(provider: provider, query: primaryQuery,
                                                   page: primaryPageNumber, sort: sort, immersive: mediaOnly)
            emitter.yield(.first(response))
        }
        // Immersive's second lane supplies the next distinct clip. Scheduling
        // it as background utility work often loses the grace race while
        // 100 duplicate fixture/source rows parse on the primary lane.
        let secondaryFlight = Task(priority: (mediaOnly || consecutive) ? .userInitiated : .utility) {
            let response = try? await client.posts(provider: provider, query: secondaryQuery,
                                                   page: secondaryPageNumber, sort: secondarySort, immersive: mediaOnly)
            emitter.yield(.second(response))
        }
        let (firstPage, secondPage) = await withTaskCancellationHandler {
            var primary: PostPage?
            var secondary: PostPage?
            var completed = 0
            var deadline: Task<Void, Never>?
            for await result in batches {
                switch result {
                case .first(let page): primary = page; completed += 1
                case .second(let page): secondary = page; completed += 1
                case .graceExpired: break
                }
                if completed == 2 { break }
                if case .graceExpired = result { break }
                let available = (primary?.items.count ?? 0) + (secondary?.items.count ?? 0)
                let usable = ((primary?.items ?? []) + (secondary?.items ?? [])).filter { !mediaOnly || $0.isImmersiveMedia }
                let unique = Set(usable.map(\.stableID)).count
                // The old unconditional 120 ms deadline discarded the broad
                // lane on almost every focused response. Give it a bounded
                // chance to contribute, especially for sparse pages, without
                // blocking first paint on an indefinitely slow provider.
                // Shared cursor pages must finish together (within normal
                // request timeouts). The host rate gate alone can exceed the
                // fast grace interval, even when both responses are healthy.
                if !consecutive && available > 0 && deadline == nil {
                    // Huge archive/booru pages can consist of repeated IDs.
                    // Their raw row count is not a useful measure of whether
                    // the first response contains enough to scroll through.
                    let grace = CandidatePoolMix.graceMilliseconds(unique: unique, immersive: mediaOnly)
                    deadline = Task {
                        do { try await Task.sleep(for: .milliseconds(grace)) } catch { return }
                        emitter.yield(.graceExpired)
                    }
                }
            }
            deadline?.cancel()
            emitter.finish()
            // Cancellation of an archive waiter does not kill its existing
            // cache-fill task. For other providers stop unused network work.
            if provider != .coomer && provider != .kemono {
                if primary == nil { primaryFlight.cancel() }
                if secondary == nil { secondaryFlight.cancel() }
            }
            return (primary, secondary)
        } onCancel: {
            emitter.finish()
            primaryFlight.cancel()
            secondaryFlight.cancel()
        }
        FeedPerformance.emit("candidate_fetch", started: fetchStarted,
                             count: (firstPage?.items.count ?? 0) + (secondPage?.items.count ?? 0))
        try Task.checkCancellation()
        guard firstPage != nil || secondPage != nil else {
            // Preserve meaningful HTTP/auth errors from the normal pathway.
            return try await fetchCandidates(provider: provider, parsed: parsed,
                context: context, page: page, sort: sort, mediaOnly: mediaOnly)
        }
        if generation == requestedGeneration {
            if consecutive {
                let next = CandidatePoolMix.consecutiveNextPage(first: a.page,
                    firstReceived: firstPage != nil, secondReceived: secondPage != nil)
                if next > a.page {
                    candidateCursors[a.key] = next
                    await recommendations.advanceCandidatePage(context: a.key, nextPage: next)
                }
            } else {
                if firstPage != nil {
                    candidateCursors[a.key] = a.page + 1
                    await recommendations.advanceCandidatePage(context: a.key, nextPage: a.page + 1)
                }
                if secondPage != nil {
                    candidateCursors[b.key] = b.page + 1
                    await recommendations.advanceCandidatePage(context: b.key, nextPage: b.page + 1)
                }
            }
        }
        let combined = PostPage(
            items: CandidatePoolMix.interleave(firstPage?.items ?? [], secondPage?.items ?? []),
            hasMore: consecutive
                ? CandidatePoolMix.consecutiveHasMore(first: firstPage, second: secondPage)
                : (firstPage == nil || secondPage == nil || firstPage?.hasMore == true || secondPage?.hasMore == true))
        if provider == .eporner, parsed.included.isEmpty, combined.items.isEmpty,
           a.page > 1 || b.page > 1, generation == requestedGeneration {
            // A persisted recommendation cursor can run past Eporner's
            // changing total_pages. Recover from its first public browse page
            // instead of leaving Home blank forever after repeated refreshes.
            let broadKey = context + "|query:"
            let broadQuery = ParsedQuery(included: [], excluded: RecommendationTagRules.queryExclusions(
                exclusions + taste.notInto))
            if let recovered = try? await client.posts(provider: .eporner,
                    query: broadQuery, page: 1, sort: sort, immersive: mediaOnly),
               !recovered.items.isEmpty, generation == requestedGeneration, !Task.isCancelled {
                candidateCursors[broadKey] = 2
                await recommendations.advanceCandidatePage(context: broadKey, nextPage: 2)
                return (recovered, RecommendationEngine.CandidateRequest(
                    context: broadKey, query: broadQuery, page: 1, focused: false))
            }
        }
        let used = firstPage != nil ? first : second
        let usedPage = firstPage != nil ? a.page : b.page
        return (combined, RecommendationEngine.CandidateRequest(
            context: used.context, query: used.query, page: usedPage, focused: used.focused))
    }

    private func fetchCandidates(provider: Provider, parsed: ParsedQuery, context: String?, page: Int, sort: String, mediaOnly: Bool, forceBroad: Bool = false) async throws -> (page: PostPage, request: RecommendationEngine.CandidateRequest?) {
        var acquisition = context == nil || forceBroad ? nil : plannedAcquisition
        plannedAcquisition = nil
        // Source-of-candidates needs interests immediately, not only after idle.
        if let context, acquisition == nil, !forceBroad {
            acquisition = await recommendations.candidateRequest(context: context, provider: provider,
                taste: tasteChoice(for: provider), excluded: exclusions + parsed.excluded)
        }
        if let context {
            let key = acquisition?.context ?? context + "|query:"
            acquisition = RecommendationEngine.CandidateRequest(context: key, query: acquisition?.query ?? parsed,
                page: candidateCursors[key] ?? acquisition?.page ?? page, focused: acquisition?.focused ?? false)
        }
        let requestGeneration = generation
        var query = acquisition?.query ?? parsed
        query.excluded = RecommendationTagRules.queryExclusions(query.excluded + exclusions + tasteChoice(for: provider).notInto)
        do {
            let result = try await api.posts(provider: provider, query: query, page: acquisition?.page ?? page, sort: sort, immersive: mediaOnly)
            try Task.checkCancellation()
            if generation == requestGeneration, let acquisition {
                // Exhausted queries must not silently rewind to page one.
                let next = acquisition.page + 1
                candidateCursors[acquisition.context] = next
                Task { await recommendations.advanceCandidatePage(context: acquisition.context, nextPage: next) }
            }
            return (result, acquisition)
        } catch {
            // A failed interest search must not remove a provider's working
            // public browse feed. Explicit user searches never broaden silently.
            if let failure = error as? APIError, case .providerStatus(_, let status) = failure, (400..<500).contains(status) { throw error }
            guard (error as? APIError)?.retryAfter == nil, let context, acquisition?.focused == true, !Task.isCancelled else { throw error }
            let key = context + "|query:"
            let broad = RecommendationEngine.CandidateRequest(context: key, query: ParsedQuery(included: [], excluded: query.excluded), page: candidateCursors[key] ?? page, focused: false)
            let result = try await api.posts(provider: provider, query: broad.query, page: broad.page, sort: sort, immersive: mediaOnly)
            try Task.checkCancellation()
            if generation == requestGeneration {
                let next = broad.page + 1
                candidateCursors[key] = next
                Task { await recommendations.advanceCandidatePage(context: key, nextPage: next) }
            }
            return (result, broad)
        }
    }

    func toggleFavorite(_ post: Post) {
        let event: RecommendationEvent
        let wasLiked = favorites[post.stableID] != nil
        // Update timestamps before @Published fires its background model sync.
        local.snapshot.favoriteMeta[post.stableID] = FavoriteMeta(liked: !wasLiked, updatedAt: timestamp())
        if wasLiked {
            favorites.removeValue(forKey: post.stableID)
            event = .unlike
        } else {
            favorites[post.stableID] = post
            event = .like
        }
        Task(priority: .utility) { await record(event, post: post) }
        persistLocal(); queueSync()
    }

    func less(_ post: Post) {
        // Immediate removal and feedback: no pixel inference on the feed path.
        feedExclusions.viewed(post)
        posts.removeAll { $0.stableID == post.stableID }
        Task(priority: .utility) { await record(.less, post: post) }
    }

    func download(_ post: Post) {
        downloads.download(post)
    }

    func recordImpression(_ post: Post) {
        if activeTab == 1 { protectedImmersiveIDs.insert(post.stableID) }
        guard !feedExclusions.hasViewed(post.stableID) else { return }
        feedExclusions.viewed(post)
        Task(priority: .utility) { await record(.impression, post: post) }
    }

    func notePreviewFingerprint(_ post: Post, hash: UInt64?) {
        if let hash { feedExclusions.registerFingerprint(post.stableID, hash: hash) }
    }
    func recordQuickSkip(_ post: Post) {
        guard feedSort == "recommended", favorites[post.stableID] == nil else { return }
        let key = post.stableID
        guard pendingSkipIntents.insert(key).inserted else { return }
        plannedAcquisition = nil
        Task(priority: .utility) { [weak self] in
            guard let self, pendingSkipIntents.contains(key) else { return }
            await recommendations.recordReversibleSkip(post)
            // Returning during an actor hop must win even if the skip task
            // happened to execute after the neutralization task.
            if !pendingSkipIntents.contains(key) {
                _ = await recommendations.neutralizeReversibleSkip(key)
            }
            scheduleRecommendationPersistence()
            // Use the new passive feedback for the unseen tail on this visit.
            // Preserve the visible cards and let the tail's generation guard
            // reject a stale republish after further scrolling.
            let token = generation
            tailRankTask?.cancel()
            tailRankTask = Task(priority: .utility) { [weak self] in
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                await self?.adaptRecommendationTail(token: token)
            }
        }
    }
    func neutralizeQuickSkip(_ post: Post) {
        let key = post.stableID
        pendingSkipIntents.remove(key)
        plannedAcquisition = nil
        Task(priority: .utility) { [weak self] in
            guard let self else { return }
            if await recommendations.neutralizeReversibleSkip(key) {
                scheduleRecommendationPersistence()
            }
        }
    }
    private func scheduleRecommendationPersistence() {
        persistenceTask?.cancel()
        persistenceTask = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            await self?.persistRecommendations()
        }
    }
    func recordReplay(_ post: Post) { Task { await record(.replay, post: post) } }
    func recordComplete(_ post: Post) { Task { await record(.complete, post: post) } }
    func recordWatch(_ post: Post, seconds: Double, completion: Double) { Task { await record(.watched(seconds: seconds, completion: completion), post: post) } }

    private var protectedHomePostIDs: Set<String> = []
    func protectVisibleHomePosts(_ keys: Set<String>) {
        guard activeTab == 0 else { return }
        guard keys != protectedHomePostIDs else { return }
        protectedHomePostIDs = keys
    }

    private var tailRankTask: Task<Void, Never>?
    private var immersivePlaybackID: String?
    private var protectedImmersiveIDs: Set<String> = []
    func protectImmersivePost(_ key: String?) {
        guard activeTab == 1 else { return }
        guard immersivePlaybackID != key else { return }
        immersivePlaybackID = key
        if let key { protectedImmersiveIDs.insert(key) }
        let token = generation
        tailRankTask?.cancel()
        // Do not sort and republish the full tail on every paging frame.
        // Wait for the active page to settle, then rerank only unseen content.
        tailRankTask = Task(priority: .utility) {
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            guard !Task.isCancelled else { return }
            await adaptRecommendationTail(token: token)
        }
    }
    func adaptRecommendationTail(token: UUID) async {
        let tab = activeTab
        guard tab == 0 || tab == 1, feedSort == "recommended",
              Date().timeIntervalSince(lastFeedMotion) >= 0.45 else { return }
        let source = posts
        let originalInlinePlaybackID = inlinePlaybackID
        // Images have no inline AVPlayer. Use the last visible Home card as
        // the protected anchor so feedback can adapt unseen posts there too.
        let active: String?
        if tab == 1 { active = immersivePlaybackID }
        else {
            active = inlinePlaybackID ?? source.last(where: {
                protectedHomePostIDs.contains($0.stableID)
            })?.stableID
        }
        guard let active, let activeIndex = source.firstIndex(where: {
            $0.stableID == active
        }) else { return }
        let protected = (tab == 1 ? protectedImmersiveIDs : protectedHomePostIDs).union([active])
        let prefixCount = max(activeIndex, source.lastIndex(where: { protected.contains($0.stableID) }) ?? activeIndex) + 1
        let prefix = Array(source.prefix(prefixCount))
        // Normal Home feeds still dedupe cached visual matches. Only an
        // ordinary Immersive feed must preserve its next playable clip: a
        // background duplicate pass could otherwise leave a one-item pager.
        // The ranker continues honoring explicit dislikes in both cases.
        let unseen = Array(source.dropFirst(prefixCount))
        let tail = tab == 1 && candidateContext == nil ? unseen
            : feedExclusions.filter(unseen, favorites: Array(favorites.values), existing: prefix,
                                    recommended: candidateContext != nil, favoriteIDs: favoriteExclusionIDs)
        let ranked = await recommendations.rank(tail, taste: tasteChoice(for: selectedProvider),
            recent: prefix, visualScores: visualScores, strict: candidateContext != nil)
        let stillProtected = tab == 1 ? protectedImmersiveIDs : protectedHomePostIDs
        guard !Task.isCancelled, generation == token, activeTab == tab, feedSort == "recommended",
              posts.map(\.stableID) == source.map(\.stableID),
              (tab == 1 ? immersivePlaybackID == active : inlinePlaybackID == originalInlinePlaybackID),
              stillProtected.isSubset(of: Set(prefix.map(\.stableID))) else { return }
        if ranked.map(\.stableID) != Array(source.dropFirst(prefixCount)).map(\.stableID) { posts = prefix + ranked }
    }

    func resetRecommendations() async {
        cancelManualVisualRefresh()
        stopActiveLearning()
        idleTask?.cancel(); feedExclusions.restore([]); visualScores = [:]; candidateCursors = [:]
        await visual.reset()
        await recommendations.reset()
        await persistRecommendations()
        resetStatus = "Learned history cleared on this device."
        await refresh()
    }

    func applySyncSnapshot(_ snapshot: QuicktickSyncSnapshot) async throws {
            let merged = try currentSnapshot().merging(snapshot)
            let credentials = merged.rule34.credentials
            let session = merged.pornhub.auth.session
            try KeychainStore.set(credentials.remember ? credentials.userId : "", account: "rule34-user")
            try KeychainStore.set(credentials.remember ? credentials.apiKey : "", account: "rule34-key")
            try KeychainStore.set(session, account: "pornhub-session")
            try KeychainStore.set(merged.pornhub.auth.username, account: "pornhub-username")
            await api.setCredentials(ProviderCredentials(rule34User: credentials.userId, rule34Key: credentials.apiKey, pornhubSession: session))
            local.snapshot = merged
            favorites = local.snapshot.favorites; exclusions = local.snapshot.exclusions.tags
            tasteSetup = local.snapshot.preferences.value
            persistLocal()
    }

    func includeTag(_ tag: String) {
        let parsed = QueryParser.parse(queryText)
        let normal = selectedProvider == .rule34 ? tag : tag.replacingOccurrences(of: "_", with: " ")
        let included = (parsed.included + [normal]).uniqued()
        let excluded = parsed.excluded.filter { $0.caseInsensitiveCompare(normal) != .orderedSame }
        commitSearch(query: QueryParser.formatted(ParsedQuery(included: included, excluded: excluded)), sort: feedSort)
        // Updating queryText alone invalidated the feed and left an empty
        // screen saying "No more posts". Fetch immediately, keeping the
        // old cards visible until the replacement results are ready.
        Task { await refresh(immersive: activeTab == 1) }
    }

    func excludeTag(_ tag: String) {
        let parsed = QueryParser.parse(queryText)
        let normal = selectedProvider == .rule34 ? tag : tag.replacingOccurrences(of: "_", with: " ")
        let included = parsed.included.filter { $0.caseInsensitiveCompare(normal) != .orderedSame }
        let excluded = (parsed.excluded + [normal]).uniqued()
        commitSearch(query: QueryParser.formatted(ParsedQuery(included: included, excluded: excluded)), sort: feedSort)
        Task { await refresh(immersive: activeTab == 1) }
    }

    func tasteChoice(for provider: Provider) -> TasteChoice {
        tasteSetup.sources[provider.rawValue] ?? TasteChoice()
    }

    func exportRecommendationProfile() async throws -> RecommendationTransfer {
        try RecommendationTransfer(preferences: tasteSetup, exclusions: exclusions,
            state: await recommendations.snapshot(), semanticProfiles: await recommendations.semantic.transferableProfiles()).validated()
    }

    func previewRecommendationImport(_ url: URL) async {
        do { pendingProfileImport = try await RecommendationTransferReader().read(url) }
        catch { profileTransferError = "Could not open recommendation profile: \(error.localizedDescription)" }
    }

    func importRecommendationProfile(_ document: RecommendationTransfer) async {
        do {
            guard bootstrapped else { throw APIError.server("Wait for the current profile to finish loading, then try again.") }
            let valid = try document.validated()
            invalidateFeed()
            var state = RecommendationState(); state.profiles = valid.profiles
            await recommendations.load(state)
            await recommendations.semantic.replaceProfiles(valid.semanticProfiles)
            tasteSetup = valid.preferences; exclusions = valid.exclusions
            local.snapshot.preferences.updatedAt = timestamp(); local.snapshot.exclusions.updatedAt = timestamp()
            persistLocal(); await persistRecommendations()
            pendingProfileImport = nil
            // Local transfer does not enable website Sync or upload a profile.
            await refresh(immersive: activeTab == 1)
        } catch { profileTransferError = error.localizedDescription }
    }

    private func record(_ event: RecommendationEvent, post: Post) async {
        let envelope = FeedbackEnvelope(post: post, event: event)
        plannedAcquisition = nil
        await visual.stage(envelope, queueAnalysis: visualAnalysisEnabled)
        await applyFeedback(envelope)
        if candidateContext != nil && feedSort == "recommended" {
            switch event {
            case .like, .unlike, .less, .download, .complete, .replay:
                let token = generation
                tailRankTask?.cancel()
                tailRankTask = Task(priority: .utility) { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                    guard let self, !Task.isCancelled else { return }
                    await self.adaptRecommendationTail(token: token)
                }
            case .impression, .quickSkip, .watched: break
            }
        }
        // A queued acquisition must not keep using the previous preference state.
        plannedAcquisition = nil
        persistenceTask?.cancel()
        persistenceTask = Task(priority: .utility) { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            await self?.persistRecommendations()
        }
        scheduleIdleIntelligence()
    }
    private func recordSearch(provider: Provider, query: String) async {
        guard !query.isEmpty else { return }
        let post = Post(key: "search", id: "search", provider: provider.rawValue, tags: QueryParser.parse(query).included)
        let envelope = FeedbackEnvelope(post: post, event: .download, query: query)
        await visual.stage(envelope, queueAnalysis: false)
        await applyFeedback(envelope); plannedAcquisition = nil; startActiveLearning()
    }
    private func applyFeedback(_ envelope: FeedbackEnvelope) async {
        if let query = envelope.query, let provider = envelope.post.providerKey {
            await recommendations.recordSearch(provider: provider, query: query, eventID: envelope.id)
        } else { await recommendations.record(envelope.event, post: envelope.post, eventID: envelope.id) }
        if await recommendationPersistence.save(await recommendationState()) { await visual.acknowledge(envelope.id) }
    }
    private func stopActiveLearning() {
        activeLearningID = UUID(); activeLearningTask?.cancel(); activeLearningTask = nil
    }
    private func startActiveLearning() {
        guard bootstrapped, activeLearningTask == nil, isForeground, !isManualVisualScanRunning, semanticPreparationID == nil else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-testing") && !ProcessInfo.processInfo.arguments.contains("--ui-testing-active-learning") { return }
        #endif
        let id = UUID(); activeLearningID = id
        activeLearningTask = Task(priority: .background) { [weak self] in
            guard let self else { return }
            defer { if activeLearningID == id { activeLearningTask = nil } }
            await recommendations.configureTaxonomy(await visual.metadataTaxonomy())
            // Replaying a saved event is idempotent even if termination happened
            // between saving the engine ledger and acknowledging its outbox.
            for envelope in await visual.pendingFeedback() {
                guard !Task.isCancelled else { return }; await applyFeedback(envelope)
            }
            UIDevice.current.isBatteryMonitoringEnabled = true
            while !Task.isCancelled, isForeground, activeLearningID == id {
                let battery = UIDevice.current.batteryLevel
                let allowed = visualAnalysisEnabled && !isManualVisualScanRunning && !isLoading && memoryCooldown <= .now
                    // Even cached decoding competes with AVKit and gesture
                    // rendering. Resume taste work only after scrolling rests.
                    && Date().timeIntervalSince(lastFeedMotion) >= 1.5
                    && (battery < 0 || battery >= 0.15) && !ProcessInfo.processInfo.isLowPowerModeEnabled
                    && ProcessInfo.processInfo.thermalState.rawValue < 2
                if allowed {
                    let heavy = players.activeKey == nil && inlinePlaybackID == nil && activeTab != 1
                        && fullScreenPlaybackID == nil && Date().timeIntervalSince(lastFeedMotion) >= 1.5
                    let token = generation
                    if await visual.processNext(heavy: heavy, resolver: resolver), !Task.isCancelled {
                        let scores = await visual.scores(Array(posts.prefix(512)))
                        let fingerprints = await visual.fingerprints()
                        guard !Task.isCancelled else { return }
                        if token == generation { visualScores = scores; feedExclusions.setFingerprints(fingerprints) }
                        // Existing visibility/scroll guards protect every displayed card.
                        await adaptRecommendationTail(token: token)
                    }
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    func noteFeedMotion() {
        // Never tear down/restart model tasks on every scrolling frame.
        // Ongoing workers check lastFeedMotion and defer expensive inference.
        lastFeedMotion = .now
        idleTask?.cancel()
        if visualScanStatus != nil, visualScanStatus != "Visual update paused while scrolling" { visualScanStatus = "Visual update paused while scrolling" }
        guard motionTask == nil else { return }
        motionTask = Task(priority: .background) { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self else { return }
                if Date().timeIntervalSince(lastFeedMotion) >= 1.5 {
                    motionTask = nil
                    scheduleIdleIntelligence()
                    return
                }
            }
        }
    }
    private var semanticPreparationID: UUID?
    private func scheduleIdleIntelligence() {
        startActiveLearning()
        idleTask?.cancel()
        guard !isManualVisualScanRunning else { return }
        idleTask = Task(priority: .background) { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard let self else { return }
            let token = generation
            defer { if generation == token, !Task.isCancelled { visualScanStatus = nil } }
            guard Date().timeIntervalSince(lastFeedMotion) >= 1.5 else { return }
            if let context = candidateContext {
                let request = await recommendations.candidateRequest(context: context, provider: selectedProvider,
                    taste: tasteChoice(for: selectedProvider), excluded: exclusions + QueryParser.parse(queryText).excluded)
                guard !Task.isCancelled, generation == token else { return }
                plannedAcquisition = request
                visualDiscoveryRound += 1
                let queries = await visual.discoveryQueries(provider: selectedProvider)
                let blocked = Set((exclusions + QueryParser.parse(queryText).excluded
                    + tasteChoice(for: selectedProvider).notInto).map(RecommendationTagRules.canonical))
                if let terms = VisualDiscoveryPolicy.query(round: visualDiscoveryRound,
                                                          queries: queries, excluded: blocked) {
                    let key = context + "|query:" + terms.joined(separator: " ")
                    plannedAcquisition = RecommendationEngine.CandidateRequest(context: key,
                        query: ParsedQuery(included: terms, excluded: request.query.excluded), page: candidateCursors[key] ?? 1, focused: true)
                }
            }
            visualScores = await visual.scores(posts)
            guard !Task.isCancelled, generation == token else { return }
            await adaptRecommendationTail(token: token)
            await visual.reconcileFavorites(Array(favorites.values))
            // Queue a bounded batch and return rather than parking a worker
            // for minutes while the user scrolls, plays clips or uses Low Power
            // Mode. The background worker processes queued previews when safe.
            if visualAnalysisEnabled {
                let idle = VisualAnalysisService.resourcesAllowAnalysis(
                    lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                    thermal: ProcessInfo.processInfo.thermalState.rawValue,
                    playback: players.activeKey != nil || inlinePlaybackID != nil
                        || activeTab == 1 || fullScreenPlaybackID != nil || !isForeground,
                    loading: isLoading)
                if idle {
                    // Haven recommendations need visual evidence from poster
                    // images even when the corresponding video was not opened.
                    // Enqueue only; all network/model work remains idle-only.
                    let visualBatch = [.rule34, .redgifs, .hhaven].contains(selectedProvider) ? 12 : 4
                    for post in posts.prefix(visualBatch) {
                        guard !Task.isCancelled, generation == token else { return }
                        _ = await visual.enqueue(post, priority: 1)
                    }
                    let history = await visual.historicalQueue(Array(favorites.values))
                    var queued = 0
                    for post in history.prefix(24) {
                        guard !Task.isCancelled, generation == token else { return }
                        if !(await visual.enqueue(post, priority: 3)) { break }
                        queued += 1
                    }
                    if queued > 0 {
                        visualScanStatus = "Queued \(queued) favorites for visual analysis"
                    }
                } else {
                    visualScanStatus = "Visual analysis paused until the device is idle"
                }
            }
            guard !Task.isCancelled, generation == token else { return }
            feedExclusions.setFingerprints(await visual.fingerprints())
            visualScores = await visual.scores(posts)
            // Prepare future candidate acquisition in the background. The feed never waits for it.
            if plannedAcquisition == nil, let context = candidateContext {
                let provider = selectedProvider
                let request = await recommendations.candidateRequest(context: context, provider: provider,
                    taste: tasteChoice(for: provider), excluded: exclusions + QueryParser.parse(queryText).excluded)
                guard !Task.isCancelled, generation == token, !isLoading else { return }
                plannedAcquisition = request
            }
            guard players.activeKey == nil, isForeground, !isLoading else { return }
            let battery = UIDevice.current.batteryLevel
            guard battery < 0 || battery >= 0.15 else { return }
            let preparation = UUID(); semanticPreparationID = preparation
            stopActiveLearning()
            defer {
                if semanticPreparationID == preparation { semanticPreparationID = nil; startActiveLearning() }
            }
            await visual.waitForWorker()
            guard !Task.isCancelled, generation == token, !isManualVisualScanRunning else { return }
            await visual.releaseModels()
            await recommendations.prepareSemantic(Array(posts.prefix(8)), taste: tasteChoice(for: selectedProvider))
            await recommendations.releaseSemanticModel()
            guard !Task.isCancelled, generation == token else { return }
            await persistRecommendations()
            await adaptRecommendationTail(token: token)
        }
    }

    /// Explicit user action, independent of the automatic idle-learning toggle.
    /// Existing scans are reused; like ledgers are never reset or counted twice.
    func startManualVisualRefresh(includeRecentPosts: Bool = false) {
        guard !isManualVisualScanRunning else { return }
        idleTask?.cancel(); stopActiveLearning()
        let id = UUID(); manualVisualID = id
        manualVisualProgress = VisualRefreshProgress(completed: 0, total: 0, status: "Checking for new posts…", running: true)
        // An explicit scan must not wait forever for the very feed/player
        // state it was supposed to pause. The automatic worker still uses
        // the strict idle-only resource policy.
        inlinePlaybackID = nil
        fullScreenPlaybackID = nil
        players.pauseAll()
        manualVisualTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer { if manualVisualID == id { manualVisualTask = nil } }
            // Drain a cancelled text prediction before starting a visual pass.
            await recommendations.releaseSemanticModel()
            await visual.waitForWorker()
            let favoritesSnapshot = Array(favorites.values)
            let favoriteIDs = Set(favoritesSnapshot.map(\.stableID))
            // A full refresh also inspects a bounded set of freshly fetched
            // posts. Unliked posts are analyzed for relevance, never recorded
            // as likes or used to train the user's favorite profile.
            let recent = includeRecentPosts ? Array(posts.prefix(12).filter { !favoriteIDs.contains($0.stableID) }) : []
            let candidates = favoritesSnapshot + recent
            let history = await visual.historicalQueue(candidates)
            guard !Task.isCancelled, manualVisualID == id else { return }
            manualVisualProgress = VisualRefreshProgress(completed: 0, total: history.count,
                status: includeRecentPosts ? "Scanning new posts and favorites…" : "Scanning favorites…", running: true)
            var checked = 0
            var lastProgress = Date.distantPast
            for post in history {
                guard !Task.isCancelled, manualVisualID == id else { return }
                if ProcessInfo.processInfo.isLowPowerModeEnabled || ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
                    manualVisualProgress = VisualRefreshProgress(completed: checked, total: history.count,
                        status: ProcessInfo.processInfo.isLowPowerModeEnabled
                            ? "Turn off Low Power Mode, then tap Update visual taste again"
                            : "Device is too warm. Retry when it cools down", running: false)
                    return
                }
                while !isForeground {
                    let paused = VisualRefreshProgress(completed: checked, total: history.count,
                        status: "Return to QuickTick to continue scanning", running: true)
                    if manualVisualProgress != paused { manualVisualProgress = paused }
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    guard !Task.isCancelled, manualVisualID == id else { return }
                }
                // A feed request finishing in the background does not consume
                // visual inference resources, and must not deadlock this user
                // initiated operation. The player was paused above.
                if favoriteIDs.contains(post.stableID) {
                    await visual.analyzeFavorite(post, useVision: true, resolver: resolver)
                } else {
                    // Only an explicit, user-initiated full refresh fetches
                    // these small previews. The passive feed stays network-
                    // and model-free while the user scrolls.
                    for imageURL in post.previewImageURLs.prefix(2) {
                        guard !Task.isCancelled else { return }
                        if (try? await MediaImagePipeline.shared.image(raw: imageURL, pixels: 512)) != nil { break }
                    }
                    await visual.analyzeCachedPost(post, useVision: true)
                }
                guard !Task.isCancelled, manualVisualID == id else { return }
                checked += 1
                if Date().timeIntervalSince(lastProgress) >= 0.2 || checked == history.count {
                    manualVisualProgress = VisualRefreshProgress(completed: checked, total: history.count,
                        status: "Scanning posts & favorites · \(checked)/\(history.count)", running: true)
                    lastProgress = .now
                }
                await Task.yield()
            }
            guard !Task.isCancelled, manualVisualID == id else { return }
            let fingerprints = await visual.fingerprints()
            let scores = await visual.scores(posts)
            guard !Task.isCancelled, manualVisualID == id else { return }
            feedExclusions.setFingerprints(fingerprints); visualScores = scores
            await adaptRecommendationTail(token: feedRevision)
            guard !Task.isCancelled, manualVisualID == id else { return }
            let remaining = await visual.historicalQueue(candidates)
            manualVisualProgress = VisualRefreshProgress(completed: checked, total: history.count,
                status: history.isEmpty ? "All selected previews already analyzed" :
                    (remaining.isEmpty ? "Visual taste updated: \(checked) posts checked" :
                    "Checked \(checked) posts; \(remaining.count) previews unavailable or pending retry"),
                running: false)
            visualScanStatus = nil
            scheduleIdleIntelligence()
        }
    }
    func cancelManualVisualRefresh() {
        unifiedRecommendationRefreshID = UUID()
        unifiedRecommendationRefreshTask?.cancel()
        unifiedRecommendationRefreshTask = nil
        isUnifiedRecommendationRefreshRunning = false
        guard isManualVisualScanRunning else { return }
        manualVisualID = UUID(); manualVisualTask?.cancel(); manualVisualTask = nil
        if var progress = manualVisualProgress {
            progress.running = false; progress.status = "Update stopped · \(progress.completed)/\(progress.total) checked"
            manualVisualProgress = progress
        }
    }

    func restoreRecommendationState(_ state: RecommendationState) async {
        let migrated = state.upgradedForCurrentRanking()
        await recommendations.load(migrated)
        feedExclusions.restore(migrated.profiles.values.flatMap(\.recentSeen))
        candidateCursors = migrated.candidatePages
    }
    func recommendationState() async -> RecommendationState {
        var state = await recommendations.snapshot()
        // Candidate round counters are owned by the ranking actor. Replacing
        // them with AppStore's query cursors previously reset the rotation on
        // every persistence cycle and repeatedly reacquired the same page.
        state.candidatePages.merge(candidateCursors) { _, latestCursor in latestCursor }
        return state
    }
    private func persistRecommendations() async {
        await recommendationPersistence.save(await recommendationState())
        let provider = selectedProvider; let token = generation
        let interests = await recommendations.positiveTerms(provider: provider, taste: tasteChoice(for: provider))
        if generation == token, selectedProvider == provider, learnedInterests != interests { learnedInterests = interests }
    }

    func setTaste(into: [String], notInto: [String], characterTags: [String: [String]]? = nil,
                  artists: [String]? = nil) {
        let negative = TasteChoice.normalized(notInto)
        let positive = TasteChoice.normalized(into).filter { !negative.contains($0) }
        let existing = tasteChoice(for: selectedProvider).characterTags
        let contextual = characterTags ?? existing
        let artistChoices = TasteChoice.normalized(artists ?? tasteChoice(for: selectedProvider).artists)
            .map(TasteConcepts.canonical).filter { !$0.isEmpty }
        let sanitized = contextual.filter { positive.contains(RecommendationTagRules.canonical($0.key)) }
            .mapValues { TasteChoice.normalized($0).filter { !negative.contains($0) } }
        tasteSetup.sources[selectedProvider.rawValue] = TasteChoice(
            done: true, into: positive, notInto: negative, characterTags: sanitized, artists: artistChoices)
        local.snapshot.preferences.updatedAt = timestamp()
        persistLocal(); queueSync(); Task { await refresh() }
    }

    func preferArtist(_ artist: String, from post: Post) {
        let name = TasteConcepts.canonical(artist)
        let explicitCredit = ArtistAttribution.credited(in: post).contains(name)
        // The tags sheet recognizes artists using the offline typed Rule34
        // taxonomy. Accept an exact tag from that post even when the actor's
        // taxonomy has not yet been loaded in this synchronous store method.
        let exactProviderTag = post.tags.contains {
            let term = TasteConcepts.canonical($0)
            return term == name || term == "artist:" + name
        }
        guard let provider = post.providerKey, explicitCredit || exactProviderTag else { return }
        var choice = tasteChoice(for: provider)
        choice.artists = TasteChoice.normalized(choice.artists + [name])
        choice.done = true
        tasteSetup.sources[provider.rawValue] = choice
        local.snapshot.preferences.updatedAt = timestamp()
        persistLocal(); queueSync()
        if selectedProvider == provider { Task { await refresh(immersive: activeTab == 1) } }
    }

    func setExclusions(_ tags: [String]) {
        exclusions = tags; local.snapshot.exclusions.updatedAt = timestamp()
        let banned = tags + QueryParser.parse(queryText).excluded + tasteChoice(for: selectedProvider).notInto
        let rejected = posts.filter { RecommendationTagRules.rejects($0, exclusions: banned) }
        if !rejected.isEmpty {
            let ids = Set(rejected.map(\.stableID))
            if let active = players.activeKey, ids.contains(active) { players.pauseAll() }
            if let active = inlinePlaybackID, ids.contains(active) { inlinePlaybackID = nil }
            posts.removeAll { ids.contains($0.stableID) }
        }
        persistLocal(); queueSync()
    }

    /// One user action refreshes the newest discovery candidates and then
    /// reconciles/scans the saved visual profile. Do not launch overlapping
    /// feed requests or Core ML scans after repeated button taps.
    func refreshRecommendationsAndProfile() {
        guard !isUnifiedRecommendationRefreshRunning, !isManualVisualScanRunning else { return }
        let id = UUID(); unifiedRecommendationRefreshID = id
        isUnifiedRecommendationRefreshRunning = true
        unifiedRecommendationRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if unifiedRecommendationRefreshID == id {
                    isUnifiedRecommendationRefreshRunning = false
                    unifiedRecommendationRefreshTask = nil
                }
            }
            await rebuildRecommended()
            guard !Task.isCancelled, unifiedRecommendationRefreshID == id else { return }
            recommendationRescanStatus = "Latest posts refreshed. Updating visual profile…"
            startManualVisualRefresh(includeRecentPosts: true)
        }
    }

    func rebuildRecommended() async {
        recommendationRescanStatus = "Refreshing candidate pool…"
        await recommendations.rebuildCandidateAcquisition()
        guard !Task.isCancelled else { return }
        candidateCursors = [:]
        plannedAcquisition = nil
        savedFeeds.removeAll()
        await visual.reconcileFavorites(Array(favorites.values))
        guard !Task.isCancelled else { return }
        await persistRecommendations()
        guard !Task.isCancelled else { return }
        await refresh(immersive: activeTab == 1)
        guard !Task.isCancelled else { return }
        if visualAnalysisEnabled { scheduleIdleIntelligence() }
        recommendationRescanStatus = lastError == nil
            ? "Rebuilt using your saved likes, dislikes and exclusions."
            : "Your preferences were preserved. Refresh will resume when the source is available."
    }

    func resumePosition(_ key: String) -> Double? { local.resumePositions[key] }
    func saveResume(_ key: String, seconds: Double) {
        guard seconds.isFinite, seconds >= 0 else { return }
        local.resumePositions[key] = seconds; persistLocal()
    }

    var rememberedProviderAccess: Bool { local.snapshot.rule34.credentials.remember }
    var syncedPornhubUsername: String { local.snapshot.pornhub.auth.username }

    func saveCredentials(user: String, key: String, session: String, remember: Bool, username: String? = nil, touch: Bool = true) async {
        do {
            try KeychainStore.set(remember ? user : "", account: "rule34-user")
            try KeychainStore.set(remember ? key : "", account: "rule34-key")
            try KeychainStore.set(session, account: "pornhub-session")
            await api.setCredentials(ProviderCredentials(rule34User: user, rule34Key: key, pornhubSession: session))
            local.snapshot.rule34.credentials = Rule34Credentials(userId: user, apiKey: key, remember: remember)
            if let username { try KeychainStore.set(username, account: "pornhub-username"); local.snapshot.pornhub.auth.username = username }
            local.snapshot.pornhub.auth.session = session
            if touch { local.snapshot.rule34.updatedAt = timestamp(); local.snapshot.pornhub.updatedAt = timestamp() }
            persistLocal()
            if touch, !syncID.isEmpty { queueSync() }
        } catch { lastError = error.localizedDescription }
    }

    func syncNow() async throws {
        guard cloudSyncEnabled else { throw APIError.server("Website Sync is off.") }
        if let flight = syncFlight { try await flight.value; return }
        guard !isSyncing else { throw APIError.server("Sync is already running. Please wait.") }
        let identity = syncID
        _ = try QuicktickSyncCrypto.parse(identity)
        isSyncing = true; syncFailed = false; syncStatus = "SyncingÃƒÆ’Ã†â€™Ãƒâ€šÃ‚Â¢ÃƒÆ’Ã‚Â¢ÃƒÂ¢Ã¢â€šÂ¬Ã…Â¡Ãƒâ€šÃ‚Â¬ÃƒÆ’Ã¢â‚¬Å¡Ãƒâ€šÃ‚Â¦"
        let flight = Task { @MainActor in
            let (remote, _) = try await self.sync.pull(syncID: identity)
            try Task.checkCancellation()
            guard self.cloudSyncEnabled, self.syncID == identity else { throw CancellationError() }
            if let remote { try await self.applySyncSnapshot(remote) }
            let revision = self.syncRevision
            try await self.sync.push(syncID: identity, snapshot: self.currentSnapshot())
            self.syncStatus = "Synced. Favorites, access settings and interests are up to date."
            self.lastSyncAttempt = .now
            if self.syncRevision != revision { self.queueSync() }
        }
        syncFlight = flight
        defer { syncFlight = nil; isSyncing = false }
        do { try await flight.value }
        catch { syncFailed = true; syncStatus = error.localizedDescription; throw error }
    }

    private func timestamp() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }
    private func currentSnapshot() -> QuicktickSyncSnapshot {
        var snapshot = local.snapshot
        snapshot.updatedAt = timestamp(); snapshot.favorites = favorites.mapValues { post in
            var safe = post
            if URL(string: safe.mediaUrl)?.isFileURL == true { safe.mediaUrl = "" }
            if URL(string: safe.previewUrl)?.isFileURL == true { safe.previewUrl = "" }
            if URL(string: safe.thumbUrl)?.isFileURL == true { safe.thumbUrl = "" }
            return safe
        }
        snapshot.exclusions.tags = exclusions; snapshot.preferences.value = tasteSetup
        return snapshot
    }
    private func persistLocal() {
        guard !restoreFailed else { return }
        local.cloudSyncEnabled = cloudSyncEnabled
        local.snapshot = currentSnapshot(); local.immersionFraming = immersionFraming; local.muted = muted
        local.audioPreferenceVersion = 1
        // Credentials/session material belongs in Keychain, never in the ordinary state file.
        var disk = local
        disk.snapshot.rule34.credentials = Rule34Credentials()
        disk.snapshot.pornhub.auth = PornhubAuth()
        do { try localStorage.save(disk) } catch { lastError = error.localizedDescription }
    }
    private func queueSync() {
        syncRevision += 1
        guard cloudSyncEnabled, !syncID.isEmpty else { return }
        syncTask?.cancel()
        syncTask = Task {
            do { try await Task.sleep(for: .seconds(2)); try Task.checkCancellation(); try await syncNow() }
            catch is CancellationError {} catch { syncFailed = true; syncStatus = error.localizedDescription }
        }
    }
}

private extension Array where Element == String {
    func uniqued() -> [String] {
        var seen = Set<String>()
        return filter { seen.insert($0.lowercased()).inserted }
    }
}
