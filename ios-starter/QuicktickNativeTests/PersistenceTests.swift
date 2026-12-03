import XCTest
@testable import QuicktickNative

final class PersistenceTests: XCTestCase {
    @MainActor func testExportOnlyUsesExistingLocalFiles() throws {
        let local = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: local) }
        XCTAssertNil(DownloadExporter.localFileURL(local.absoluteString))
        XCTAssertNil(DownloadExporter.localFileURL("https://example.com/video.mp4"))
        try Data([0, 1, 2]).write(to: local)
        XCTAssertEqual(DownloadExporter.localFileURL(local.absoluteString), local)
    }

    func testLegacyHanimePosterIsNotAnOfflineVideo() throws {
        let poster = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: poster)
        defer { try? FileManager.default.removeItem(at: poster) }
        var record = DownloadRecord(key: "hanime:sample", provider: "Hanime", postID: "sample",
                                    title: "Sample", tags: [], thumbnailRemoteURL: "",
                                    localMediaPath: poster.path, kind: .file,
                                    state: .complete, progress: 1, createdAt: .now)
        record.mediaType = "video"
        XCTAssertNil(record.offlinePost)
        XCTAssertNil(record.exportURL)
    }

    func testHanimePackageRequiresCurrentOfflineValidationAndCannotExport() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".movpkg")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var record = DownloadRecord(key: "hanime:fixture", provider: "Hanime", postID: "fixture",
            title: "Fixture", tags: [], thumbnailRemoteURL: "", localMediaPath: directory.path,
            kind: .hlsPackage, state: .complete, progress: 1, createdAt: .now)
        record.offlineHLSVerified = true
        record.videoValidationVersion = DownloadRecord.standaloneVideoValidationVersion
        XCTAssertNil(record.offlinePost, "Old cache flags alone must not publish a Hanime package")
        XCTAssertNil(record.exportURL)
        record.offlineHLSValidationVersion = DownloadRecord.currentHLSValidationVersion
        XCTAssertEqual(record.offlinePost?.type, "video")
        XCTAssertNil(record.exportURL, "Native HLS is not a standalone export")
        record.offlineHLSVerified = false
        XCTAssertNil(record.offlinePost)
    }

    @MainActor func testEmptyHLSPackageFailsActualAssetVerification() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".movpkg")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let verified = await DownloadManager.verifiedOfflineHLS(directory)
        XCTAssertFalse(verified)
        let reason = await DownloadManager.offlineHLSFailure(directory, attempts: 1)
        XCTAssertEqual(reason, "The local package contains no saved media bytes.")
    }

    @MainActor func testStandaloneVideoVerifierUsesRealLocalClipAndRejectsDisguisedPoster() async throws {
        let posts = try await UITestMediaFactory.shared.posts(sort: "recommended")
        let clip = try XCTUnwrap(URL(string: posts[0].mediaUrl))
        let valid = await DownloadManager.verifyStandaloneVideo(clip)
        XCTAssertTrue(valid, "The checked-in H.264/AAC fixture must be independently playable")
        let fake = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: fake) }
        try Data([0xFF, 0xD8, 0xFF]).write(to: fake)
        let invalid = await DownloadManager.verifyStandaloneVideo(fake)
        XCTAssertFalse(invalid)
        let remote = URL(string: "https://example.invalid/movie.mp4")!
        let remoteValid = await DownloadManager.verifyStandaloneVideo(remote)
        XCTAssertFalse(remoteValid)
    }

    func testHanimeWebsiteDownloadLimitsImportsToFirstPartyVideoResponses() throws {
        func response(_ url: String, _ mime: String, status: Int = 200) throws -> HTTPURLResponse {
            try XCTUnwrap(HTTPURLResponse(url: try XCTUnwrap(URL(string: url)), statusCode: status,
                                         httpVersion: nil, headerFields: ["Content-Type": mime]))
        }
        let direct = try response("https://cdn.hanime.tv/episode.mp4", "video/mp4")
        XCTAssertEqual(HanimeWebsiteDownloadPolicy.extensionForVideo(response: direct, filename: "episode.mp4"), "mp4")
        let playlist = try response("https://hanime.tv/hls/episode.m3u8", "application/vnd.apple.mpegurl")
        XCTAssertNil(HanimeWebsiteDownloadPolicy.extensionForVideo(response: playlist, filename: "episode.mp4"))
        let denied = try response("https://cdn.hanime.tv/episode.mp4", "video/mp4", status: 403)
        XCTAssertNil(HanimeWebsiteDownloadPolicy.extensionForVideo(response: denied, filename: "episode.mp4"))
        let external = try response("https://cdn.hanime.tv.example.invalid/episode.mp4", "video/mp4")
        XCTAssertNil(HanimeWebsiteDownloadPolicy.extensionForVideo(response: external, filename: "episode.mp4"))
        XCTAssertFalse(HanimeWebsiteDownloadPolicy.permits(URL(string: "https://hanime.tv:8443/episode.mp4")))
        XCTAssertFalse(HanimeWebsiteDownloadPolicy.permits(URL(string: "http://hanime.tv/episode.mp4")))
    }

    @MainActor func testHanimeWebsiteImportRejectsNonVideoAndPersistsLocalClip() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fake = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer {
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: fake)
        }
        let manager = DownloadManager(resolver: MediaResolver(api: QuicktickAPIClient()), directory: directory)
        var post = Post(key: "hanime:sample", id: "sample", provider: "Hanime",
                        pageUrl: "https://hanime.tv/videos/hentai/sample", type: "video")
        post.caption = "Sample episode"
        try Data([0xFF, 0xD8, 0xFF]).write(to: fake)
        do {
            try await manager.importHanimeWebsiteVideo(fake, for: post)
            XCTFail("A renamed image must not be added to Downloads.")
        } catch { XCTAssertTrue(manager.records.isEmpty) }

        let posts = try await UITestMediaFactory.shared.posts(sort: "recommended")
        let clip = try XCTUnwrap(URL(string: posts[0].mediaUrl))
        try await manager.importHanimeWebsiteVideo(clip, for: post)
        let record = try XCTUnwrap(manager.records.first)
        XCTAssertEqual(record.state, .complete)
        XCTAssertEqual(record.title, "Sample episode")
        XCTAssertEqual(record.offlinePost?.stableID, post.stableID)
        XCTAssertNotEqual(record.localMediaPath, clip.path)
        XCTAssertNotNil(record.exportURL)
        let restored = DownloadManager(resolver: MediaResolver(api: QuicktickAPIClient()), directory: directory)
        XCTAssertEqual(restored.records.first?.offlinePost?.stableID, post.stableID)
    }

    func testLocalMediaDimensionsPersistIntoOfflinePost() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        try Data([0, 1, 2]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var record = DownloadRecord(key: "fixture:1", provider: "Fixture", postID: "1",
            title: "Fixture", tags: [], thumbnailRemoteURL: "", localMediaPath: file.path,
            kind: .file, state: .complete, progress: 1, createdAt: .now)
        record.mediaWidth = 720; record.mediaHeight = 1280; record.mediaType = "video"
        let restored = try JSONDecoder().decode(DownloadRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(restored.offlinePost?.width, 720)
        XCTAssertEqual(restored.offlinePost?.height, 1280)
    }

    func testReferenceSimilarityPrefersMatchingMetadata() {
        let references: [Set<String>] = [["alpha", "beta"], ["gamma", "delta"]]
        XCTAssertEqual(RecommendationEngine.referenceSimilarity(["alpha", "beta"], references: references), 1)
        XCTAssertEqual(RecommendationEngine.referenceSimilarity(["unrelated"], references: references), 0)
        XCTAssertGreaterThan(RecommendationEngine.referenceSimilarity(["alpha"], references: references),
                             RecommendationEngine.referenceSimilarity(["alpha", "other", "different"], references: references))
    }

    func testSeriesPosterNeverUsesRandomEpisodePreview() throws {
        var later = Post(key: "hanime:series-3", id: "series-3", provider: "Hanime",
                         thumbUrl: "https://example.invalid/preview.jpg", type: "video")
        later.episodePosterURL = "https://example.invalid/episode3.jpg"
        XCTAssertEqual(Post.hanimeShowPoster(in: [later]), "")
        var first = Post(key: "hanime:series-1", id: "series-1", provider: "Hanime", type: "video")
        first.episodePosterURL = "https://example.invalid/poster.jpg"
        XCTAssertEqual(Post.hanimeShowPoster(in: [later, first]), "https://example.invalid/poster.jpg")
        later.seriesPosterURL = "https://example.invalid/series.jpg"
        later.seriesTitle = "Series title"
        XCTAssertEqual(Post.hanimeShowPoster(in: [first, later]), "https://example.invalid/series.jpg")
        let decoded = try JSONDecoder().decode(Post.self, from: JSONEncoder().encode(later))
        XCTAssertEqual(decoded.seriesPosterURL, later.seriesPosterURL)
        XCTAssertEqual(decoded.hanimeShowTitle, "Series title")
        XCTAssertEqual(ShowsGridLayout(availableWidth: 390).columns, 2)
        XCTAssertGreaterThan(ShowsGridLayout(availableWidth: 390).cardWidth, 165)
    }

    func testHanimeEpisodeArtworkUsesTitlePosterNeverWidePreview() {
        let series = "https://example.invalid/series-title.jpg"
        let poster = "https://example.invalid/episode-title.jpg"
        let scene = "https://example.invalid/wide-scene.jpg"
        var episode = Post(key: "hanime:series-2", id: "series-2", provider: "Hanime",
                           mediaUrl: "https://example.invalid/play.m3u8", previewUrl: scene,
                           thumbUrl: scene, type: "video")
        episode.episodeCoverURL = scene
        episode.episodePosterURL = poster
        XCTAssertEqual(episode.hanimeEpisodeArtwork(showPoster: series), poster)
        episode.episodePosterURL = scene
        XCTAssertEqual(episode.hanimeEpisodeArtwork(showPoster: series), series)
        episode.episodePosterURL = episode.mediaUrl
        XCTAssertEqual(episode.hanimeEpisodeArtwork(showPoster: ""), "")
        episode.seriesPosterURL = scene
        XCTAssertEqual(Post.hanimeShowPoster(in: [episode]), "")
        XCTAssertEqual(episode.mediaUrl, "https://example.invalid/play.m3u8")
    }

    func testArtistPredictionUsesCanonicalCreatorIdentity() {
        let creators = [
            ArchiveCreator(name: "Example Artist", service: "fanbox", id: "AbC42", favorites: 1),
            ArchiveCreator(name: "Other Example Artist", service: "patreon", id: "99", favorites: 100)
        ]
        XCTAssertEqual(ArchiveCreator.suggestions(in: creators, query: "example_artist").first?.value, "creator:fanbox:AbC42")
        XCTAssertEqual(ArchiveCreator.suggestions(in: creators, query: "abc42").first?.value, "creator:fanbox:AbC42")
    }

    func testHanimeDownloadSeparatesVideoFilesFromPlaylistsAndPosters() throws {
        let post = Post(key: "hanime:fixture", id: "fixture", provider: "Hanime", type: "video")
        let mp4 = try DownloadSourcePolicy.validate(media: ResolvedMedia(
            mediaUrl: "https://hanime.tv/hls/episode.mp4?token=fixture", type: "hls"), for: post)
        XCTAssertFalse(mp4.isHLS)
        let playlist = try DownloadSourcePolicy.validate(media: ResolvedMedia(
            mediaUrl: "https://hanime.tv/hls/signed-episode?token=fixture", type: "hls"), for: post)
        XCTAssertTrue(playlist.isHLS)
        XCTAssertThrowsError(try DownloadSourcePolicy.validate(media: ResolvedMedia(
            mediaUrl: "https://hanime.tv/hls/poster.webp", type: "hls"), for: post))
    }

    func testHanimeUsesAdvertisedFirstPartyHLSOrVideoButNeverPosterOrWatchPage() throws {
        var post = Post(key: "hanime:fixture", id: "fixture", provider: "Hanime", type: "video")
        for (address, expectsHLS) in [
            ("https://hanime.tv/hls/episode?token=fixture", true),
            ("https://cdn.hanime.tv/videos/episode.m3u8", true),
            ("https://cdn.hanime.tv/videos/episode.mp4", false)
        ] {
            post.mediaUrl = address
            let media = try XCTUnwrap(DownloadSourcePolicy.advertisedHanimeMedia(for: post))
            XCTAssertEqual(media.mediaUrl, address)
            XCTAssertEqual(try DownloadSourcePolicy.validate(media: media, for: post).isHLS, expectsHLS)
        }
        for address in [
            "https://cdn.hanime.tv/poster.webp",
            "https://hanime.tv/videos/hentai/episode",
            "https://example.test/episode.m3u8"
        ] {
            post.mediaUrl = address
            XCTAssertNil(DownloadSourcePolicy.advertisedHanimeMedia(for: post))
        }
    }

    func testHanimeCancellationAllowsImmediateRetryDuringResolution() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let started = expectation(description: "Initial preparation")
        let cancelled = expectation(description: "Initial resolver cancelled")
        let retryStarted = expectation(description: "Replacement preparation")
        let manager = await MainActor.run {
            DownloadManager(resolver: MediaResolver(api: QuicktickAPIClient()), directory: directory) {
                post, refresh, _ in
                XCTAssertTrue(refresh)
                if post.caption == "Original request" {
                    started.fulfill()
                    do { try await Task.sleep(for: .seconds(15)) }
                    catch {
                        cancelled.fulfill()
                        throw error
                    }
                } else {
                    retryStarted.fulfill()
                    try await Task.sleep(for: .seconds(15))
                }
                // No network access: any accidental continuation fails locally.
                throw URLError(.badURL)
            }
        }
        await MainActor.run {
            var post = Post(key: "hanime:fixture", id: "fixture", provider: "Hanime", type: "video")
            post.caption = "Original request"
            manager.download(post)
        }
        await fulfillment(of: [started], timeout: 2)
        try await MainActor.run {
            manager.cancel(try XCTUnwrap(manager.records.first))
            XCTAssertEqual(manager.records.first?.state, .cancelled)
            manager.retry(try XCTUnwrap(manager.records.first))
            XCTAssertEqual(manager.records.first?.state, .queued)
        }
        await fulfillment(of: [cancelled, retryStarted], timeout: 2)
        try await MainActor.run {
            XCTAssertEqual(manager.records.first?.state, .queued, "Old cancellation must not affect the retry.")
            manager.cancel(try XCTUnwrap(manager.records.first))
        }
    }

    func testDownloadRetryStopsAfterOneAttemptAndNeverRetriesDenial() {
        XCTAssertTrue(HanimeTransferRetryPolicy.canRetry(reason: "Network connection lost", attempts: 0))
        XCTAssertFalse(HanimeTransferRetryPolicy.canRetry(reason: "Network connection lost", attempts: 1))
        XCTAssertFalse(HanimeTransferRetryPolicy.canRetry(reason: "HTTP 403", attempts: 0))
        XCTAssertFalse(HanimeTransferRetryPolicy.canRetry(reason: "HTTP 451", attempts: 0))
        XCTAssertFalse(HanimeTransferRetryPolicy.canRetry(reason: "Access denied", attempts: 0))
        XCTAssertFalse(HanimeTransferRetryPolicy.canRetry(reason: "Offline HLS verification failed", attempts: 0))
    }

    func testShowsGridFitsPhoneAndTabletWidths() {
        for width: CGFloat in [320, 375, 430, 600, 768, 1024, 1366] {
            let layout = ShowsGridLayout(availableWidth: width)
            XCTAssertGreaterThan(layout.cardWidth, 0)
            XCTAssertLessThanOrEqual(layout.columns, 6)
            XCTAssertEqual(CGFloat(layout.columns) * layout.cardWidth + CGFloat(layout.columns - 1) * 12,
                           layout.contentWidth, accuracy: 0.01)
            XCTAssertLessThanOrEqual(layout.contentWidth + 32, width + 0.01)
        }
    }

    func testProtectedHanimeDownloadOffersOnlyItsOriginalSource() {
        var record = DownloadRecord(key: "hanime:sample", provider: Provider.hanime.rawValue,
            postID: "sample", title: "Test animation", tags: [], thumbnailRemoteURL: "",
            kind: .hlsPackage, state: .failed, progress: 0.99, createdAt: .now)
        record.pageURL = "https://hanime.tv/videos/hentai/sample"
        record.errorMessage = "Offline video was not saved: " + OfflineHLSReadiness.protectedContentReason
        XCTAssertTrue(record.isHanimeProtectedOfflineFailure)
        XCTAssertEqual(record.hanimeSourceURL?.absoluteString, record.pageURL)
        XCTAssertNil(record.offlinePost)
        XCTAssertNil(record.exportURL)

        record.errorMessage = OfflineHLSReadiness.hanimeProtectedMessage
        XCTAssertTrue(record.isHanimeProtectedOfflineFailure)
        record.pageURL = "https://hanime.tv.invalid/videos/hentai/sample"
        XCTAssertNil(record.hanimeSourceURL)

        record.errorMessage = "Offline video was not saved: AVAssetCache reports that the video is not playable offline."
        XCTAssertFalse(record.isHanimeProtectedOfflineFailure)
        XCTAssertNil(record.offlinePost)
    }

    func testHLSOfflineReadinessRequiresExplicitPositiveCacheStatus() {
        XCTAssertFalse(OfflineHLSReadiness.isVerified(playable: true, duration: 60, cacheReady: nil))
        XCTAssertFalse(OfflineHLSReadiness.isVerified(playable: true, duration: 60, cacheReady: false))
        XCTAssertFalse(OfflineHLSReadiness.isVerified(playable: false, duration: 60, cacheReady: true))
        XCTAssertFalse(OfflineHLSReadiness.isVerified(playable: true, duration: 0, cacheReady: true))
        XCTAssertTrue(OfflineHLSReadiness.isVerified(playable: true, duration: 60, cacheReady: true))
    }

    func testUnverifiedHLSPackageCannotAppearAsOfflineMedia() throws {
        let package = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".movpkg")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: package) }
        var record = DownloadRecord(key: "sample:1", provider: "sample", postID: "1",
                                    title: "Fixture", tags: [], thumbnailRemoteURL: "",
                                    localMediaPath: package.path, kind: .hlsPackage,
                                    state: .complete, progress: 1, createdAt: .now)
        XCTAssertNil(record.offlinePost)
        XCTAssertNil(record.exportURL)
        record.offlineHLSVerified = true
        record.mediaType = "image"
        XCTAssertEqual(record.offlinePost?.type, "video")
    }

    func testVideoDownloadRejectsNonVideoPayloads() {
        let response = HTTPURLResponse(url: URL(string: "https://example.invalid/video.mp4")!,
                                       statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/octet-stream"])!
        let bad = [Data(), Data([0xFF, 0xD8, 0xFF]),
                   Data("RIFF1234WEBP".utf8), Data("1234ftypavif".utf8),
                   Data("#EXTM3U\n#EXTINF:5".utf8), Data("<html>error</html>".utf8)]
        for header in bad {
            XCTAssertNotNil(DownloadResponseValidator.failure(response: response, header: header, expectedVideo: true))
        }
        XCTAssertNil(DownloadResponseValidator.failure(response: response,
            header: Data("1234ftypisom".utf8), expectedVideo: true))
    }

    @MainActor func testFavoritesNewestFirstUsesLikeTimeAcrossProviders() {
        let posts = [
            Post(key: "rule34:900", id: "900", provider: "Rule34"),
            Post(key: "kemono:1", id: "1", provider: "Kemono"),
            Post(key: "coomer:7", id: "7", provider: "Coomer"),
            Post(key: "hhaven:old", id: "old", provider: "hhaven")
        ]
        let collection = Dictionary(uniqueKeysWithValues: posts.map { ($0.stableID, $0) })
        let dates: [String: FavoriteMeta] = [
            "rule34:900": .init(liked: true, updatedAt: 100),
            "kemono:1": .init(liked: true, updatedAt: 300),
            "coomer:7": .init(liked: true, updatedAt: 200)
        ]
        let ordered = AppStore.sortFavoritesNewestFirst(collection, metadata: dates)
        XCTAssertEqual(ordered.map(\.stableID), ["kemono:1", "coomer:7", "rule34:900", "hhaven:old"])
    }
    func testCoreMLFastPathRequiresRealMemoryHeadroom() {
        let gib = UInt64(1_024 * 1_024 * 1_024)
        XCTAssertFalse(StudioCoreMLPerformance.useFastPath(physicalBytes: 4 * gib, availableBytes: 4 * gib))
        XCTAssertFalse(StudioCoreMLPerformance.useFastPath(physicalBytes: 8 * gib, availableBytes: 2 * gib))
        XCTAssertTrue(StudioCoreMLPerformance.useFastPath(physicalBytes: 16 * gib, availableBytes: 6 * gib))
    }
    @MainActor func testDownloadsRestoreNewestFirstAcrossProviders() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let oldest = DownloadRecord(key: "rule34:1", provider: "Rule34", postID: "1", title: "oldest", tags: [], thumbnailRemoteURL: "", localMediaPath: "", kind: .file, state: .complete, progress: 1, createdAt: Date(timeIntervalSince1970: 100))
        let newest = DownloadRecord(key: "kemono:3", provider: "Kemono", postID: "3", title: "newest", tags: [], thumbnailRemoteURL: "", localMediaPath: "", kind: .file, state: .complete, progress: 1, createdAt: Date(timeIntervalSince1970: 300))
        let middle = DownloadRecord(key: "coomer:2", provider: "Coomer", postID: "2", title: "middle", tags: [], thumbnailRemoteURL: "", localMediaPath: "", kind: .file, state: .complete, progress: 1, createdAt: Date(timeIntervalSince1970: 200))
        try JSONEncoder().encode([oldest, newest, middle]).write(to: dir.appendingPathComponent("downloads.json"))
        let manager = DownloadManager(resolver: MediaResolver(api: QuicktickAPIClient()), directory: dir)
        XCTAssertEqual(manager.records.map(\.key), [newest.key, middle.key, oldest.key])
    }

    func testDownloadShuffleKeepsItsDeckThroughProgressAndCatalogUpdates() {
        let records = (1...4).reversed().map { id in
            DownloadRecord(key: "rule34:\(id)", provider: "Rule34", postID: "\(id)",
                title: "Saved \(id)", tags: [], thumbnailRemoteURL: "",
                kind: .file, state: .complete, progress: 1,
                createdAt: Date(timeIntervalSince1970: Double(id)))
        }
        var order = DownloadShuffleOrder()
        XCTAssertEqual(order.ordered(records).map(\.key), records.map(\.key))

        order.shuffle(records: records)
        let shuffled = order.ordered(records).map(\.key)
        XCTAssertTrue(order.isShuffled)
        XCTAssertEqual(Set(shuffled), Set(records.map(\.key)))

        var progressUpdate = records
        progressUpdate[0].progress = 0.75
        XCTAssertEqual(order.ordered(progressUpdate).map(\.key), shuffled,
                       "Background download progress must never reshuffle saved posts")

        let addition = DownloadRecord(key: "erome:new", provider: "Erome", postID: "new",
            title: "New download", tags: [], thumbnailRemoteURL: "", kind: .file,
            state: .complete, progress: 1, createdAt: .now)
        let expanded = [addition] + records
        order.reconcile(records: expanded)
        XCTAssertEqual(order.ordered(expanded).map(\.key), shuffled + [addition.key],
                       "New downloads should join the end of an existing shuffled deck")

        let removed = expanded.filter { $0.key != shuffled[1] }
        order.reconcile(records: removed)
        XCTAssertEqual(order.ordered(removed).map(\.key),
                       (shuffled + [addition.key]).filter { $0 != shuffled[1] })

        order.restoreOriginalOrder()
        XCTAssertFalse(order.isShuffled)
        XCTAssertEqual(order.ordered(removed).map(\.key), removed.map(\.key))
    }

    func testLocalStateRoundTripAndUnknownVersionIsPreserved() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let storage = LocalStateStore(directory: dir)
        var state = LocalAppState(); state.resumePositions["rule34:1"] = 43
        state.snapshot.favoriteMeta["rule34:1"] = .init(liked: false, updatedAt: 12)
        try storage.save(state)
        XCTAssertEqual(try storage.load().resumePositions["rule34:1"], 43)
        state.version = 100; try storage.save(state)
        XCTAssertThrowsError(try storage.load())
        XCTAssertTrue(FileManager.default.fileExists(atPath: storage.url.path))
    }

    @MainActor func testDownloadMetadataReloadAndDeleteOnlyOwnedMedia() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let media = dir.appendingPathComponent("test.mp4")
        let untouched = dir.appendingPathComponent("another.mp4")
        try Data([1,2,3]).write(to: media); try Data([4]).write(to: untouched)
        let record = DownloadRecord(key: "rule34:1", provider: "Rule34", postID: "1", title: "fixture", tags: [], thumbnailRemoteURL: "", localMediaPath: media.path, kind: .file, state: .complete, progress: 1, createdAt: .now)
        try JSONEncoder().encode([record]).write(to: dir.appendingPathComponent("downloads.json"))
        let manager = DownloadManager(resolver: MediaResolver(api: QuicktickAPIClient()), directory: dir)
        XCTAssertEqual(manager.records.count, 1)
        manager.delete(record)
        XCTAssertFalse(FileManager.default.fileExists(atPath: media.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: untouched.path))
        XCTAssertTrue(DownloadManager(resolver: MediaResolver(api: QuicktickAPIClient()), directory: dir).records.isEmpty)
    }

    @MainActor func testBatchDeleteKeepsUnselectedDownloadsAndPersistsOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var fixtures: [DownloadRecord] = []
        for id in 1...3 {
            let media = root.appendingPathComponent("media-\(id).mp4")
            try Data([1, 2, 3]).write(to: media)
            fixtures.append(DownloadRecord(key: "rule34:\(id)", provider: "Rule34", postID: "\(id)",
                title: "File \(id)", tags: [], thumbnailRemoteURL: "", localMediaPath: media.path,
                kind: .file, state: .complete, progress: 1,
                createdAt: Date(timeIntervalSince1970: Double(id))))
        }
        try JSONEncoder().encode(fixtures).write(to: root.appendingPathComponent("downloads.json"))
        let manager = DownloadManager(resolver: MediaResolver(api: QuicktickAPIClient()), directory: root)
        manager.delete(keys: ["rule34:1", "rule34:3"])
        for _ in 0..<50 where manager.records.count != 1 {
            try await Task.sleep(for: .milliseconds(40))
        }
        XCTAssertEqual(manager.records.map(\.key), ["rule34:2"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("media-2.mp4").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("media-1.mp4").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("media-3.mp4").path))
        XCTAssertEqual(DownloadManager(resolver: MediaResolver(api: QuicktickAPIClient()), directory: root).records.map(\.key), ["rule34:2"])
    }

    @MainActor func testLegacyDownloadPathsSurviveRepeatedAppContainerChanges() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let first = base.appendingPathComponent("original/Downloads")
        let second = base.appendingPathComponent("updated/Downloads")
        let third = base.appendingPathComponent("updated-again/Downloads")
        let folder = first.appendingPathComponent("rule34_42")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let media = folder.appendingPathComponent("media.jpg")
        let thumbnail = folder.appendingPathComponent("thumbnail.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: media)
        try Data([0xFF, 0xD8]).write(to: thumbnail)
        var old = DownloadRecord(key: "rule34:42", provider: "Rule34", postID: "42", title: "Old image", tags: [], thumbnailRemoteURL: "", localMediaPath: media.path, kind: .file, state: .complete, progress: 1, createdAt: .now)
        old.thumbnailLocalPath = thumbnail.path
        try JSONEncoder().encode([old]).write(to: first.appendingPathComponent("downloads.json"))

        try FileManager.default.createDirectory(at: second.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: first, to: second)
        let restored = DownloadManager(resolver: MediaResolver(api: QuicktickAPIClient()), directory: second)
        XCTAssertEqual(restored.records.first?.localMediaPath, second.appendingPathComponent("rule34_42/media.jpg").path)
        XCTAssertEqual(restored.records.first?.thumbnailLocalPath, second.appendingPathComponent("rule34_42/thumbnail.jpg").path)
        XCTAssertNotNil(restored.records.first?.offlinePost)
        XCTAssertNotNil(restored.records.first?.exportURL)

        // Migration writes relative locations. A subsequent update works without
        // having to recognize the first installation's absolute sandbox path.
        let catalog = try JSONDecoder().decode(DownloadCatalog.self, from: Data(contentsOf: second.appendingPathComponent("downloads.json")))
        XCTAssertEqual(catalog.records.first?.localMediaPath, "quicktick-downloads:rule34_42/media.jpg")
        XCTAssertEqual(catalog.records.first?.thumbnailLocalPath, "quicktick-downloads:rule34_42/thumbnail.jpg")

        try FileManager.default.createDirectory(at: third.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: second, to: third)
        let restoredAgain = DownloadManager(resolver: MediaResolver(api: QuicktickAPIClient()), directory: third)
        XCTAssertEqual(restoredAgain.records.first?.localMediaPath, third.appendingPathComponent("rule34_42/media.jpg").path)
        XCTAssertNotNil(restoredAgain.records.first?.offlinePost)
    }

    @MainActor func testMissingCompletedDownloadRemainsInCatalogForRecovery() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let missing = DownloadRecord(key: "rule34:missing", provider: "Rule34", postID: "missing", title: "Missing file", tags: [], thumbnailRemoteURL: "", localMediaPath: "/old/container/media.jpg", kind: .file, state: .complete, progress: 1, createdAt: .now)
        try JSONEncoder().encode([missing]).write(to: dir.appendingPathComponent("downloads.json"))
        let manager = DownloadManager(resolver: MediaResolver(api: QuicktickAPIClient()), directory: dir)
        XCTAssertEqual(manager.records.count, 1)
        XCTAssertNil(manager.records[0].offlinePost)
        XCTAssertEqual(manager.records[0].state, .complete)
    }

    func testSystemManagedHLSPathsRebaseWithoutMovingPackage() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let home = base.appendingPathComponent("container-two")
        let package = home.appendingPathComponent("Library/com.apple.assets/clip.movpkg")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        let formerID = UUID().uuidString
        let obsolete = "/var/mobile/Containers/Data/Application/\(formerID)/Library/com.apple.assets/clip.movpkg"
        let record = DownloadRecord(key: "video:42", provider: "Rule34", postID: "42", title: "HLS", tags: [], thumbnailRemoteURL: "", localMediaPath: obsolete, kind: .hlsPackage, state: .complete, progress: 1, createdAt: .now)
        let storage = DownloadPathStorage(root: home.appendingPathComponent("Library/Application Support/Quicktick/Downloads"), container: home)
        let recovered = storage.restore(record)
        XCTAssertEqual(recovered.localMediaPath, package.path)
        XCTAssertEqual(storage.persist(recovered).localMediaPath, "quicktick-container:Library/com.apple.assets/clip.movpkg")

        let nextHome = base.appendingPathComponent("container-three")
        try FileManager.default.moveItem(at: home, to: nextHome)
        let nextStorage = DownloadPathStorage(root: nextHome.appendingPathComponent("Library/Application Support/Quicktick/Downloads"), container: nextHome)
        XCTAssertEqual(nextStorage.restore(storage.persist(recovered)).localMediaPath,
                       nextHome.appendingPathComponent("Library/com.apple.assets/clip.movpkg").path)
    }
}
