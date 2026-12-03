import Foundation
import AVFoundation
import Combine
import ImageIO

/// URLSession delegate callbacks can arrive dozens of times per second.
/// Coalesce on their background queue before scheduling MainActor work.
private final class DownloadProgressGate: @unchecked Sendable {
    private let lock = NSLock()
    private var last: [String: TimeInterval] = [:]

    func shouldPublish(key: String, progress: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date.timeIntervalSinceReferenceDate
        // Completion is always immediate; intermediate progress is sampled
        // slowly enough that multiple active transfers cannot flood the feed.
        if progress < 0.999, let prior = last[key], now - prior < 0.80 { return false }
        last[key] = now
        return true
    }

    func clear(key: String) {
        lock.lock(); defer { lock.unlock() }
        last.removeValue(forKey: key)
    }
}

/// The delegate queue is serial, but MainActor tasks are not a FIFO queue.
/// Capture the HLS destination before crossing into the actor.
private final class HLSDownloadLocations: @unchecked Sendable {
    private let lock = NSLock()
    private var locations: [Int: URL] = [:]

    func store(_ location: URL, taskID: Int) {
        lock.lock(); defer { lock.unlock() }
        locations[taskID] = location
    }

    func take(taskID: Int) -> URL? {
        lock.lock(); defer { lock.unlock() }
        return locations.removeValue(forKey: taskID)
    }
}

@MainActor
final class DownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate, AVAssetDownloadDelegate {
    @Published private(set) var records: [DownloadRecord] = []
    @Published private(set) var storageError: String?
    // Search indexes/offline-post snapshots depend on catalog changes, not
    // the progress samples published while a transfer is active.
    let catalogDidChange = PassthroughSubject<Void, Never>()
    var onCompleted: ((Post) -> Void)?
    typealias ResolveSource = @Sendable (Post, Bool, Int) async throws -> ResolvedMedia
    private let resolveSource: ResolveSource
    nonisolated let root: URL
    private var tasks: [String: URLSessionTask] = [:]
    private struct Preparation {
        let id: UUID
        let work: Task<Void, Never>
    }
    private var preparing: [String: Preparation] = [:]
    private var deleting = Set<String>()
    private var verifying = Set<String>()
    private var refreshedPornhubTransfers = Set<String>()
    private var hanimeVariantAttempts: [String: Int] = [:]
    nonisolated private let progressGate = DownloadProgressGate()
    nonisolated private let hlsLocations = HLSDownloadLocations()
    private var metadataFailed = false
    // Native URLSession transfers already survive app suspension. Delegate
    // callbacks must not run on the UI thread for every downloaded chunk.
    private lazy var transferDelegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "QuickTick background download callbacks"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private lazy var directSession: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: "com.quicktick.downloads.files")
        config.sessionSendsLaunchEvents = true
        return URLSession(configuration: config, delegate: self, delegateQueue: transferDelegateQueue)
    }()
    private lazy var hlsSession: AVAssetDownloadURLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: "com.quicktick.downloads.hls")
        return AVAssetDownloadURLSession(configuration: config, assetDownloadDelegate: self, delegateQueue: transferDelegateQueue)
    }()

    init(resolver: MediaResolver, directory: URL? = nil, resolveSource: ResolveSource? = nil) {
        self.resolveSource = resolveSource ?? { post, refresh, variant in
            try await resolver.resolve(post, refresh: refresh, hanimeVariant: variant)
        }
        root = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Quicktick/Downloads")
        super.init()
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let file = root.appendingPathComponent("downloads.json")
            if FileManager.default.fileExists(atPath: file.path) {
                let data = try Data(contentsOf: file)
                let savedRecords: [DownloadRecord]
                if let catalog = try? JSONDecoder().decode(DownloadCatalog.self, from: data) {
                    guard catalog.version == 1 else { throw APIError.server("Unsupported download catalog version") }
                    savedRecords = catalog.records
                } else { savedRecords = try JSONDecoder().decode([DownloadRecord].self, from: data) }
                let paths = DownloadPathStorage(root: root)
                records = Self.newestFirst(savedRecords.map { paths.restore($0) })
                for index in records.indices where records[index].state == .complete &&
                    (records[index].isHanimePosterOnly || Self.isInvalidLegacyVideo(records[index])) {
                    // Older versions saved the cover as the video. Preserve
                    // that file, but make the record retryable so the user can
                    // replace it with a real HLS/MP4 download.
                    records[index].state = .failed
                    records[index].progress = 0
                    records[index].errorMessage = "The previous download was not a verified standalone video. Restore it to obtain a playable file."
                }
                // Older builds serialized the app container's absolute UUID path.
                // iOS can change that UUID on an update even though the files survive.
                // Rewrite recovered entries as container-relative references now.
                if savedRecords != records || records.contains(where: { paths.persist($0) != $0 }) { save() }
            }
        } catch { metadataFailed = true; storageError = "Download metadata could not be read. The original file is preserved." }
        Task { [weak self] in
            guard let self else { return }
            for record in records where record.state == .complete {
                if record.needsHLSValidation {
                    await revalidateLegacyHLS(record)
                } else if Provider.identify(record.provider) == .hanime, record.needsStandaloneVideoValidation {
                    let verified: Bool
                    if let path = record.localMediaPath {
                        verified = await Self.verifyStandaloneVideo(URL(fileURLWithPath: path))
                    } else { verified = false }
                    if records.contains(where: { $0.key == record.key && $0.createdAt == record.createdAt && $0.state == .complete }) {
                        update(record.key) {
                            $0.videoValidationVersion = verified ? DownloadRecord.standaloneVideoValidationVersion : nil
                            if !verified {
                                $0.state = .failed; $0.progress = 0
                                $0.errorMessage = "The older download is not a playable video file. Retry the download."
                            }
                        }
                    }
                }
                if let path = record.localMediaPath {
                    let url = URL(fileURLWithPath: path)
                    if record.fileSize == nil { await measureSize(record.key, at: url) }
                    if record.mediaWidth == nil || record.mediaHeight == nil {
                        let size = await Self.localMediaDimensions(url, type: record.mediaType)
                        if let size, records.contains(where: { $0.key == record.key &&
                            $0.createdAt == record.createdAt && $0.state == .complete }) {
                            update(record.key) { $0.mediaWidth = Double(size.width); $0.mediaHeight = Double(size.height) }
                        }
                    }
                }
            }
        }
    }
    func restoreTasks() async {
        let files = await directSession.allTasks
        let packages = await hlsSession.allTasks
        for task in files + packages {
            guard let key = task.taskDescription, tasks[key] == nil, preparing[key] == nil,
                  records.contains(where: { $0.key == key && [.downloading, .paused].contains($0.state) }) else {
                // Leave a task registered by this process alone; it may be the
                // same task returned by allTasks during an app activation.
                if let key = task.taskDescription,
                   matchesTransfer(key, taskID: task.taskIdentifier, isHLS: task is AVAssetDownloadTask) { continue }
                task.cancel()
                continue
            }
            tasks[key] = task
        }
        for var record in records where [.downloading, .queued, .paused].contains(record.state) &&
            tasks[record.key] == nil && preparing[record.key] == nil {
            if record.kind == .hlsPackage, record.state != .queued,
               let path = record.localMediaPath, FileManager.default.fileExists(atPath: path) {
                await finished(record.key, location: URL(fileURLWithPath: path))
                continue
            }
            record.state = .failed; record.errorMessage = "Interrupted transfer. Retry to download again."; upsert(record)
        }
    }
    #if DEBUG
    func useUITestDownloads(_ posts: [Post]) {
        records = Self.newestFirst(posts.map { post in
            var record = DownloadRecord(key: post.stableID, provider: post.provider, postID: post.id, title: "Saved fixture", tags: post.tags, thumbnailRemoteURL: "", localMediaPath: URL(string: post.mediaUrl)?.path, kind: .file, state: .complete, progress: 1, createdAt: .now)
            record.mediaType = post.type == "image" ? nil : post.type
            record.mediaWidth = post.width; record.mediaHeight = post.height
            if post.providerKey == .hanime { record.videoValidationVersion = DownloadRecord.standaloneVideoValidationVersion }
            if let path = record.localMediaPath,
               let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? NSNumber { record.fileSize = size.int64Value }
            return record
        })
        catalogDidChange.send()
    }
    #endif
    func download(_ post: Post, refreshSource: Bool = false, hanimeVariant: Int = 0) {
        let key = post.stableID
        let existing = records.first(where: { $0.key == key })
        guard !metadataFailed, tasks[key] == nil, preparing[key] == nil, !deleting.contains(key),
              !verifying.contains(key), existing?.state != .complete,
              existing?.isHanimeProtectedOfflineFailure != true else { return }
        if hanimeVariant == 0 { hanimeVariantAttempts.removeValue(forKey: key) }
        let preparationID = UUID()
        // Publish the queued state *before* any resolver/network await. Home and
        // Immersive can animate the tap immediately, even on a slow provider.
        let pending: DownloadRecord = {
            var record = DownloadRecord(key: post.stableID, provider: post.provider, postID: post.id,
                title: post.displayTitle ?? post.tags.first ?? post.provider, tags: post.tags,
                thumbnailRemoteURL: post.thumbUrl.isEmpty ? post.previewUrl : post.thumbUrl,
                kind: .file, state: .queued, progress: 0, createdAt: .now)
            record.mediaType = post.type
            record.mediaWidth = post.width; record.mediaHeight = post.height
            record.pageURL = post.pageUrl
            return record
        }()
        let work = Task {
            defer {
                if preparing[key]?.id == preparationID { preparing.removeValue(forKey: key) }
            }
            do {
                // Use a supported first-party catalog stream when one is already
                // advertised. Resolve a fresh source on retry or if the post only
                // has a poster or watch-page link.
                let media: ResolvedMedia
                if !refreshSource, hanimeVariant == 0,
                   let advertised = DownloadSourcePolicy.advertisedHanimeMedia(for: post) {
                    media = advertised
                } else {
                    media = try await resolveSource(post, refreshSource || post.providerKey == .hanime, hanimeVariant)
                }
                guard isPreparing(key, id: preparationID) else { return }
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--ui-testing"), let file = URL(string: media.mediaUrl), file.isFileURL {
                    let dir = root.appendingPathComponent(Self.safeName(post.stableID))
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let copy = dir.appendingPathComponent("media-" + UUID().uuidString + "." + file.pathExtension)
                    try FileManager.default.copyItem(at: file, to: copy)
                    var record = DownloadRecord(key: post.stableID, provider: post.provider, postID: post.id, title: "Saved fixture", tags: post.tags, thumbnailRemoteURL: "", localMediaPath: copy.path, kind: .file, state: .complete, progress: 1, createdAt: .now)
                    record.mediaType = post.type
                    record.mediaWidth = post.width; record.mediaHeight = post.height
                    if post.providerKey == .hanime {
                        guard await Self.verifyStandaloneVideo(copy) else {
                            try? FileManager.default.removeItem(at: copy)
                            throw APIError.server("Invalid local video fixture")
                        }
                        record.videoValidationVersion = DownloadRecord.standaloneVideoValidationVersion
                    }
                    guard isPreparing(key, id: preparationID) else {
                        try? FileManager.default.removeItem(at: copy)
                        return
                    }
                    upsert(record)
                    await measureSize(record.key, at: copy)
                    return
                }
                #endif
                let source = try DownloadSourcePolicy.validate(media: media, for: post)
                let url = source.url
                if let host = url.host, let provider = post.providerKey { try await ProviderRequestGate.shared.wait(host: host, provider: provider) }
                guard isPreparing(key, id: preparationID) else { return }
                let hls = source.isHLS
                var record = pending
                record.kind = hls ? .hlsPackage : .file
                let task: URLSessionTask
                if hls {
                    let mediaHeaders = HanimeGeneratedAPI.mediaHeaders(for: url)
                        .merging(EromeGeneratedAPI.mediaHeaders(for: url)) { _, new in new }
                    let asset = mediaHeaders.isEmpty ? AVURLAsset(url: url)
                        : AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": mediaHeaders])
                    let configuration = AVAssetDownloadConfiguration(asset: asset, title: record.title)
                    if post.providerKey != .hanime {
                        let selection = try await asset.load(.preferredMediaSelection)
                        configuration.primaryContentConfiguration.mediaSelections = [selection]
                        guard isPreparing(key, id: preparationID) else { return }
                    }
                    // Leaving Hanime's media selection unset lets AVFoundation
                    // select its defaults inside the actual download. Loading
                    // preferredMediaSelection first can probe a short-lived URL.
                    let transfer = hlsSession.makeAssetDownloadTask(downloadConfiguration: configuration)
                    task = transfer
                } else {
                    var request = URLRequest(url: url)
                    if post.providerKey == .hanime {
                        // MP4 variants use ordinary URLSession transfers, but
                        // retain the same first-party headers as HLS playback.
                        request.setValue(NativeProviderAPI.userAgent, forHTTPHeaderField: "User-Agent")
                        request.setValue("video/mp4, video/*;q=0.9, */*;q=0.5", forHTTPHeaderField: "Accept")
                        for (header, value) in HanimeGeneratedAPI.mediaHeaders(for: url) {
                            request.setValue(value, forHTTPHeaderField: header)
                        }
                    }
                    if post.providerKey == .pornhub || post.providerKey == .erome {
                        // Some media CDNs check the public source-page origin.
                        // No account cookies or third-party proxy are used.
                        request.setValue(NativeProviderAPI.userAgent, forHTTPHeaderField: "User-Agent")
                        request.setValue(post.providerKey == .erome ? "https://www.erome.com/" : "https://www.pornhub.com/", forHTTPHeaderField: "Referer")
                        request.setValue("video/*, application/octet-stream;q=0.9, */*;q=0.7", forHTTPHeaderField: "Accept")
                    }
                    task = directSession.downloadTask(with: request)
                }
                task.taskDescription = record.key
                record.remoteURL = url.absoluteString; record.state = .downloading
                record.mediaType = hls || post.providerKey == .hanime ? "video" : media.type
                preparing.removeValue(forKey: key)
                tasks[record.key] = task; upsert(record)
                guard matchesTransfer(key, taskID: task.taskIdentifier, isHLS: hls) else { return }
                task.resume()
                // Artwork is independent of the transfer. Do not keep the
                // preparation lock held while the thumbnail request runs.
                Task { await cacheThumbnail(record) }
            } catch {
                guard isPreparing(key, id: preparationID) else { return }
                var record = pending
                record.state = .failed; record.errorMessage = error.localizedDescription; upsert(record)
            }
        }
        // Register before publishing so synchronous observers cannot start a
        // duplicate preparation or cancel only the record, not its work.
        preparing[key] = Preparation(id: preparationID, work: work)
        upsert(pending)
    }
    private func isPreparing(_ key: String, id: UUID) -> Bool {
        !Task.isCancelled && preparing[key]?.id == id &&
            records.first(where: { $0.key == key })?.state == .queued
    }
    private func stopWork(_ key: String) {
        preparing.removeValue(forKey: key)?.work.cancel()
        tasks.removeValue(forKey: key)?.cancel()
        progressGate.clear(key: key)
    }
    func pause(_ record: DownloadRecord) {
        guard let task = tasks[record.key], records.first(where: { $0.key == record.key })?.state == .downloading else { return }
        task.suspend()
        update(record.key) { $0.state = .paused }
    }
    func resume(_ record: DownloadRecord) {
        guard let task = tasks[record.key], records.first(where: { $0.key == record.key })?.state == .paused else { return }
        task.resume()
        update(record.key) { $0.state = .downloading }
    }
    func cancel(_ record: DownloadRecord) {
        stopWork(record.key)
        update(record.key) { $0.state = .cancelled }
    }
    /// Imports a local file the user selected after using the website's own
    /// download flow. This never resolves a remote URL or an HLS playlist.
    func importHanimeWebsiteVideo(_ source: URL, for post: Post) async throws {
        let key = post.stableID
        let previous = records.first { $0.key == key }
        guard HanimeGeneratedAPI.watchURL(for: post) != nil else {
            throw APIError.server("A Hanime episode is required.")
        }
        guard !metadataFailed, tasks[key] == nil, preparing[key] == nil, !deleting.contains(key),
              previous?.state != .complete, verifying.insert(key).inserted else {
            throw APIError.server("This episode already has a saved file or a transfer in progress.")
        }
        defer { verifying.remove(key) }
        let ext = source.pathExtension.lowercased()
        guard source.isFileURL, ["mp4", "m4v", "mov"].contains(ext) else {
            throw APIError.server("Choose a downloaded MP4, M4V, or MOV file.")
        }
        let directory = root.appendingPathComponent(Self.safeName(key), isDirectory: true)
        let destination = directory.appendingPathComponent("media-" + UUID().uuidString + "." + ext)
        var keepDestination = false
        defer { if !keepDestination { try? FileManager.default.removeItem(at: destination) } }
        try await Task.detached(priority: .utility) {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let info = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else { throw URLError(.badURL) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: destination)
        }.value
        try Task.checkCancellation()
        guard await Self.verifyStandaloneVideo(destination) else {
            throw APIError.server("This file is not a self-contained playable video. Choose the file saved by Hanime’s Download button.")
        }
        let dimensions = await Self.localMediaDimensions(destination, type: "video")
        let bytes = await DownloadSizeReader.shared.bytes(at: destination)
        try Task.checkCancellation()
        guard !deleting.contains(key), records.first(where: { $0.key == key }) == previous else {
            throw APIError.server("The download changed during import. Try again.")
        }
        var record = DownloadRecord(key: key, provider: post.provider, postID: post.id,
            title: post.displayTitle ?? previous?.title ?? post.id, tags: post.tags,
            thumbnailRemoteURL: post.hanimeEpisodeArtwork(showPoster: ""),
            thumbnailLocalPath: previous?.thumbnailLocalPath, localMediaPath: destination.path,
            kind: .file, state: .complete, progress: 1, createdAt: .now)
        record.mediaType = "video"
        record.pageURL = post.pageUrl
        record.videoValidationVersion = DownloadRecord.standaloneVideoValidationVersion
        record.fileSize = bytes
        if let dimensions { record.mediaWidth = Double(dimensions.width); record.mediaHeight = Double(dimensions.height) }
        if record.thumbnailRemoteURL.isEmpty { record.thumbnailRemoteURL = previous?.thumbnailRemoteURL ?? "" }
        upsert(record)
        guard !metadataFailed else {
            records.removeAll { $0.key == key }
            if let previous { records = Self.newestFirst(records + [previous]) }
            catalogDidChange.send()
            throw APIError.server("QuickTick couldn’t save the imported file to Downloads.")
        }
        keepDestination = true
        if let oldPath = previous?.localMediaPath, oldPath != source.path, oldPath.hasPrefix(directory.path + "/") {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: oldPath))
        }
        onCompleted?(post)
    }

    func retry(_ record: DownloadRecord) {
        guard !record.isHanimeProtectedOfflineFailure, preparing[record.key] == nil,
              !verifying.contains(record.key), !deleting.contains(record.key) else { return }
        cancel(record)
        hanimeVariantAttempts.removeValue(forKey: record.key)
        // A previous signed CDN URL may have expired. Recover the provider
        // stream on retry, retaining direct URLs for unknown/legacy sites.
        let identity = Post(key: record.key, id: record.postID, provider: record.provider)
        let retainedURL = identity.providerKey == nil ? (record.remoteURL ?? "") : ""
        download(Post(key: record.key, id: record.postID, provider: record.provider, tags: record.tags,
                      mediaUrl: retainedURL, thumbUrl: record.thumbnailRemoteURL,
                      pageUrl: record.pageURL ?? "",
                      type: record.mediaType ?? (record.kind == .hlsPackage ? "hls" : "video")),
                 refreshSource: identity.providerKey != nil)
    }
    func delete(_ record: DownloadRecord) {
        guard !deleting.contains(record.key) else { return }
        stopWork(record.key)
        do {
            if let path = record.localMediaPath, FileManager.default.fileExists(atPath: path) { try FileManager.default.removeItem(at: URL(fileURLWithPath: path)) }
            let dir = root.appendingPathComponent(Self.safeName(record.key))
            if FileManager.default.fileExists(atPath: dir.path) { try FileManager.default.removeItem(at: dir) }
            records.removeAll { $0.key == record.key }; save()
            catalogDidChange.send()
        } catch { update(record.key) { $0.errorMessage = error.localizedDescription } }
    }
    /// Remove a selected batch off the main actor so deleting large HLS
    /// packages does not block the Downloads scroll view. Commit metadata once.
    func delete(keys: Set<String>) {
        guard !keys.isEmpty else { return }
        let targets = records.filter { keys.contains($0.key) && !deleting.contains($0.key) }
        let targetKeys = Set(targets.map(\.key))
        guard !targetKeys.isEmpty else { return }
        deleting.formUnion(targetKeys)
        for key in targetKeys { stopWork(key) }
        for index in records.indices where targetKeys.contains(records[index].key) {
            records[index].state = .cancelled
        }
        let storageRoot = root
        Task {
            let failures = await Task.detached(priority: .utility) { () -> [String: String] in
                var failures: [String: String] = [:]
                for record in targets {
                    do {
                        if let path = record.localMediaPath, FileManager.default.fileExists(atPath: path) {
                            try FileManager.default.removeItem(at: URL(fileURLWithPath: path))
                        }
                        let name = record.key.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
                        let folder = storageRoot.appendingPathComponent(name, isDirectory: true)
                        if FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.removeItem(at: folder) }
                    } catch { failures[record.key] = error.localizedDescription }
                }
                return failures
            }.value
            records.removeAll { targetKeys.contains($0.key) && failures[$0.key] == nil }
            deleting.subtract(targetKeys)
            for (key, message) in failures {
                if let index = records.firstIndex(where: { $0.key == key }) {
                    records[index].state = .failed
                    records[index].errorMessage = "Could not delete: \(message)"
                }
            }
            save()
            catalogDidChange.send()
        }
    }
    private func update(_ key: String, _ mutation: (inout DownloadRecord) -> Void) {
        guard var record = records.first(where: { $0.key == key }) else { return }
        mutation(&record); upsert(record)
    }
    private func matchesTransfer(_ key: String, taskID: Int, isHLS: Bool) -> Bool {
        guard let task = tasks[key] else { return false }
        // The separate file and HLS sessions can issue the same task ID.
        return task.taskIdentifier == taskID && (task is AVAssetDownloadTask) == isHLS
    }
    private func reportProgress(_ key: String, taskID: Int, isHLS: Bool, value: Double, expectedBytes: Int64? = nil) {
        guard matchesTransfer(key, taskID: taskID, isHLS: isHLS),
              let index = records.firstIndex(where: { $0.key == key }),
              records[index].state == .downloading else { return }
        // Only live in-memory UI state changes here. Encoding and atomically
        // rewriting downloads.json for every URLSession progress packet caused
        // scrolling stalls until a transfer completed.
        var record = records[index]
        record.progress = min(0.99, max(0, value))
        if let expectedBytes, expectedBytes > 0 { record.fileSize = expectedBytes }
        records[index] = record
    }
    private func upsert(_ record: DownloadRecord) {
        if let index = records.firstIndex(where: { $0.key == record.key }) { records[index] = record } else { records.insert(record, at: 0) }
        records = Self.newestFirst(records)
        save()
        catalogDidChange.send()
    }
    /// Persist and display one chronological list across every provider.
    /// Progress callbacks must not reorder older transfers ahead of new ones.
    static func newestFirst(_ records: [DownloadRecord]) -> [DownloadRecord] {
        records.sorted {
            if $0.createdAt == $1.createdAt { return $0.key < $1.key }
            return $0.createdAt > $1.createdAt
        }
    }
    private func save() {
        do {
            let paths = DownloadPathStorage(root: root)
            try JSONEncoder().encode(DownloadCatalog(records: records.map { paths.persist($0) }))
                .write(to: root.appendingPathComponent("downloads.json"), options: .atomic)
        }
        catch { metadataFailed = true; storageError = error.localizedDescription }
    }
    nonisolated private static func safeName(_ value: String) -> String { value.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression) }
    private func revalidateLegacyHLS(_ record: DownloadRecord) async {
        guard let path = record.localMediaPath else {
            update(record.key) { $0.state = .failed; $0.progress = 0; $0.errorMessage = "Saved video package is missing." }
            return
        }
        let url = URL(fileURLWithPath: path)
        let failure = await Self.offlineHLSFailure(url, attempts: 2,
            requiresVideo: Provider.identify(record.provider) == .hanime)
        let verified = failure == nil
        let bookmark = verified ? try? url.bookmarkData() : nil
        guard records.contains(where: { $0.key == record.key && $0.createdAt == record.createdAt && $0.state == .complete }) else { return }
        update(record.key) {
            $0.offlineHLSVerified = verified
            $0.offlineHLSValidationVersion = verified ? DownloadRecord.currentHLSValidationVersion : nil
            $0.hlsAssetBookmark = bookmark
            if !verified {
                $0.state = .failed; $0.progress = 0
                $0.errorMessage = "Offline HLS verification failed: " + (failure ?? "Unknown error.")
            }
        }
    }

    private static func isInvalidLegacyVideo(_ record: DownloadRecord) -> Bool {
        guard Provider.identify(record.provider) == .hanime, record.kind == .file,
              let path = record.localMediaPath,
              let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return false }
        defer { try? handle.close() }
        return DownloadResponseValidator.invalidVideoPayload(handle.readData(ofLength: 256))
    }

    private func finished(_ key: String, location: URL) async {
        guard let record = records.first(where: { $0.key == key }),
              verifying.insert(key).inserted else { return }
        defer { verifying.remove(key) }
        // HLS may report both didFinishDownloadingTo and didCompleteWithError.
        // Never delete a successfully stored system-managed package on the
        // second callback or count the same completion twice.
        if record.state == .complete { return }
        if record.state == .cancelled {
            if record.kind == .file { try? FileManager.default.removeItem(at: location) }
            return
        }
        var verifiedLocation = location
        var verifiedKind = record.kind
        var bookmark: Data?
        if record.kind == .hlsPackage {
            // AVFoundation owns the downloaded package. Its local asset cache,
            // not MP4 exportability or a hard-coded extension, decides readiness.
            if let failure = await Self.offlineHLSFailure(location, attempts: 4,
                requiresVideo: Provider.identify(record.provider) == .hanime) {
                guard records.contains(where: { $0.key == key && $0.createdAt == record.createdAt &&
                    ($0.state == .downloading || $0.state == .paused) }) else { return }
                // Retrying the identical package cannot repair offline-cache
                // validation. End this attempt instead of looping downloads.
                tasks.removeValue(forKey: key)
                let protected = failure == OfflineHLSReadiness.protectedContentReason
                let hanime = Provider.identify(record.provider) == .hanime
                if protected {
                    // This is the AVFoundation-owned location for the
                    // completed transfer. No offline license is available,
                    // so don't leave an unusable copy occupying storage.
                    try? FileManager.default.removeItem(at: location)
                    progressGate.clear(key: key)
                }
                update(key) {
                    $0.state = .failed
                    $0.errorMessage = "Offline video was not saved: " + failure
                    if protected {
                        $0.progress = 0
                        $0.fileSize = nil
                        $0.offlineHLSVerified = false
                        $0.hlsAssetBookmark = nil
                        if !FileManager.default.fileExists(atPath: location.path) { $0.localMediaPath = nil }
                        if hanime { $0.errorMessage = OfflineHLSReadiness.hanimeProtectedMessage }
                    }
                }
                return
            }
            // Adapted from AssetDownloadWrapper (MIT): retain the system URL
            // bookmark as well as the existing container-relative path.
            bookmark = try? location.bookmarkData()
            // Export only from a successfully saved, unprotected local asset
            // when AVFoundation explicitly supports it. Never invent an MP4
            // or turn a streaming manifest into a completed video file.
            if Provider.identify(record.provider) == .hanime,
               let exported = await exportLocalVideo(location, key: key) {
                verifiedLocation = exported
                verifiedKind = .file
                bookmark = nil
            }
        } else if Provider.identify(record.provider) == .hanime {
            guard await Self.verifyStandaloneVideo(location) else {
                try? FileManager.default.removeItem(at: location)
                guard records.contains(where: { $0.key == key && $0.createdAt == record.createdAt &&
                    ($0.state == .downloading || $0.state == .paused) }) else { return }
                tasks.removeValue(forKey: key)
                update(key) { $0.state = .failed; $0.errorMessage = "The saved file was not a playable video." }
                return
            }
        }
        let dimensions = await Self.localMediaDimensions(verifiedLocation, type: record.mediaType)
        // Multiple URLSession delegate callbacks may race while an HLS
        // package is being verified; publish completion exactly once.
        guard let current = records.first(where: { $0.key == key }),
              current.createdAt == record.createdAt,
              current.state == .downloading || current.state == .paused else {
            if verifiedLocation != location { try? FileManager.default.removeItem(at: verifiedLocation) }
            return
        }
        progressGate.clear(key: key)
        hanimeVariantAttempts.removeValue(forKey: key)
        update(key) {
            $0.localMediaPath = verifiedLocation.path
            $0.kind = verifiedKind
            $0.progress = 1
            $0.state = .complete
            $0.errorMessage = nil
            if Provider.identify($0.provider) == .hanime {
                $0.mediaType = "video"
                $0.videoValidationVersion = verifiedKind == .file ? DownloadRecord.standaloneVideoValidationVersion : nil
            }
            $0.hlsAssetBookmark = bookmark
            $0.offlineHLSValidationVersion = verifiedKind == .hlsPackage ? DownloadRecord.currentHLSValidationVersion : nil
            if let dimensions { $0.mediaWidth = Double(dimensions.width); $0.mediaHeight = Double(dimensions.height) }
            $0.offlineHLSVerified = verifiedKind == .hlsPackage ? true : nil
        }
        tasks.removeValue(forKey: key)
        onCompleted?(Post(key: record.key, id: record.postID, provider: record.provider, tags: record.tags))
        if verifiedLocation != location { try? FileManager.default.removeItem(at: location) }
        Task { await measureSize(key, at: verifiedLocation) }
    }

    private func exportLocalVideo(_ location: URL, key: String) async -> URL? {
        guard #available(iOS 18.0, *), location.isFileURL else { return nil }
        let asset = AVURLAsset(url: location)
        guard (try? await asset.load(.hasProtectedContent)) == false,
              (try? await asset.load(.isExportable)) == true,
              let duration = (try? await asset.load(.duration))?.seconds,
              duration.isFinite, duration > 0,
              let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough),
              exporter.supportedFileTypes.contains(.mp4) else { return nil }
        let dir = root.appendingPathComponent(Self.safeName(key))
        let file = dir.appendingPathComponent("media-" + UUID().uuidString + ".mp4")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try await exporter.export(to: file, as: .mp4)
            if await Self.verifyStandaloneVideo(file, expectedDuration: duration) { return file }
        } catch { }
        try? FileManager.default.removeItem(at: file)
        return nil
    }

    static func verifiedOfflineHLS(_ url: URL) async -> Bool {
        await offlineHLSFailure(url, attempts: 1) == nil
    }

    // AVFoundation may publish its persistent cache after task completion.
    // Reopen the *local* URL for each probe; never resolve remote media here.
    static func offlineHLSFailure(_ url: URL, attempts: Int, requiresVideo: Bool = false) async -> String? {
        var failure = "Unknown local asset error."
        for attempt in 0..<max(1, min(4, attempts)) {
            if Task.isCancelled { return "Verification cancelled." }
            if attempt > 0 {
                do { try await Task.sleep(for: .milliseconds(500 * attempt)) }
                catch { return "Verification cancelled." }
            }
            guard let reason = await inspectLocalHLS(url, requiresVideo: requiresVideo) else { return nil }
            // An offline cache may settle after completion, but rereading
            // the same protected asset cannot grant an offline license.
            if reason == OfflineHLSReadiness.protectedContentReason { return reason }
            failure = reason
        }
        return failure
    }

    private static func inspectLocalHLS(_ url: URL, requiresVideo: Bool) async -> String? {
        var directory: ObjCBool = false
        guard url.isFileURL else { return "The destination was not a local file URL." }
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) else {
            return "The system-managed package is missing."
        }
        guard directory.boolValue else { return "The destination is not an HLS package directory." }
        guard let size = await DownloadSizeReader.shared.bytes(at: url), size > 0 else {
            return "The local package contains no saved media bytes."
        }
        let asset = AVURLAsset(url: url)
        do {
            guard try await asset.load(.hasProtectedContent) == false else {
                return OfflineHLSReadiness.protectedContentReason
            }
            let playable = try await asset.load(.isPlayable)
            guard playable else { return "AVFoundation reports that the local asset is not playable." }
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0 else { return "The local asset has no valid duration." }
            guard let cache = asset.assetCache else { return "AVFoundation has not exposed a local asset cache." }
            guard cache.isPlayableOffline else { return "AVAssetCache reports that the video is not playable offline." }
            if requiresVideo {
                let tracks = try await asset.loadTracks(withMediaType: .video)
                guard !tracks.isEmpty else { return "The local package has no video track." }
            }
            for characteristic: AVMediaCharacteristic in [.audible, .visual] {
                if let group = try await asset.loadMediaSelectionGroup(for: characteristic),
                   !group.options.isEmpty && cache.mediaSelectionOptions(in: group).isEmpty {
                    return characteristic == .audible ? "No audio rendition is cached." : "No video rendition is cached."
                }
            }
            return Task.isCancelled ? "Verification cancelled." : nil
        } catch {
            let ns = error as NSError
            return "\(ns.localizedDescription) [\(ns.domain):\(ns.code)]"
        }
    }

    static func verifyStandaloneVideo(_ url: URL, expectedDuration: Double? = nil) async -> Bool {
        guard url.isFileURL, ["mp4", "m4v", "mov"].contains(url.pathExtension.lowercased()),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true,
              (try? await asset.load(.hasProtectedContent)) == false,
              let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty,
              let audioTracks = try? await asset.loadTracks(withMediaType: .audio),
              let duration = (try? await asset.load(.duration))?.seconds,
              duration.isFinite, duration > 0 else { return false }
        if let expectedDuration, abs(duration - expectedDuration) > max(2, expectedDuration * 0.03) { return false }
        // A QuickTime reference movie can have a local path but remote samples.
        // Require every audio and video track to store its samples inside this file.
        for track in tracks + audioTracks {
            guard (try? await track.load(.isSelfContained)) == true else { return false }
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 160)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)
        defer { generator.cancelAllCGImageGeneration() }
        for fraction in [0.02, 0.50, 0.95] {
            guard !Task.isCancelled,
                  let frame = try? await generator.image(at: CMTime(seconds: duration * fraction, preferredTimescale: 600)),
                  frame.image.width > 1, frame.image.height > 1 else { return false }
        }
        return true
    }

    private static func localMediaDimensions(_ url: URL, type: String?) async -> CGSize? {
        guard url.isFileURL else { return nil }
        if type == "image" || type == "gif" || ["jpg", "jpeg", "png", "webp", "gif", "avif", "heic"].contains(url.pathExtension.lowercased()) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
                  let height = properties[kCGImagePropertyPixelHeight] as? NSNumber else { return nil }
            let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            let w = width.doubleValue, h = height.doubleValue
            guard w.isFinite, h.isFinite, w > 0, h > 0 else { return nil }
            return (5...8).contains(orientation) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
        }
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), let track = tracks.first,
              let natural = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform) else { return nil }
        let rect = CGRect(origin: .zero, size: natural).applying(transform).standardized
        guard rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else { return nil }
        return rect.size
    }

    private func measureSize(_ key: String, at url: URL) async {
        guard let size = await DownloadSizeReader.shared.bytes(at: url),
              let record = records.first(where: { $0.key == key && $0.state == .complete && $0.localMediaPath == url.path }),
              record.fileSize != size else { return }
        update(key) { $0.fileSize = size }
    }
    private func cacheThumbnail(_ record: DownloadRecord) async {
        guard let url = NativeProviderAPI.mediaURL(record.thumbnailRemoteURL), let (data, response) = try? await URLSession.shared.data(from: url), (response as? HTTPURLResponse)?.statusCode == 200 else { return }
        guard records.first(where: { $0.key == record.key })?.createdAt == record.createdAt else { return }
        let dir = root.appendingPathComponent(Self.safeName(record.key))
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("thumbnail.jpg")
            try data.write(to: file, options: .atomic)
            update(record.key) { $0.thumbnailLocalPath = file.path }
        } catch { /* Missing artwork must not change the video transfer status. */ }
    }
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let key = downloadTask.taskDescription else { return }
        let taskID = downloadTask.taskIdentifier
        if let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 429, let host = response.url?.host {
            let deadline = NativeProviderAPI.retryDeadline(response)
            Task { @MainActor in
                await ProviderRequestGate.shared.block(host: host, until: deadline)
                guard self.matchesTransfer(key, taskID: taskID, isHLS: false),
                      let record = self.records.first(where: { $0.key == key }) else { return }
                self.tasks.removeValue(forKey: key)
                let provider = record.offlinePost?.providerKey ?? Provider(rawValue: record.provider.lowercased()) ?? .rule34
                self.update(key) { $0.state = .failed; $0.errorMessage = APIError.rateLimited(provider, deadline).localizedDescription }
            }
            return
        }
        do {
            let response = downloadTask.response as? HTTPURLResponse
            let handle = try FileHandle(forReadingFrom: location)
            let header = handle.readData(ofLength: 256)
            try? handle.close()
            let provider = Provider.identify(String(key.split(separator: ":", maxSplits: 1).first ?? ""))
            if let reason = DownloadResponseValidator.failure(response: response, header: header,
                                                              expectedVideo: provider == .hanime) {
                Task { @MainActor in
                    guard self.matchesTransfer(key, taskID: taskID, isHLS: false) else { return }
                    self.failedTransfer(key, reason: reason)
                }
                return
            }
            let dir = root.appendingPathComponent(Self.safeName(key))
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let ext = downloadTask.originalRequest?.url?.pathExtension ?? ""
            let file = dir.appendingPathComponent("media-" + UUID().uuidString + "." + (ext.isEmpty ? "mp4" : ext))
            // The temporary file disappears after this callback: move before dispatching to MainActor.
            try FileManager.default.moveItem(at: location, to: file)
            Task { @MainActor in
                guard self.matchesTransfer(key, taskID: taskID, isHLS: false) else {
                    try? FileManager.default.removeItem(at: file)
                    return
                }
                await self.finished(key, location: file)
            }
        } catch {
            let message = error.localizedDescription
            Task { @MainActor in
                guard self.matchesTransfer(key, taskID: taskID, isHLS: false) else { return }
                self.failedTransfer(key, reason: message)
            }
        }
    }
    /// Try a fresh authorized Hanime handshake at a lower stream quality.
    /// This starts another actual AVAssetDownloadTask, never a thumbnail transfer.
    private func retryHanimeStream(_ key: String, reason: String) -> Bool {
        guard let record = records.first(where: { $0.key == key }),
              Provider.identify(record.provider) == .hanime,
              record.state == .downloading,
              preparing[key] == nil, !verifying.contains(key),
              HanimeTransferRetryPolicy.canRetry(reason: reason, attempts: hanimeVariantAttempts[key] ?? 0) else { return false }
        let nextVariant = (hanimeVariantAttempts[key] ?? 0) + 1
        hanimeVariantAttempts[key] = nextVariant
        tasks.removeValue(forKey: key)?.cancel()
        progressGate.clear(key: key)
        update(key) {
            $0.state = .queued
            $0.progress = 0
            $0.localMediaPath = nil
            $0.errorMessage = "Retrying Hanime stream quality \(nextVariant + 1)…"
        }
        let post = Post(key: record.key, id: record.postID, provider: record.provider,
                        tags: record.tags, thumbUrl: record.thumbnailRemoteURL,
                        pageUrl: record.pageURL ?? "", type: "video")
        download(post, refreshSource: true, hanimeVariant: nextVariant)
        return true
    }
    private func failedTransfer(_ key: String, reason: String) {
        guard let record = records.first(where: { $0.key == key }),
              record.state == .downloading || record.state == .paused else { return }
        if retryHanimeStream(key, reason: reason) { return }
        tasks.removeValue(forKey: key)
        if record.provider.lowercased() == Provider.pornhub.rawValue,
           !refreshedPornhubTransfers.contains(key) {
            refreshedPornhubTransfers.insert(key)
            // The cached video URL may have expired or returned an HTML error
            // page. Resolve one fresh signed URL from the original post.
            retry(record)
        } else {
            update(key) { $0.state = .failed; $0.errorMessage = reason }
        }
    }
    nonisolated func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let key = downloadTask.taskDescription else { return }
        let value = totalBytesExpectedToWrite > 0 ? Double(totalBytesWritten) / Double(totalBytesExpectedToWrite) : 0
        guard progressGate.shouldPublish(key: key, progress: value) else { return }
        let taskID = downloadTask.taskIdentifier
        Task { @MainActor in self.reportProgress(key, taskID: taskID, isHLS: false,
            value: value,
            expectedBytes: totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil) }
    }
    nonisolated func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, willDownloadTo location: URL) {
        guard let key = assetDownloadTask.taskDescription else { return }
        let taskID = assetDownloadTask.taskIdentifier
        hlsLocations.store(location, taskID: taskID)
        // AVFoundation owns HLS .movpkg packages. Retain its destination as
        // soon as it is assigned, including across background relaunches.
        Task { @MainActor in
            guard self.matchesTransfer(key, taskID: taskID, isHLS: true) else { return }
            self.update(key) { $0.localMediaPath = location.path }
        }
    }
    nonisolated func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didFinishDownloadingTo location: URL) {
        // A location callback does not establish that the transfer succeeded.
        // Only didCompleteWithError(nil) can start verification.
        hlsLocations.store(location, taskID: assetDownloadTask.taskIdentifier)
    }
    nonisolated func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, didLoad timeRange: CMTimeRange, totalTimeRangesLoaded: [NSValue], timeRangeExpectedToLoad: CMTimeRange) {
        guard let key = assetDownloadTask.taskDescription else { return }
        let expected = timeRangeExpectedToLoad.duration.seconds
        let loaded = totalTimeRangesLoaded.reduce(0.0) { $0 + $1.timeRangeValue.duration.seconds }
        let value = expected.isFinite && expected > 0 ? min(1, loaded / expected) : 0
        guard progressGate.shouldPublish(key: key, progress: value) else { return }
        let taskID = assetDownloadTask.taskIdentifier
        Task { @MainActor in self.reportProgress(key, taskID: taskID, isHLS: true, value: value) }
    }
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let key = task.taskDescription else { return }
        let message = error.map { error in
            let ns = error as NSError
            return "\(ns.localizedDescription) [\(ns.domain):\(ns.code)]"
        }
        let taskID = task.taskIdentifier
        let isHLS = task is AVAssetDownloadTask
        let hlsLocation = isHLS ? hlsLocations.take(taskID: taskID) : nil
        Task { @MainActor in
            guard self.matchesTransfer(key, taskID: taskID, isHLS: isHLS) else { return }
            if let message {
                if self.retryHanimeStream(key, reason: message) { return }
                self.tasks.removeValue(forKey: key)
                self.update(key) { if $0.state != .cancelled { $0.state = .failed; $0.errorMessage = message } }
            } else if isHLS {
                guard let record = self.records.first(where: { $0.key == key }),
                      record.state == .downloading || record.state == .paused else { return }
                let destination = hlsLocation ?? record.localMediaPath.map { URL(fileURLWithPath: $0) }
                guard let destination else {
                    self.failedTransfer(key, reason: "HLS finished without a local video package.")
                    return
                }
                self.update(key) { $0.localMediaPath = destination.path }
                await self.finished(key, location: destination)
            }
        }
    }
    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let identifier = session.configuration.identifier else { return }
        Task { @MainActor in BackgroundDownloadEvents.complete(identifier) }
    }
}

enum HanimeTransferRetryPolicy {
    static func canRetry(reason: String, attempts: Int) -> Bool {
        guard attempts == 0 else { return false }
        let value = reason.lowercased()
        // Never repeat a denied, protected, rate-limited or invalid transfer.
        return !["403", "401", "429", "451", "forbidden", "unauthorized", "not authorized", "access denied", "verification", "protected", "not playable", "preview", "webpage", "not a playable", "offline"].contains {
            value.contains($0)
        }
    }
}

enum OfflineHLSReadiness {
    static let protectedContentReason = "Protected content requires a provider-supported offline entitlement."
    static let hanimeProtectedMessage = "This Hanime video is protected, and QuickTick has no offline license. Open the original on Hanime to watch it or check for a provider download option."

    static func isProtectedFailure(_ message: String?) -> Bool {
        guard let message else { return false }
        return message == hanimeProtectedMessage || message.hasSuffix(protectedContentReason)
    }

    static func isVerified(playable: Bool, duration: Double, cacheReady: Bool?) -> Bool {
        playable && duration.isFinite && duration > 0 && cacheReady == true
    }
}

enum DownloadSourcePolicy {
    static func advertisedHanimeMedia(for post: Post) -> ResolvedMedia? {
        guard post.providerKey == .hanime else { return nil }
        let media = ResolvedMedia(mediaUrl: post.mediaUrl, type: post.type)
        return (try? validate(media: media, for: post)) == nil ? nil : media
    }

    static func validate(media: ResolvedMedia, for post: Post) throws -> (url: URL, isHLS: Bool) {
        guard let url = URL(string: media.mediaUrl), url.scheme == "https" else {
            throw URLError(.badURL)
        }
        let fileType = url.pathExtension.lowercased()
        let isVideoFile = ["mp4", "m4v", "mov"].contains(fileType)
        // The URL suffix wins: a first-party MP4 under /hls/ is still a file.
        let isHLS = !isVideoFile && (fileType == "m3u8" || url.path.hasPrefix("/hls/") || media.type == "hls")
        let isHanimePlaylist = fileType == "m3u8" || (fileType.isEmpty && isHLS)
        if post.providerKey == .hanime {
            // An image can be a useful poster, but it must never be marked as
            // the completed offline video. Hanime requires first-party media.
            guard HanimeGeneratedAPI.permittedStreamURL(url),
                  isHanimePlaylist || ["mp4", "m4v"].contains(fileType) else {
                throw APIError.server("Hanime returned a preview instead of a video stream. Retry to resolve the HLS source.")
            }
        }
        return (url, isHLS)
    }
}

enum DownloadResponseValidator {
    static func invalidVideoPayload(_ header: Data) -> Bool {
        if header.isEmpty { return true }
        if header.starts(with: [0xFF, 0xD8, 0xFF]) ||
           header.starts(with: [0x89, 0x50, 0x4E, 0x47]) ||
           header.starts(with: Array("GIF8".utf8)) ||
           header.starts(with: Array("BM".utf8)) ||
           header.starts(with: [0x49, 0x49, 0x2A, 0x00]) ||
           header.starts(with: [0x4D, 0x4D, 0x00, 0x2A]) { return true }
        if header.count >= 12 {
            let magic = String(decoding: header.prefix(12), as: UTF8.self)
            if magic.hasPrefix("RIFF"), magic.hasSuffix("WEBP") { return true }
            if String(decoding: header[4..<8], as: UTF8.self) == "ftyp",
               ["avif", "avis", "heic", "heix", "mif1", "msf1"]
                .contains(String(decoding: header[8..<12], as: UTF8.self)) { return true }
        }
        let prefix = String(decoding: header, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return prefix.hasPrefix("#extm3u") || prefix.hasPrefix("<html") ||
            prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("{\"error\"") ||
            prefix.hasPrefix("{\"message\"")
    }

    static func failure(response: HTTPURLResponse?, header: Data, expectedVideo: Bool = false) -> String? {
        guard let response else { return "The download server returned no HTTP response." }
        guard (200..<300).contains(response.statusCode) else {
            return "The media server returned HTTP \(response.statusCode). The source may have expired or be unavailable in your region."
        }
        let mime = response.mimeType?.lowercased() ?? ""
        if expectedVideo && (mime.hasPrefix("image/") || mime.contains("mpegurl") ||
                             invalidVideoPayload(header)) {
            return "The media server returned a preview, playlist, or invalid payload rather than a video file."
        }
        let prefix = String(decoding: header, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if mime.contains("text/") || mime.contains("json") || mime.contains("html") ||
           prefix.hasPrefix("<html") || prefix.hasPrefix("<!doctype html") ||
           prefix.hasPrefix("{\"error\"") || prefix.hasPrefix("{\"message\"") {
            return "The server returned a webpage or error instead of a video file. Check provider access or retry."
        }
        return nil
    }
}

/// Persist references relative to the app's *current* container, not to its
/// replaceable /Containers/Data/Application/<UUID> absolute path. The in-memory
/// records always contain fully resolved file paths for playback and sharing.
struct DownloadPathStorage {
    private static let downloadsPrefix = "quicktick-downloads:"
    private static let containerPrefix = "quicktick-container:"

    let root: URL
    let container: URL

    // FileManager.homeDirectoryForCurrentUser is macOS-only. Documents is a
    // stable, sandbox-local directory on iOS; its parent is the data container.
    init(root: URL, container: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].deletingLastPathComponent()) {
        self.root = root.standardizedFileURL
        self.container = container.standardizedFileURL
    }

    func persist(_ record: DownloadRecord) -> DownloadRecord {
        var result = record
        result.localMediaPath = portable(record.localMediaPath)
        result.thumbnailLocalPath = portable(record.thumbnailLocalPath)
        return result
    }

    func restore(_ record: DownloadRecord) -> DownloadRecord {
        var result = record
        result.localMediaPath = resolve(record.localMediaPath, key: record.key, media: record.kind == .file)
        if record.kind == .hlsPackage,
           result.localMediaPath.map({ FileManager.default.fileExists(atPath: $0) }) != true,
           let data = record.hlsAssetBookmark {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale),
               url.isFileURL, relativePath(url.standardizedFileURL.path, inside: container.path) != nil,
               FileManager.default.fileExists(atPath: url.path) {
                result.localMediaPath = url.path
                if stale { result.hlsAssetBookmark = try? url.bookmarkData() }
            }
        }
        result.thumbnailLocalPath = resolve(record.thumbnailLocalPath, key: record.key, media: false, thumbnail: true)
        return result
    }

    private func portable(_ path: String?) -> String? {
        guard let path, path.hasPrefix("/") else { return path }
        let canonical = URL(fileURLWithPath: path).standardizedFileURL.path
        if let suffix = relativePath(canonical, inside: root.path) { return Self.downloadsPrefix + suffix }
        if let suffix = relativePath(canonical, inside: container.path) { return Self.containerPrefix + suffix }
        return path // Files outside this container must never be silently relocated.
    }

    private func resolve(_ path: String?, key: String, media: Bool, thumbnail: Bool = false) -> String? {
        guard let path else { return nil }
        if let relative = path.stripPrefix(Self.downloadsPrefix), let url = safeChild(relative, of: root) { return url.path }
        if let relative = path.stripPrefix(Self.containerPrefix), let url = safeChild(relative, of: container) { return url.path }
        if FileManager.default.fileExists(atPath: path) { return path }

        // Recover media and thumbnails from older catalogs that still point to
        // a *previous* app container UUID. Files stay under the same download key.
        let folder = root.appendingPathComponent(Self.safeName(key), isDirectory: true)
        if thumbnail {
            let candidate = folder.appendingPathComponent("thumbnail.jpg")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate.path }
        } else if media {
            let filename = URL(fileURLWithPath: path).lastPathComponent
            if filename.hasPrefix("media.") {
                let exact = folder.appendingPathComponent(filename)
                if FileManager.default.fileExists(atPath: exact.path) { return exact.path }
            }
            // Older builds may have saved a different media extension.
            if let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) {
                let candidates = names.filter { $0.hasPrefix("media.") }.sorted()
                if candidates.count == 1 { return folder.appendingPathComponent(candidates[0]).path }
            }
        }

        // AVAssetDownloadTask controls the location of HLS .movpkg packages.
        // Apple prohibits moving them into our download folder, so recover
        // their former container-relative location without touching the asset.
        if let relative = Self.previousContainerRelativePath(path),
           let candidate = safeChild(relative, of: container),
           FileManager.default.fileExists(atPath: candidate.path) { return candidate.path }
        return path // Keep the original reference if its file is genuinely absent.
    }

    private func relativePath(_ path: String, inside directory: String) -> String? {
        guard path.hasPrefix(directory + "/") else { return nil }
        return String(path.dropFirst(directory.count + 1))
    }

    private func safeChild(_ relative: String, of directory: URL) -> URL? {
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return directory.appendingPathComponent(relative)
    }

    private static func previousContainerRelativePath(_ path: String) -> String? {
        guard let range = path.range(of: "/Containers/Data/Application/") else { return nil }
        let suffix = path[range.upperBound...].split(separator: "/", omittingEmptySubsequences: false)
        guard suffix.count > 2, UUID(uuidString: String(suffix[0])) != nil else { return nil }
        let relative = suffix.dropFirst().joined(separator: "/")
        return relative.hasPrefix("Library/") || relative.hasPrefix("Documents/") ? relative : nil
    }

    private static func safeName(_ value: String) -> String {
        value.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
    }
}

private extension String {
    func stripPrefix(_ prefix: String) -> String? {
        hasPrefix(prefix) ? String(dropFirst(prefix.count)) : nil
    }
}

actor DownloadSizeReader {
    static let shared = DownloadSizeReader()
    func bytes(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]) else { return nil }
        if values.isDirectory != true { return values.fileSize.map { Int64($0) } }
        guard let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey]) else { return nil }
        var size: Int64 = 0
        for case let file as URL in files {
            if let value = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), value.isRegularFile == true { size += Int64(value.fileSize ?? 0) }
        }
        return size
    }
}
