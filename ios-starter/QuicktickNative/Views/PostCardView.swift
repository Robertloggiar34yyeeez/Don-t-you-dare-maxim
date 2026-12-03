import SwiftUI
import AVKit
import ImageIO
import QuartzCore
import Combine

struct PostCardView: View {
    @EnvironmentObject private var store: AppStore
    @AppStorage(VideoPlaybackPreferences.autoplayKey) private var autoplayVideos = true
    @AppStorage("quicktick-skip-video-intros-v1") private var skipVideoIntros = false
    @AppStorage("quicktick-skip-hhaven-intros-v1") private var skipHavenIntros = true
    @AppStorage(VideoIntroPolicy.hanimeSettingKey) private var skipHanimeIntros = true
    let post: Post
    var available = CGSize(width: 400, height: 800)
    var playbackTab = 0
    var offline = false
    var onDelete: (() -> Void)?
    // Home owns its full-image cover so feed refreshes cannot unmount it.
    // Other callers (Downloads/Favorites) retain their local presentation.
    var onOpenFullImage: (() -> Void)?
    @State private var comments = false
    @State private var resumeAfterComments = false
    @State private var tags = false
    @State private var hanimeBrowser = false
    @State private var havenBrowser = false
    @State private var pornhubBrowser = false
    @State private var creditedArtists: [String] = []
    @State private var fullImage = false
    @State private var readingManga = false
    @State private var pendingVideoFullscreen = false
    @State private var player: AVPlayer?
    @State private var gifURL: URL?
    @State private var measuredHomeSize: CGSize?
    @State private var ready = false
    private var shouldSkipIntro: Bool {
        !offline && VideoIntroPolicy.enabled(provider: post.provider, pornhub: skipVideoIntros,
                                 haven: skipHavenIntros, hanime: skipHanimeIntros)
    }
    @State private var introReady = true
    @State private var manualPlaybackRequested = false
    @State private var playing = false
    @State private var preparing = false
    @State private var playbackError: String?
    @State private var mediaStreamRetry = 0
    @State private var watchSeconds = 0.0
    @State private var completion = 0.0
    @State private var showLikeHeart = false
    @State private var likeHeartSequence = 0
    private var playbackOwner: String { offline ? "downloads" : (playbackTab == 2 ? "favorites" : "home") }
    private var fullBleed: Bool { playbackTab == 0 && !offline }
    private var isWebsitePost: Bool { post.providerKey == .hhaven && post.type.lowercased() == "web" }
    private var cardRadius: CGFloat { fullBleed && !AppTheme.isDeSlopified ? 0 : AppTheme.cardRadius }
    private var mediaSize: CGSize {
        let kind = post.type.lowercased()
        let defaultAspect: CGFloat = kind == "video" || kind == "web" ? 16 / 9 : (kind == "gif" ? 1 : 4 / 3)
        if fullBleed {
            // Reserve bounds from catalog metadata where available. For posts
            // without dimensions, replace the placeholder with the first
            // measured size, then retain it through playback/tab changes.
            let source = post.nativeSize ?? measuredHomeSize
            return MediaSizing.feedCard(aspect: source.map { $0.width / $0.height } ?? defaultAspect,
                                        available: available, isStillImage: kind == "image")
        }
        let aspect = (post.nativeSize.map {
            !offline && kind == "image" && $0.height > $0.width * 4
                ? CGFloat(2) / 3 : $0.width / $0.height
        }) ?? defaultAspect
        return MediaSizing.size(native: post.nativeSize, aspect: aspect, available: available)
    }
    private func noteHomeMediaSize(_ size: CGSize) {
        guard fullBleed, post.nativeSize == nil, measuredHomeSize == nil,
              size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        measuredHomeSize = size
    }
    private var playbackTaskID: String {
        "\(store.inlinePlaybackID ?? ""): \(store.pausedPlaybackID ?? ""): \(store.isForeground): \(store.isStudioPresented): \(store.activeTab): \(offline ? "offline" : store.feedRevision.uuidString):\(store.isManualVisualScanRunning):\(autoplayVideos):\(skipVideoIntros):\(skipHavenIntros):\(skipHanimeIntros):\(mediaStreamRetry):\(manualPlaybackRequested)"
    }

    var body: some View {
        cardPlayback
    }

    private var cardActions: some View {
        cardContent
            .contextMenu {
                ForEach(creditedArtists.prefix(3), id: \.self) { artist in
                    Button {
                        store.preferArtist(artist, from: post)
                    } label: {
                        Label("More from \(artist.replacingOccurrences(of: "_", with: " "))", systemImage: "paintbrush.pointed.fill")
                    }
                }
            }
            .task(id: "artists:\(post.stableID)") {
                guard post.providerKey == .rule34 else {
                    creditedArtists = ArtistAttribution.credited(in: post)
                    return
                }
                let taxonomy = await store.visual.metadataTaxonomy()
                guard !Task.isCancelled else { return }
                creditedArtists = ArtistAttribution.credited(in: post, taxonomy: taxonomy)
            }
            .sensoryFeedback(.selection, trigger: store.favorites[post.stableID] != nil)
    }

    private var cardPresentations: some View {
        cardActions
            .sheet(isPresented: $comments) { CommentsView(post: post) }
            .sheet(isPresented: $tags) { PostTagsView(post: post) }
            .fullScreenCover(isPresented: $hanimeBrowser) {
                if let url = HanimeGeneratedAPI.watchURL(for: post) {
                    SourceWebsiteView(url: url).ignoresSafeArea()
                }
            }
            .sheet(isPresented: $havenBrowser) {
                if let url = URL(string: post.pageUrl) { SourceWebsiteView(url: url).ignoresSafeArea() }
            }
            .sheet(isPresented: $pornhubBrowser) {
                if let url = URL(string: post.pageUrl) { SourceWebsiteView(url: url).ignoresSafeArea() }
            }
            .fullScreenCover(isPresented: $fullImage) { FullComicView(url: post.mediaUrl.isEmpty ? post.cardPreviewURL : post.mediaUrl,
                previewURL: post.cardPreviewURL) }
            .fullScreenCover(isPresented: $readingManga) {
                MangaReaderView(post: post).environmentObject(store)
            }
            .fullScreenCover(isPresented: Binding(
                get: { store.fullScreenPlaybackID == post.stableID },
                set: { if !$0 { store.fullScreenPlaybackID = nil } }
            ), onDismiss: {
                if store.isForeground, store.activeTab == playbackTab,
                   store.pausedPlaybackID != post.stableID,
                   (autoplayVideos || manualPlaybackRequested) { player?.play() }
            }) {
                if let player {
                    FullScreenVideoView(player: player, postID: post.stableID,
                                        exportURL: offline ? DownloadExporter.localFileURL(post.mediaUrl) : nil) {
                        store.fullScreenPlaybackID = nil
                    }
                }
            }
    }

    private var cardPlaybackLifecycle: some View {
        cardPresentations
            .task(id: playbackTaskID) { await reconcilePlayback() }
            .onDisappear {
                // Home visibility owns the active ID. A delayed disappearance
                // from the outgoing tab must not clear a reactivated Home post.
                if store.fullScreenPlaybackID != post.stableID,
                   playbackTab != 0 || store.activeTab != playbackTab || store.inlinePlaybackID != post.stableID { stopPlayback() }
            }
            // An inactive card has no player and must not receive synthetic
            // Just() emissions whenever its parent recomputes during scroll.
            .onReceive((player?.publisher(for: \.timeControlStatus).eraseToAnyPublisher()) ?? Empty<AVPlayer.TimeControlStatus, Never>(completeImmediately: false).eraseToAnyPublisher()) { playing = $0 == .playing }
            .onReceive(presentationSizes) { size in noteHomeMediaSize(size) }
            .onReceive((player?.currentItem?.publisher(for: \.status).eraseToAnyPublisher()) ?? Empty<AVPlayerItem.Status, Never>(completeImmediately: false).eraseToAnyPublisher()) { status in
                if status == .failed {
                    playing = false
                    store.players.release(post.stableID)
                    if !offline,
                       mediaStreamRetry < (post.providerKey == .hanime ? 2 : 1),
                       store.inlinePlaybackID == post.stableID {
                        // A short-lived signed playlist may expire between
                        // prewarming and the first frame. Retry once with a
                        // fresh handshake rather than keeping a dead player.
                        mediaStreamRetry += 1
                        player = nil; ready = false
                        playbackError = nil
                    } else {
                        playbackError = player?.currentItem?.error?.localizedDescription ?? "Video unavailable. Tap Play to retry."
                    }
                }
            }
    }

    private var presentationSizes: AnyPublisher<CGSize, Never> {
        guard let item = player?.currentItem else {
            return Empty<CGSize, Never>(completeImmediately: false).eraseToAnyPublisher()
        }
        return item.publisher(for: \AVPlayerItem.presentationSize).eraseToAnyPublisher()
    }

    private var cardPlayback: some View {
        cardPlaybackLifecycle
            .onChange(of: comments) { _, shown in
                if shown {
                    resumeAfterComments = store.pausedPlaybackID != post.stableID &&
                        (autoplayVideos || manualPlaybackRequested)
                    store.pausedPlaybackID = post.stableID
                    store.players.pause(post.stableID)
                } else {
                    if resumeAfterComments, store.pausedPlaybackID == post.stableID,
                       store.inlinePlaybackID == post.stableID, store.activeTab == playbackTab,
                       store.isForeground {
                        store.pausedPlaybackID = nil
                        player?.play()
                    }
                    resumeAfterComments = false
                }
            }
            .onChange(of: fullImage) { _, shown in if shown { store.players.pauseAll() } }
            .onChange(of: player != nil && introReady) { _, isPlayable in
                guard isPlayable, pendingVideoFullscreen, store.activeTab == playbackTab else { return }
                pendingVideoFullscreen = false
                store.fullScreenPlaybackID = post.stableID
            }
            .onDisappear { pendingVideoFullscreen = false }
            .onChange(of: store.muted) { _, value in player?.isMuted = value }
            .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { note in
                guard let item = note.object as? AVPlayerItem, item === player?.currentItem else { return }
                if store.inlinePlaybackID == post.stableID, store.activeTab == 0, store.isForeground {
                    store.recordComplete(post); store.recordReplay(post)
                    let length = player?.currentItem?.duration.seconds ?? 0
                    let start = VideoIntroPolicy.startTime(duration: length, enabled: shouldSkipIntro, provider: post.provider)
                    player?.seek(to: CMTime(seconds: start, preferredTimescale: 600))
                    if store.pausedPlaybackID != post.stableID,
                       (autoplayVideos || manualPlaybackRequested) { player?.play() }
                }
            }
    }

    private func reconcilePlayback() async {
                // Images, comics and audio cards have no inline
                // video player to reconcile on each global playback change.
                guard !Task.isCancelled else { return }
                guard post.isImmersiveMedia else { stopPlayback(); return }
                guard store.inlinePlaybackID == post.stableID, store.activeTab == playbackTab, store.isForeground, !store.isStudioPresented, !store.isManualVisualScanRunning else { stopPlayback(); return }
                guard autoplayVideos || manualPlaybackRequested else { stopPlayback(); return }
                // Erome Home shows unresolved album summaries. Autoplaying
                // them performs an album HTML fetch (and sometimes WebKit)
                // every time the user scrolls past. Explicit Play still works.
                guard !post.isUnresolvedEromePreview || manualPlaybackRequested else {
                    stopPlayback(); return
                }
                // Autoplay is optional during a fast Home swipe. Wait for a
                // stable candidate before opening a stream; explicit Play and
                // Immersive playback remain immediate.
                if playbackTab == 0 && !manualPlaybackRequested {
                    do { try await Task.sleep(for: .milliseconds(230)) } catch { return }
                    guard !Task.isCancelled, store.inlinePlaybackID == post.stableID,
                          store.activeTab == playbackTab, store.isForeground,
                          !store.isManualVisualScanRunning else { return }
                }
                await preparePlayback()
            }

    private var cardContent: some View {
        VStack(spacing: 0) {
            media.frame(width: mediaSize.width, height: mediaSize.height).clipped().contentShape(Rectangle())
                .background {
                    if playbackTab == 0 || playbackTab == 2 {
                        GeometryReader { geometry in
                            Color.clear.preference(key: HomeVisibleFrames.self, value: [post.stableID: geometry.frame(in: .named("home-viewport"))])
                        }
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("post-media-\(post.stableID)")
            if let playbackError {
                VStack(spacing: 8) {
                    Text(playbackError).font(.caption).foregroundStyle(.orange)
                    if !offline, HanimeGeneratedAPI.watchURL(for: post) != nil {
                        Button {
                            pendingVideoFullscreen = false
                            store.players.pause(post.stableID, owner: playbackOwner)
                            hanimeBrowser = true
                        } label: {
                            Label("Open original player", systemImage: "play.rectangle")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 46)
                        }.buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("hanime-web-playback")
                    }
                    if post.providerKey == .hhaven,
                       let url = URL(string: post.pageUrl),
                       url.scheme == "https",
                       ["hentaihaven.xxx", "www.hentaihaven.xxx"].contains(url.host?.lowercased() ?? "") {
                        Button { havenBrowser = true } label: {
                            Label("Watch in QuickTick browser", systemImage: "play.rectangle.on.rectangle")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 14).frame(minHeight: 38)
                                .background(AppTheme.elevatedSurface, in: Capsule())
                        }
                    }
                    if post.providerKey == .pornhub,
                       let source = URL(string: post.pageUrl), source.scheme == "https",
                       ["pornhub.com", "www.pornhub.com"].contains(source.host?.lowercased() ?? "") {
                        Button { pornhubBrowser = true } label: {
                            Label("Open original in QuickTick browser", systemImage: "safari")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 14).frame(minHeight: 44)
                                .background(AppTheme.elevatedSurface, in: Capsule())
                        }
                    }
                }.padding(8)
            }
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Circle().fill(AppTheme.accent).frame(width: 6, height: 6)
                    Text(post.provider.uppercased())
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .tracking(1.4).foregroundStyle(.white.opacity(0.85))
                    Text("·").foregroundStyle(AppTheme.secondaryLabel)
                    Text(post.isAudio ? "Audio" : (post.isImmersiveMedia ? "Motion" : "Image"))
                        .font(.caption).foregroundStyle(AppTheme.secondaryLabel)
                    Spacer()
                    Button { tags = true } label: {
                        Label("Tags", systemImage: "number")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.78))
                            .padding(.horizontal, 11)
                            .frame(minHeight: 44)
                            .background(.white.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(QuicktickPressStyle())
                    .accessibilityLabel("View tags")
                }
                if let title = post.displayTitle {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 3)
                        .accessibilityIdentifier("post-title-\(post.stableID)")
                }
                HStack(spacing: 0) {
                    if offline {
                        if let onDelete { ActionIcon(title: "Delete", symbol: "trash", action: onDelete) }
                    } else {
                    ActionIcon(title: "Like", symbol: store.favorites[post.stableID] == nil ? "heart" : "heart.fill", selected: store.favorites[post.stableID] != nil) { store.toggleFavorite(post) }
                    ActionIcon(title: "Less", symbol: "hand.thumbsdown") { store.less(post) }
                        .accessibilityIdentifier("dislike-\(post.stableID)")
                    if post.providerKey != .nhentai { FeedDownloadControl(manager: store.downloads, post: post) }
                    ActionIcon(title: "Comments", symbol: "bubble.left") { comments = true }
                    }
                }
            }
            .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 7)
            .background(AppTheme.navigationSurface)
        }.frame(width: mediaSize.width).background(AppTheme.surface, in: RoundedRectangle(cornerRadius: cardRadius))
            .clipShape(RoundedRectangle(cornerRadius: cardRadius))
            .overlay(RoundedRectangle(cornerRadius: cardRadius).stroke(.white.opacity(0.07), lineWidth: 1))
    }

    @ViewBuilder private var media: some View {
        Group {
            if post.isAudio {
                ZStack {
                    AppTheme.gradient.opacity(0.20)
                    VStack(spacing: 10) {
                        Image(systemName: "waveform")
                            .font(.system(size: 44, weight: .light))
                            .foregroundStyle(AppTheme.accent)
                        Text(post.caption?.isEmpty == false ? (post.caption ?? "Audio") : "Audio")
                            .font(.headline).foregroundStyle(.white)
                            .lineLimit(2).multilineTextAlignment(.center)
                        Text(post.creator ?? post.provider)
                            .font(.caption).foregroundStyle(AppTheme.secondaryLabel)
                            .lineLimit(1)
                    }.padding()
                }
            } else if let player, store.fullScreenPlaybackID != post.stableID {
                ZStack {
                    PosterView(post: post) { store.notePreviewFingerprint(post, hash: $0.perceptualHash) }
                    // Size the player to the card, then let AVPlayerLayer fit
                    // the stream *inside* it without cropping the video.
                    NativePlayerSurface(player: player, fill: false, ready: $ready)
                        .frame(width: mediaSize.width, height: mediaSize.height)
                        .opacity(ready && introReady ? 1 : 0)
                }.frame(width: mediaSize.width, height: mediaSize.height).clipped()
            } else if let gifURL {
                AnimatedGIFSurface(url: gifURL, playing: playing, naturalAspect: true,
                                   onSize: noteHomeMediaSize)
            } else if post.type.lowercased() == "image" {
                // The source image remains available for full-screen viewing.
                // A 3x card decode produced ~16 MB textures on iPad and
                // evicted adjacent previews from the shared 32 MB cache.
                CachedMediaImage(url: post.cardPreviewURL, preview: post.previewUrl == post.cardPreviewURL ? post.thumbUrl : post.previewUrl,
                                 pixels: min(1280, Int((fullBleed ? available.width : mediaSize.width) * 2)),
                                 comic: true, fill: !offline && !fullBleed,
                                 onPrimaryDecoded: { decoded in
                    // The decoded image reflects EXIF rotation. For a comic,
                    // use the strip's native dimensions to classify its preview.
                    noteHomeMediaSize(decoded.comic ? decoded.nativeSize
                        : CGSize(width: decoded.image.width, height: decoded.image.height))
                }) { decoded in
                    store.notePreviewFingerprint(post, hash: decoded.perceptualHash)
                }
            } else { PosterView(post: post) { store.notePreviewFingerprint(post, hash: $0.perceptualHash) } }
        }
        .frame(width: mediaSize.width, height: mediaSize.height)
        .allowsHitTesting(false)
        .overlay {
            if post.isAudio {
                Button { store.audio.toggle(post) } label: {
                    Color.clear.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play or pause audio")
            } else if fullBleed {
                // Keep the full-bleed media discoverable as an actual button
                // for VoiceOver and UI automation. The exclusive gesture keeps
                // double-tap Like distinct from single-tap fullscreen.
                Button(action: openMediaFullscreen) {
                    Color.clear.contentShape(Rectangle())
                }
                    .buttonStyle(.plain)
                    .gesture(TapGesture(count: 2).exclusively(before: TapGesture(count: 1)).onEnded { result in
                        switch result {
                        case .first:
                            if store.favorites[post.stableID] == nil { store.toggleFavorite(post) }
                            likeHeartSequence += 1
                            let sequence = likeHeartSequence
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.65)) { showLikeHeart = true }
                            Task {
                                try? await Task.sleep(for: .milliseconds(650))
                                guard sequence == likeHeartSequence else { return }
                                withAnimation(.easeOut(duration: 0.25)) { showLikeHeart = false }
                            }
                        case .second:
                            openMediaFullscreen()
                        }
                    })
                    .accessibilityLabel("Open full screen \(post.type.lowercased() == "video" ? "video" : "image")")
                    .accessibilityHint("Double tap the media to like")
                    .accessibilityIdentifier("fullscreen-\(post.stableID)")
            } else if post.type.lowercased() == "video" || isWebsitePost {
                Button {
                    openMediaFullscreen()
                } label: {
                    Color.clear.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open full screen video")
                .accessibilityIdentifier("fullscreen-\(post.stableID)")
            } else if !post.isImmersiveMedia {
                Color.clear.contentShape(Rectangle()).onTapGesture { openMediaFullscreen() }
            }
        }
        .overlay {
            if showLikeHeart {
                Image(systemName: "heart.fill")
                    .font(.system(size: 85, weight: .bold))
                    .foregroundStyle(.white)
                    .shadow(color: AppTheme.accent.opacity(0.8), radius: 22)
                    .transition(.scale(scale: 0.45).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .contentShape(Rectangle())
        .overlay(alignment: .topTrailing) {
            if post.type.lowercased() == "video", let player,
               store.activeTab == playbackTab, store.pipPostID != post.stableID {
                Button { store.beginFloatingVideo(post: post, source: player) } label: {
                    Image(systemName: "pip.enter")
                        .font(.system(size: 17, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 14))
                }
                .buttonStyle(.plain)
                .padding(10)
                .accessibilityLabel("Play in floating window")
                .accessibilityIdentifier("pip-\(post.stableID)")
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if post.isAudio {
                AudioPostPlayButton(audio: store.audio, post: post)
                    .padding(10)
            } else if post.isImmersiveMedia {
                Button {
                    if playbackError != nil {
                        store.players.release(post.stableID)
                        player = nil; ready = false; playbackError = nil
                        mediaStreamRetry += 1
                        manualPlaybackRequested = true
                        store.pausedPlaybackID = nil
                        store.inlinePlaybackID = post.stableID
                    } else if !autoplayVideos && !manualPlaybackRequested {
                        manualPlaybackRequested = true
                        store.pausedPlaybackID = nil
                        store.inlinePlaybackID = post.stableID
                    } else if store.inlinePlaybackID == post.stableID {
                        store.pausedPlaybackID = store.pausedPlaybackID == post.stableID ? nil : post.stableID
                    } else { store.inlinePlaybackID = post.stableID }
                } label: {
                    HStack(spacing: 8) {
                        if preparing { InfinityLoader(size: 24) } else { Image(systemName: playing ? "pause.fill" : "play.fill") }
                        Text(playing ? "Pause" : "Play")
                    }.font(.subheadline.weight(.semibold)).padding(12).frame(minHeight: 44).background(.ultraThinMaterial, in: Capsule())
                }.disabled(preparing).buttonStyle(.plain).padding(10)
                    .accessibilityIdentifier("inline-play-\(post.stableID)")
                    .accessibilityLabel(playing ? "Pause media" : "Play media")
                    .accessibilityValue(playing ? "Playing" : "Paused")
            } else {
                Button { openMediaFullscreen() } label: {
                    Label(post.providerKey == .nhentai ? "Read manga" : "View full", systemImage: post.providerKey == .nhentai ? "book.fill" : "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold)).padding(12).background(.ultraThinMaterial, in: Capsule())
                }.buttonStyle(.plain).padding(10).accessibilityLabel("View full image")
            }
        }
    }

    private func openMediaFullscreen() {
        if post.providerKey == .nhentai { readingManga = true; return }
        if post.type.lowercased() == "video" || isWebsitePost {
            if player != nil && introReady { store.fullScreenPlaybackID = post.stableID }
            else {
                pendingVideoFullscreen = true
                if player == nil {
                    manualPlaybackRequested = true
                    store.pausedPlaybackID = nil
                    store.inlinePlaybackID = post.stableID
                }
            }
        } else if let onOpenFullImage {
            onOpenFullImage()
        } else {
            fullImage = true
        }
    }
    private func preparePlayback() async {
        preparing = true; playbackError = nil; playing = false
        defer { preparing = false; reportWatch() }
        do {
            let resolved: ResolvedMedia
            if offline {
                guard let local = URL(string: post.mediaUrl), local.isFileURL, FileManager.default.fileExists(atPath: local.path) else { throw APIError.server("Downloaded file is missing.") }
                resolved = ResolvedMedia(mediaUrl: post.mediaUrl, type: post.type)
            } else { resolved = try await store.resolver.resolve(post,
                refresh: mediaStreamRetry > 0,
                hanimeVariant: post.providerKey == .hanime ? min(2, mediaStreamRetry) : 0) }
            guard !Task.isCancelled, store.inlinePlaybackID == post.stableID, store.activeTab == playbackTab, store.isForeground, let url = URL(string: resolved.mediaUrl) else { return }
            if post.type.lowercased() == "gif" {
                gifURL = url; playing = store.pausedPlaybackID != post.stableID; preparing = false
                if playing, store.activeTab == 0 { store.recordImpression(post) }
                while !Task.isCancelled, store.inlinePlaybackID == post.stableID, store.activeTab == playbackTab, store.isForeground {
                    do { try await Task.sleep(for: .seconds(1)) } catch { break }
                    if playing, store.activeTab == 0 { watchSeconds += 1; if watchSeconds >= 10 { reportWatch() } }
                }
                return
            }
            if offline {
                try await store.players.prepareLocalPlayback(key: post.stableID, url: url)
                guard !Task.isCancelled, store.inlinePlaybackID == post.stableID,
                      store.activeTab == playbackTab, store.isForeground else { return }
            }
            let p: AVPlayer
            if store.pausedPlaybackID == post.stableID {
                p = store.players.player(for: post.stableID, url: url); p.pause()
                introReady = true
            } else {
                introReady = !shouldSkipIntro
                p = store.players.activate(key: post.stableID, url: url, muted: store.muted, owner: playbackOwner) {
                    introReady = true
                }
            }
            player = p; preparing = false
            if store.pausedPlaybackID != post.stableID, store.activeTab == 0 { store.recordImpression(post) }
            while !Task.isCancelled, store.inlinePlaybackID == post.stableID, store.activeTab == playbackTab, store.isForeground {
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
                if p.timeControlStatus == .playing, store.activeTab == 0 {
                    watchSeconds += 1
                    let length = p.currentItem?.duration.seconds ?? 0
                    if length.isFinite, length > 0 { completion = min(1,max(0,p.currentTime().seconds / length)) }
                    if watchSeconds >= 10 { reportWatch() }
                }
            }
        } catch { if !Task.isCancelled {
            playbackError = offline ? "Local playback failed. Restore the saved file. " + error.localizedDescription : error.localizedDescription
            playing = false
        } }
    }
    private func reportWatch() {
        if watchSeconds >= 2 { store.recordWatch(post, seconds: watchSeconds, completion: completion) }
        watchSeconds = 0
    }
    private func stopPlayback() {
        guard player != nil || gifURL != nil || ready || !introReady || playing || manualPlaybackRequested
                || store.players.activeKey == post.stableID else { return }
        store.players.pause(post.stableID, owner: playbackOwner)
        player = nil; gifURL = nil; ready = false; introReady = true; playing = false
        manualPlaybackRequested = false
    }
}

/// Keep media cards independent of per-byte transfer progress. The button
/// only needs state transitions, which the manager publishes separately.
private struct FeedDownloadControl: View {
    let manager: DownloadManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    let post: Post
    @State private var taps = 0
    @State private var status: DownloadState?
    @State private var statusLoaded = false
    @State private var protectedOffline = false
    @State private var showOfflineLimit = false
    @State private var showWebsiteDownload = false
    private var record: DownloadRecord? { manager.records.first { $0.key == post.stableID } }
    private var currentState: DownloadState? {
        statusLoaded ? status : record?.state
    }
    private var working: Bool { currentState == .queued || currentState == .downloading }
    private var saved: Bool { currentState == .complete }
    private var failed: Bool { currentState == .failed || currentState == .cancelled }

    private func syncStatus() {
        let current = record
        if !statusLoaded || current?.state != status { status = current?.state }
        let blocked = current?.isHanimeProtectedOfflineFailure == true
        if blocked != protectedOffline { protectedOffline = blocked }
        statusLoaded = true
    }

    var body: some View {
        Button {
            taps += 1
            // Resolve the current record on tap; a card can scroll offscreen
            // and return after a background transfer changes state.
            let record = self.record
            if HanimeGeneratedAPI.watchURL(for: post) != nil,
               record == nil || record?.state == .failed || record?.state == .cancelled {
                showWebsiteDownload = true
            } else if record?.isHanimeProtectedOfflineFailure == true { showOfflineLimit = true }
            else if let record, record.state == .paused { manager.resume(record) }
            else if let record, (record.state == .failed || record.state == .cancelled) { manager.retry(record) }
            else if record?.state != .queued && record?.state != .downloading && record?.state != .complete {
                manager.download(post)
            }
        } label: {
            Group {
                if working { InfinityLoader(size: 22) }
                else {
                    Image(systemName: protectedOffline ? "lock" : (saved ? "checkmark" : failed ? "arrow.clockwise" : "arrow.down.to.line"))
                        .font(.system(size: 20, weight: .semibold))
                        .symbolEffect(.bounce, value: taps)
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(saved ? AppTheme.accent : .white.opacity(0.9))
            .frame(width: 42, height: 42)
            .background(saved ? AppTheme.accent.opacity(0.16) : .white.opacity(0.065), in: Circle())
            .overlay(Circle().strokeBorder(saved ? AppTheme.accent.opacity(0.42) : .white.opacity(0.11), lineWidth: 1))
            .frame(maxWidth: .infinity, minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(QuicktickPressStyle())
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: working)
        .sensoryFeedback(.selection, trigger: taps)
        .accessibilityLabel("Download")
        .accessibilityValue(protectedOffline ? "Offline license unavailable"
                            : (working ? "Downloading" : saved ? "Saved" : failed ? "Failed" : "Not downloaded"))
        .accessibilityIdentifier("card-download-\(post.stableID)")
        .onAppear(perform: syncStatus)
        .onReceive(manager.catalogDidChange) { syncStatus() }
        .sheet(isPresented: $showWebsiteDownload) {
            HanimeWebsiteDownloadSheet(manager: manager, post: post)
        }
        .alert("Offline download unavailable", isPresented: $showOfflineLimit) {
            if let url = record?.hanimeSourceURL { Button("Open Hanime") { openURL(url) } }
            Button("OK", role: .cancel) {}
        } message: { Text(OfflineHLSReadiness.hanimeProtectedMessage) }
    }
}

private struct FullScreenVideoView: View {
    @EnvironmentObject private var store: AppStore
    @AppStorage(VideoPlaybackPreferences.autoplayKey) private var autoplayVideos = true
    @AppStorage(FullscreenSeekPolicy.settingKey) private var doubleTapSeconds = 10
    @State private var seekFeedbackForward: Bool?
    @State private var seekFeedbackSequence = 0
    @State private var lastDoubleTapTarget: Double?
    @State private var lastDoubleTapAt = Date.distantPast
    let player: AVPlayer
    let postID: String
    let exportURL: URL?
    let onClose: () -> Void
    var body: some View {
        FullScreenPlayerController(player: player, onSwipeDown: {
            store.pausedPlaybackID = player.timeControlStatus == .paused ? postID : nil
            onClose()
        }, onDoubleTap: { forward in
            seekByDoubleTap(forward: forward)
        }).ignoresSafeArea()
            .overlay {
                if let forward = seekFeedbackForward {
                    HStack {
                        if forward { Spacer(minLength: 0) }
                        VStack(spacing: 6) {
                            Image(systemName: forward ? "goforward" : "gobackward")
                                .font(.system(size: 36, weight: .semibold))
                            Text("\(forward ? "+" : "−")\(doubleTapSeconds)s")
                                .font(.headline.weight(.bold))
                        }
                        .foregroundStyle(.white)
                        .padding(20)
                        .background(.black.opacity(0.55), in: Capsule())
                        .frame(maxWidth: .infinity)
                        if !forward { Spacer(minLength: 0) }
                    }
                    .padding(.horizontal, 14)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                    .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topTrailing) {
                HStack(spacing: 10) {
                    if let exportURL {
                        Button { DownloadExporter.share([exportURL]) } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 19, weight: .semibold))
                                .frame(width: 48, height: 48).background(.black.opacity(0.7), in: Circle())
                        }
                        .accessibilityLabel("Share downloaded video")
                        .accessibilityIdentifier("fullscreen-download-share")
                    }
                    Button {
                        store.pausedPlaybackID = player.timeControlStatus == .paused ? postID : nil
                        onClose()
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 20, weight: .bold))
                            .frame(width: 48, height: 48).background(.black.opacity(0.7), in: Circle())
                    }.accessibilityLabel("Close full screen video")
                }.buttonStyle(.plain).foregroundStyle(.white).padding(12)
            }
            .background(.black)
            .quicktickEdgeBack {
                store.pausedPlaybackID = player.timeControlStatus == .paused ? postID : nil
                onClose()
            }
            .onReceive(player.publisher(for: \.timeControlStatus)) { status in
                guard store.isForeground, store.fullScreenPlaybackID == postID else { return }
                if status == .playing { store.pausedPlaybackID = nil }
                else if status == .paused { store.pausedPlaybackID = postID }
            }
            .onChange(of: store.isForeground) { _, foreground in
                if foreground, autoplayVideos, store.pausedPlaybackID != postID { player.play() }
            }
    }

    private func seekByDoubleTap(forward: Bool) {
        let duration = player.currentItem?.duration.seconds ?? .nan
        let current = Date().timeIntervalSince(lastDoubleTapAt) < 1.5
            ? (lastDoubleTapTarget ?? player.currentTime().seconds)
            : player.currentTime().seconds
        guard let target = FullscreenSeekPolicy.target(
            current: current, duration: duration,
            forward: forward, interval: doubleTapSeconds) else { return }
        lastDoubleTapTarget = target
        lastDoubleTapAt = .now
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
        seekFeedbackSequence += 1
        let sequence = seekFeedbackSequence
        withAnimation(.easeOut(duration: 0.12)) { seekFeedbackForward = forward }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(720))
            guard seekFeedbackSequence == sequence else { return }
            withAnimation(.easeOut(duration: 0.16)) { seekFeedbackForward = nil }
        }
    }
}

// Attach the gesture to the native UIKit player rather than an overlay:
// AVPlayerViewController intercepts drags before SwiftUI's overlay sees them.
private final class FullscreenSwipeDownHandler: NSObject, UIGestureRecognizerDelegate {
    var onExit: () -> Void
    var onDoubleTap: ((Bool) -> Void)?
    private var didExit = false
    init(onExit: @escaping () -> Void) { self.onExit = onExit }

    func install(on view: UIView, addSwipe: Bool = false) {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(didPan(_:)))
        pan.delegate = self
        pan.cancelsTouchesInView = false
        view.addGestureRecognizer(pan)
        if addSwipe {
            // AVKit uses internal gesture recognizers and occasionally prevents
            // our pan from ending. A simultaneous downward swipe is the fallback.
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(didSwipe(_:)))
            swipe.direction = .down
            swipe.cancelsTouchesInView = false
            swipe.delegate = self
            view.addGestureRecognizer(swipe)
        }
    }
    func installDoubleTap(on view: UIView) {
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(didDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delegate = self
        view.addGestureRecognizer(doubleTap)
    }
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let view = gestureRecognizer.view else { return false }
        if let tap = gestureRecognizer as? UITapGestureRecognizer {
            let x = tap.location(in: view).x
            return x <= view.bounds.width * 0.44 || x >= view.bounds.width * 0.56
        }
        if gestureRecognizer is UISwipeGestureRecognizer { return !(view is ComicScrollView) }
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
        let velocity = pan.velocity(in: view)
        // Do not interfere with AVKit's horizontal scrubbing or image zoom.
        // Recognize only a clearly downward, one-finger dismissal pan.
        // Videos may be dismissed from the center. A regular image uses the
        // same gesture at its minimum zoom; zoomed images must remain pannable.
        // Long comics never install this recognizer at all.
        if let scroll = view as? ComicScrollView,
           scroll.zoomScale > scroll.minimumZoomScale + 0.025 { return false }
        return velocity.y > 20
            && abs(velocity.y) > abs(velocity.x) * 1.15
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
    @objc private func didPan(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .ended, let view = gesture.view else { return }
        let offset = gesture.translation(in: view)
        guard offset.y > 75, abs(offset.x) < offset.y * 0.72 else { return }
        exitOnce()
    }
    @objc private func didSwipe(_ gesture: UISwipeGestureRecognizer) {
        guard gesture.state == .ended else { return }
        exitOnce()
    }
    @objc private func didDoubleTap(_ gesture: UITapGestureRecognizer) {
        guard gesture.state == .ended, let view = gesture.view else { return }
        onDoubleTap?(gesture.location(in: view).x > view.bounds.midX)
    }
    private func exitOnce() {
        guard !didExit else { return }
        didExit = true
        onExit()
    }
}

private struct FullScreenPlayerController: UIViewControllerRepresentable {
    let player: AVPlayer
    let onSwipeDown: () -> Void
    let onDoubleTap: (Bool) -> Void
    func makeCoordinator() -> FullscreenSwipeDownHandler { FullscreenSwipeDownHandler(onExit: onSwipeDown) }
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = true
        controller.videoGravity = .resizeAspect
        context.coordinator.install(on: controller.view, addSwipe: true)
        context.coordinator.installDoubleTap(on: controller.view)
        context.coordinator.onDoubleTap = onDoubleTap
        if let overlay = controller.contentOverlayView { context.coordinator.install(on: overlay, addSwipe: true) }
        return controller
    }
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
        context.coordinator.onExit = onSwipeDown
        context.coordinator.onDoubleTap = onDoubleTap
    }
    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: FullscreenSwipeDownHandler) {
        controller.player = nil
    }
}

struct FullComicView: View {
    let url: String
    let previewURL: String
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var preview: UIImage?
    @State private var comic = false
    @State private var error: String?
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                ComicZoomSurface(image: image, isComic: comic, onSwipeDown: { dismiss() })
                    .ignoresSafeArea(edges: .bottom)
            } else if let preview {
                Image(uiImage: preview).resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityHidden(true) // The scroll surface describes the image once it is ready.
                    .overlay(alignment: .bottom) {
                        HStack(spacing: 7) { InfinityLoader(size: 25); Text("Loading full resolution").font(.caption) }
                            .padding(10).background(.black.opacity(0.65), in: Capsule())
                            .padding(.bottom, 20)
                    }
            } else if let error { Text(error).foregroundStyle(.white).padding() }
            else { VStack(spacing: 8) { InfinityLoader(size: 50); Text("Loading full image").font(.caption) }.foregroundStyle(.white) }
        }.overlay(alignment: .topTrailing) {
            HStack(spacing: 10) {
                if let local = DownloadExporter.localFileURL(url) {
                    Button { DownloadExporter.share([local]) } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 19, weight: .semibold))
                            .frame(width: 48, height: 48)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .accessibilityLabel("Share downloaded image")
                    .accessibilityIdentifier("fullscreen-download-share")
                }
                Button { dismiss() } label: {
                    // Keep the explicit accessible label; the iPad simulator
                    // cannot reliably resolve the implicit symbol label here.
                    Text("×").font(.system(size: 30, weight: .medium, design: .rounded))
                        .frame(width: 48, height: 48)
                        .background(.ultraThinMaterial, in: Circle())
                }.accessibilityLabel("Close full image")
            }.buttonStyle(.plain).padding(12)
        }
        .quicktickEdgeBack { dismiss() }
        // Reuse the card's bounded decoded thumbnail from MediaImagePipeline.
        // A preview can appear immediately while the original loads separately.
        .task(id: previewURL) {
            guard !previewURL.isEmpty else { return }
            if let warm = await MediaImagePipeline.shared.cachedPreview(raw: previewURL) {
                if !Task.isCancelled, image == nil { preview = UIImage(cgImage: warm.image) }
                return
            }
            if let decoded = try? await MediaImagePipeline.shared.image(
                raw: previewURL, pixels: 1024, comicPreview: true),
               !Task.isCancelled, image == nil {
                preview = UIImage(cgImage: decoded.image)
            }
        }
        .task(id: url) {
            do {
                guard let location = (URL(string: url)?.isFileURL == true ? URL(string: url) : NativeProviderAPI.mediaURL(url)) else { throw URLError(.badURL) }
                let full = try await MediaImagePipeline.shared.fullImage(url: location)
                guard !Task.isCancelled else { return }
                comic = full.comic
                image = UIImage(cgImage: full.image)
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .onDisappear { preview = nil; image = nil }
    }
}

private struct ComicZoomSurface: UIViewRepresentable {
    let image: UIImage
    let isComic: Bool
    let onSwipeDown: () -> Void
    func makeCoordinator() -> FullscreenSwipeDownHandler { FullscreenSwipeDownHandler(onExit: onSwipeDown) }
    func makeUIView(context: Context) -> ComicScrollView {
        let view = ComicScrollView(image: image)
        // Long comics keep their ordinary vertical scrolling gestures.
        // Regular images can be dismissed with a downward drag from the middle.
        if !isComic { context.coordinator.install(on: view) }
        return view
    }
    func updateUIView(_ view: ComicScrollView, context: Context) {
        context.coordinator.onExit = onSwipeDown
    }
}

private final class ComicScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView: ComicTileView
    private let imageSize: CGSize
    private var previousSize = CGSize.zero
    init(image: UIImage) {
        imageView = ComicTileView(image: image); imageSize = image.size
        super.init(frame: .zero)
        delegate = self; backgroundColor = .black; showsHorizontalScrollIndicator = false
        imageView.frame = CGRect(origin: .zero, size: image.size); addSubview(imageView)
        contentSize = image.size; bouncesZoom = true
        accessibilityIdentifier = "full-comic-zoom"
        accessibilityLabel = "Full image"
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if previousSize != bounds.size {
            previousSize = bounds.size
            // Fit to width: tall comic strips can be read immediately by scrolling.
            minimumZoomScale = min(1, bounds.width / max(1, imageSize.width))
            maximumZoomScale = max(4, minimumZoomScale * 8)
            setZoomScale(minimumZoomScale, animated: false)
        }
        let horizontal = max(0, (bounds.width - contentSize.width) / 2)
        let vertical = max(0, (bounds.height - contentSize.height) / 2)
        let inset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
        if contentInset != inset { contentInset = inset }
    }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
}

// Draw visible regions rather than putting the entire long comic in one
// backing bitmap. The original CGImage stays uncached and retains full detail.
private final class ComicTileView: UIView {
    private nonisolated let tileImage: ComicTileImage
    override class var layerClass: AnyClass { CATiledLayer.self }
    init(image: UIImage) {
        tileImage = ComicTileImage(image: image.cgImage, size: image.size, scale: image.scale)
        super.init(frame: CGRect(origin: .zero, size: image.size))
        if let tiled = layer as? CATiledLayer {
            tiled.tileSize = CGSize(width: 256, height: 256)
            tiled.levelsOfDetail = 8; tiled.levelsOfDetailBias = 3
        }
        isOpaque = true; backgroundColor = .black
        // CATiledLayer's image tiles are visual content, not individual
        // accessibility nodes. Exposing them can cause repeated AX snapshots
        // while the tile workers are still painting.
        isAccessibilityElement = false
        accessibilityElementsHidden = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    nonisolated override func draw(_ rect: CGRect) {
        // CATiledLayer invokes drawing on worker threads. Read only immutable
        // image data here; UIView geometry and SwiftUI state stay on MainActor.
        guard let context = UIGraphicsGetCurrentContext(), let full = tileImage.image else { return }
        let region = rect.intersection(CGRect(origin: .zero, size: tileImage.size))
        guard !region.isEmpty, let tile = full.cropping(to: CGRect(x: region.minX * tileImage.scale, y: region.minY * tileImage.scale, width: region.width * tileImage.scale, height: region.height * tileImage.scale)) else { return }
        context.saveGState(); context.translateBy(x: region.minX, y: region.maxY); context.scaleBy(x: 1, y: -1)
        context.draw(tile, in: CGRect(origin: .zero, size: region.size)); context.restoreGState()
    }
}

private struct ComicTileImage: @unchecked Sendable {
    let image: CGImage?
    let size: CGSize
    let scale: CGFloat
}

/// A book is a collection of pages, not a single cover image. Keep the reader
/// independent from Home's scroll/playback lifecycle, and decode only pages
/// that SwiftUI has brought into view.
struct MangaReaderView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let post: Post
    @State private var pages: [URL] = []
    @State private var index = 0
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.ignoresSafeArea()
                if loading {
                    VStack(spacing: 12) {
                        ProgressView().tint(AppTheme.accent)
                        Text("Opening manga…").font(.caption).foregroundStyle(.secondary)
                    }
                } else if let error {
                    ContentUnavailableView {
                        Label("Could not open manga", systemImage: "book.closed")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Retry") { Task { await loadPages() } }
                    }
                } else {
                    TabView(selection: $index) {
                        ForEach(pages.indices, id: \.self) { page in
                            MangaReaderPage(url: pages[page], size: geometry.size)
                                .tag(page)
                                .accessibilityLabel("Page \(page + 1) of \(pages.count)")
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .accessibilityIdentifier("manga-page-reader")
                }
            }
            .overlay(alignment: .top) {
                HStack(spacing: 10) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .bold))
                            .frame(width: 44, height: 44)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close manga")
                    Spacer()
                    Text(post.caption ?? "Manga")
                        .font(.caption.weight(.semibold)).lineLimit(1)
                    Spacer()
                    Text(pages.isEmpty ? "–" : "\(index + 1)/\(pages.count)")
                        .font(.caption.monospacedDigit()).frame(minWidth: 48)
                }
                .padding(.horizontal, 16).padding(.top, 8)
            }
        }
        .preferredColorScheme(.dark)
        .task(id: post.id) { await loadPages() }
    }

    private func loadPages() async {
        loading = true; error = nil
        do {
            let result = try await store.api.mangaPages(bookID: post.id)
            guard !Task.isCancelled else { return }
            pages = result; index = 0
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
        loading = false
    }
}

private struct MangaReaderPage: View {
    let url: URL
    let size: CGSize
    @State private var image: UIImage?
    @State private var failure: String?

    var body: some View {
        ZStack {
            Color.black
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
                    .frame(width: size.width, height: size.height)
            } else if let failure {
                VStack(spacing: 10) {
                    Image(systemName: "photo.badge.exclamationmark")
                    Text(failure).font(.caption).multilineTextAlignment(.center)
                    Button("Try page again") { Task { await fetch() } }
                }.foregroundStyle(.white).padding(24)
            } else { ProgressView().tint(AppTheme.accent) }
        }
        .task(id: url) { await fetch() }
        .onDisappear { image = nil }
    }

    private func fetch() async {
        failure = nil
        do {
            let decoded = try await MediaImagePipeline.shared.fullImage(url: url)
            if !Task.isCancelled { image = UIImage(cgImage: decoded.image) }
        } catch {
            if !Task.isCancelled { failure = "Page unavailable. Swipe to continue or retry." }
        }
    }
}
