import SwiftUI
import UIKit

struct NativeSearchBar: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    var immersive = false
    @Binding var focusRequested: Bool
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var form = SearchDraft()
    @State private var suggestions: [TagSuggestion] = []
    @State private var displayedSuggestionKey = ""
    @State private var videoSuggestions: [TagSuggestion] = []
    @State private var displayedVideoSuggestionKey = ""
    @State private var pornhubCategories = PornhubSearchFilters.commonCategories
    @State private var suggestionsLoading = false
    @State private var suggestionsUnavailable = false
    @State private var suggestionError: String?
    @State private var suggestionRetry = 0
    @State private var suggestionsFinished = false
    @State private var loaded = false
    @State private var showRedgifsNiches = false
    init(immersive: Bool = false, focusRequested: Binding<Bool> = .constant(false)) {
        self.immersive = immersive; _focusRequested = focusRequested
    }
    private var tab: Int { immersive ? 1 : 0 }
    private var isArchive: Bool { store.selectedProvider == .kemono || store.selectedProvider == .coomer }
    private var browsingPopularArtists: Bool {
        isArchive && form.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    private var suggestionKey: String {
        "\(store.selectedProvider.rawValue)|\(form.archiveCreatorReference ?? "")|\(form.text)"
    }
    var body: some View {
        NavigationStack {
            searchScrollView
        }.background(AppTheme.canvas.ignoresSafeArea())
            .presentationBackground(AppTheme.canvas)
            .presentationDragIndicator(.hidden)
            .preferredColorScheme(.dark)
    }

    private var searchScrollView: some View {
        ScrollView { searchForm }
            .scrollDismissesKeyboard(.interactively)
            .background(AppTheme.canvas.ignoresSafeArea())
            .toolbarBackground(AppTheme.canvas, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }.accessibilityIdentifier("close-search")
                }
            }
            .onAppear(perform: restoreSearchDraft)
            .onDisappear(perform: persistSearchDraft)
            .task(id: "pornhub-categories-" + store.selectedProvider.rawValue) { await loadPornhubCategories() }
            .task(id: "\(suggestionKey)|\(suggestionRetry)") { await updateSuggestions() }
            .task(id: suggestionKey) { await updateVideoSuggestions() }
    }

    private var searchForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            inputRow
            if store.selectedProvider == .rule34 || isArchive { autocompleteRow }
            if isArchive { archiveVideoPredictions }
            if isArchive, let reference = form.archiveCreatorReference {
                HStack(spacing: 10) {
                    Image(systemName: "person.crop.circle.fill")
                    Text(form.archiveCreatorLabel ?? reference).font(.subheadline.weight(.semibold))
                    Spacer()
                    Button {
                        form.archiveCreatorReference = nil; form.archiveCreatorLabel = nil
                    } label: { Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44) }
                    .accessibilityLabel("Remove artist filter")
                }
                .padding(.leading, 12)
                .background(AppTheme.elevatedSurface, in: Capsule())
                .accessibilityIdentifier("archive-selected-artist")
            }
            filterRow
            if store.selectedProvider == .redgifs {
                redgifsNicheControl
            }
            if store.selectedProvider == .pornhub {
                PornhubFilterPanel(filters: $form.pornhub, categories: pornhubCategories)
            }
            queryEditingControls
            submitButton
        }.padding(20)
            .sheet(isPresented: $showRedgifsNiches) {
                RedgifsSearchNichePicker(selection: $form.redgifsNiche)
                    .environmentObject(store)
            }
    }

    private var redgifsNicheControl: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Niche").font(.headline)
            HStack {
                Button { focused = false; showRedgifsNiches = true } label: {
                    HStack {
                        Label(form.redgifsNiche?.replacingOccurrences(of: "-", with: " ").capitalized ?? "All niches",
                              systemImage: "square.grid.2x2")
                        Spacer()
                        Image(systemName: "chevron.right")
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity)
                    .background(AppTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("redgifs-niche-filter")
                if form.redgifsNiche != nil {
                    Button { form.redgifsNiche = nil } label: {
                        Image(systemName: "xmark.circle.fill").frame(minWidth: 44, minHeight: 44)
                    }.accessibilityLabel("Clear niche")
                }
            }
            Text("Choose a niche, then enter optional keywords to search within it.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var queryEditingControls: some View {
        if store.selectedProvider == .rule34 {
            HStack {
                Text("Selected tags").font(.headline)
                Spacer()
                Button("Clear") { form.tags = []; form.text = ""; form.filters = SearchFilters() }.font(.caption)
            }
            selectedTagGrid
            Text("Tap a tag name to remove it. Tap its block icon to include or exclude it.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text(isArchive ? "Search titles or choose an artist. Use video: before a title for videos only, or artist: before an exact artist name." :
                (store.selectedProvider == .hanime
                 ? "Search by title keywords or tags (for example fantasy, ahegao, or \"dark skin\"). Use -\"tag\" to exclude a tag."
                 : "Search titles and keywords. Use quotes for phrases (\"red hair\") and -\"phrase\" to exclude them."))
                .font(.subheadline).foregroundStyle(.secondary)
            Button("Clear keywords") {
                form.text = ""; form.archiveCreatorReference = nil; form.archiveCreatorLabel = nil
            }.font(.caption).disabled(form.text.isEmpty && form.archiveCreatorReference == nil)
        }
    }

    private var submitButton: some View {
        Button(action: submit) {
            Label("Search", systemImage: "magnifyingglass")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 52)
                .background(AppTheme.gradient, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(QuicktickPressStyle())
        .accessibilityIdentifier("apply-search-filters")
    }

    private func restoreSearchDraft() {
        guard !loaded else { return }
        loaded = true; focused = true
        let split = SearchFilters.split(store.queryText)
        let parsed = QueryParser.parse(split.tags)
        let keywords = ProviderSearchCategories.split(parsed, provider: store.selectedProvider).keywords
        let plainQuery = store.selectedProvider == .hhaven || store.selectedProvider == .pornhub
            ? QueryParser.formatted(ParsedQuery(included: keywords, excluded: parsed.excluded))
            : split.tags
        var pornhubFilters = PornhubSearchFilters.decode(store.queryText)
        if store.selectedProvider == .pornhub, pornhubFilters.includedCategory == nil, pornhubFilters.includedEthnicity == nil,
           let selectedCategory = ProviderSearchCategories.split(parsed, provider: .pornhub).category {
            pornhubFilters.includedCategory = String(selectedCategory.dropFirst("category:".count))
        }
        pornhubFilters = pornhubFilters.normalized
        if let saved = store.searchDrafts[tab], saved.provider == store.selectedProvider {
            form = saved
        } else {
            form = SearchDraft(text: store.selectedProvider == .rule34 ? "" : plainQuery,
                               tags: store.selectedProvider == .rule34 ? SearchTag.parse(split.tags) : [],
                               filters: split.filters, pornhub: pornhubFilters, sort: store.feedSort,
                               provider: store.selectedProvider)
        }
        if isArchive, parsed.included.count == 1,
           let reference = parsed.included.first, NativeProviderAPI.archiveCreatorRoute(reference) != nil {
            if form.archiveCreatorReference != reference {
                form.archiveCreatorReference = reference
                form.archiveCreatorLabel = reference
            }
            form.text = QueryParser.formatted(ParsedQuery(included: [], excluded: parsed.excluded))
        }
        if store.selectedProvider == .pornhub { form.pornhub = form.pornhub.normalized }
        if store.selectedProvider == .redgifs {
            let draft = QueryParser.parse(form.text)
            form.redgifsNiche = NativeProviderAPI.redgifsSelectedNiche(parsed)
                ?? NativeProviderAPI.redgifsSelectedNiche(draft) ?? form.redgifsNiche
            form.text = QueryParser.formatted(ParsedQuery(
                included: draft.included.filter { !$0.hasPrefix("niche:") },
                excluded: draft.excluded))
        }
    }

    private func persistSearchDraft() {
        form.provider = store.selectedProvider
        store.searchDrafts[tab] = form
    }

    private func loadPornhubCategories() async {
        guard store.selectedProvider == .pornhub else { return }
        if let categories = try? await store.api.pornhubCategories(), !categories.isEmpty {
            pornhubCategories = categories
        }
    }

    private func updateSuggestions() async {
        guard !Task.isCancelled else { return }
        let key = suggestionKey
        suggestions = []; suggestionsLoading = false; suggestionsUnavailable = false
        suggestionError = nil; suggestionsFinished = false
        displayedSuggestionKey = key
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-testing") { return }
        #endif
        let provider = store.selectedProvider
        guard provider == .rule34 || provider == .kemono || provider == .coomer,
              form.archiveCreatorReference == nil else { return }
        let query: String
        if provider == .rule34 {
            guard let token = form.text.split(whereSeparator: \.isWhitespace).last else { return }
            query = token.hasPrefix("-") ? String(token.dropFirst()) : String(token)
        } else {
            query = form.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let terms = QueryParser.parse(query).included
            guard query.isEmpty || (!terms.contains(where: { $0.lowercased().hasPrefix("video:") }) &&
                  ArchiveCreator.predictionTerms(query).joined().count >= 2) else { return }
        }
        guard (isArchive && query.isEmpty) || query.count >= 2 else { return }
        do {
            if !query.isEmpty { try await Task.sleep(for: .milliseconds(180)) }
            guard !Task.isCancelled, key == suggestionKey else { return }
            suggestionsLoading = true
            let values = try await store.api.suggestions(provider: provider, query: query)
            guard !Task.isCancelled, key == suggestionKey else { return }
            suggestions = values; suggestionsLoading = false; suggestionsFinished = true
        } catch {
            if !Task.isCancelled, key == suggestionKey {
                suggestions = []; suggestionsLoading = false
                suggestionsUnavailable = isArchive
                if isArchive { suggestionError = error.localizedDescription }
            }
        }
    }
    private func updateVideoSuggestions() async {
        guard !Task.isCancelled else { return }
        let key = suggestionKey
        videoSuggestions = []
        displayedVideoSuggestionKey = key
        let query = form.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let provider = store.selectedProvider
        let terms = QueryParser.parse(query).included
        guard isArchive, form.archiveCreatorReference == nil, query.count >= 2,
              !terms.contains(where: { $0.lowercased().hasPrefix("artist:") }) else { return }
        let knownPosts = Array(store.posts.prefix(180))
        let values = await store.api.archiveVideoSuggestions(provider: provider, query: query, knownPosts: knownPosts)
        guard !Task.isCancelled, key == suggestionKey else { return }
        videoSuggestions = Array(values.prefix(5))
    }

    @ViewBuilder private var archiveVideoPredictions: some View {
        if displayedVideoSuggestionKey == suggestionKey, !videoSuggestions.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Video title predictions").font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(videoSuggestions) { item in
                    Button { selectVideoSuggestion(item) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "play.rectangle")
                            Text(item.label).lineLimit(1)
                            Spacer()
                            Image(systemName: "arrow.turn.down.left")
                        }
                        .font(.subheadline)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(AppTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(QuicktickPressStyle())
                    .accessibilityIdentifier("archive-video-prediction-\(item.id)")
                }
            }
        }
    }

    private func selectVideoSuggestion(_ item: TagSuggestion) {
        guard displayedVideoSuggestionKey == suggestionKey else { return }
        var parsed = QueryParser.parse(item.value)
        parsed.excluded = QueryParser.parse(form.text).excluded
        form.text = QueryParser.formatted(parsed)
        submit()
    }

    private var inputRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(focused ? AppTheme.accent : AppTheme.secondaryLabel)
                .frame(width: 26)
            TextField(store.selectedProvider == .rule34 ? "Search tags" : (isArchive ? "Search artists or posts" : "Search titles and keywords"), text: $form.text)
                .focused($focused)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .onSubmit { submit() }
                .disabled(isArchive && form.archiveCreatorReference != nil)
                .tint(AppTheme.accent)
                .accessibilityIdentifier("feed-search-input")
            if !form.text.isEmpty {
                Button {
                    form.text = ""
                    suggestions = []
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(AppTheme.secondaryLabel)
                        .frame(width: 36, height: 44)
                }
                .buttonStyle(QuicktickPressStyle())
                .accessibilityLabel("Clear search text")
            }
            if store.selectedProvider == .rule34 {
                Button { addTypedTags() } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(AppTheme.gradient, in: RoundedRectangle(cornerRadius: 13))
                }
                .buttonStyle(QuicktickPressStyle())
                .accessibilityLabel("Add tags")
            }
        }
        .padding(10)
        .background(AppTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(focused ? AppTheme.accent.opacity(0.7) : AppTheme.border, lineWidth: focused ? 1.5 : 1)
        }
        .shadow(color: focused ? AppTheme.accent.opacity(0.14) : .clear, radius: 12)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: focused)
    }
    @ViewBuilder private var autocompleteRow: some View {
        if displayedSuggestionKey == suggestionKey {
            if isArchive {
                archivePredictions
            } else if !suggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(suggestions.prefix(6)) { item in
                            Button(item.label) { chooseSuggestion(item) }
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 12)
                                .frame(minHeight: 36)
                                .background(AppTheme.accent.opacity(0.13), in: Capsule())
                                .overlay(Capsule().stroke(AppTheme.accent.opacity(0.25), lineWidth: 1))
                                .buttonStyle(QuicktickPressStyle())
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private var archivePredictions: some View {
        if !suggestions.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(browsingPopularArtists
                     ? (suggestions.contains { $0.count > 0 } ? "Popular artists" : "Artists")
                     : "Artist predictions")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(suggestions) { item in archiveArtistRow(item) }
            }
            .accessibilityIdentifier(browsingPopularArtists ? "archive-popular-artists" : "archive-artist-predictions")
        } else if suggestionsLoading {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(browsingPopularArtists ? "Loading artists…" : "Finding artists…")
                    .font(.caption).foregroundStyle(.secondary)
            }.accessibilityIdentifier("archive-artist-loading")
        } else if suggestionsUnavailable {
            VStack(alignment: .leading, spacing: 6) {
                Text("Artist directory unavailable").font(.subheadline.weight(.semibold))
                Text(suggestionError ?? "The provider did not return a readable directory.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Retry artist directory", systemImage: "arrow.clockwise") {
                    suggestionRetry += 1
                }
                .accessibilityIdentifier("archive-artist-retry")
                Text("You can still search post titles. Access restrictions are not bypassed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else if suggestionsFinished && !browsingPopularArtists {
            Text("No matching artists. Check the spelling or use a different name.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func archiveArtistRow(_ item: TagSuggestion) -> some View {
        Button { chooseSuggestion(item) } label: {
            HStack(spacing: 10) {
                archiveArtistAvatar(item)
                Text(item.label).lineLimit(1)
                Spacer()
                Image(systemName: "arrow.turn.down.left")
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            .padding(.horizontal, 12)
            .frame(minHeight: 48)
            .background(AppTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(QuicktickPressStyle())
        .accessibilityIdentifier("archive-artist-prediction-\(item.id)")
    }

    private func archiveArtistAvatar(_ item: TagSuggestion) -> some View {
        AsyncImage(url: item.avatarURL) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Circle().fill(AppTheme.accent.opacity(0.13))
                    .overlay {
                        Image(systemName: "person.fill")
                            .font(.caption)
                            .foregroundStyle(AppTheme.accent)
                    }
            }
        }
        .frame(width: 32, height: 32)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
    private var filterRow: some View {
                    Group { if store.selectedProvider != .pornhub {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            Menu {
                                Picker("Feed order", selection: $form.sort) {
                                    Text("Recommended").tag("recommended"); Text("Created").tag("recent"); Text("Popular").tag("popular")
                                }
                                if store.selectedProvider == .rule34 {
                                    Picker("Tag order", selection: $form.filters.order) {
                                        ForEach(SearchOrder.allCases) { Text($0.title).tag($0) }
                                    }
                                }
                            } label: { filterLabel("Sorting", icon: "line.3.horizontal.decrease") }.accessibilityIdentifier("search-sort-filter")
                            if store.selectedProvider == .rule34 {
                                Menu {
                                    Picker("Rating", selection: $form.filters.rating) {
                                        Text("Any rating").tag("")
                                        ForEach(SearchFilters.ratings, id: \.self) { Text($0.capitalized).tag($0) }
                                    }
                                } label: { filterLabel(form.filters.rating.isEmpty ? "Rating" : form.filters.rating.capitalized, icon: "eye") }.accessibilityIdentifier("search-rating-filter")
                                Menu {
                                    Picker("Minimum score", selection: $form.filters.minimumScore) {
                                        Text("Any score").tag(Optional<Int>.none)
                                        ForEach(SearchFilters.scores, id: \.self) { Text("≥ \($0)").tag(Optional($0)) }
                                    }
                                } label: { filterLabel(form.filters.minimumScore.map { "≥ \($0)" } ?? "Score", icon: "star") }.accessibilityIdentifier("search-score-filter")
                            }
                        }
                    }
                    } }
    }
    private var selectedTagGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), spacing: 8)], spacing: 8) {
            ForEach(form.tags) { tag in tagChip(tag) }
        }
    }
    private func tagChip(_ tag: SearchTag) -> some View {
        HStack(spacing: 0) {
            Button { form.tags.removeAll { $0.id == tag.id } } label: {
                Text(tag.name.replacingOccurrences(of: "_", with: " ")).font(.caption).lineLimit(1).frame(maxWidth: .infinity, minHeight: 44)
            }.accessibilityLabel("Remove \(tag.name)")
            Button {
                if let index = form.tags.firstIndex(where: { $0.id == tag.id }) { form.tags[index].excluded.toggle() }
            } label: { Image(systemName: tag.excluded ? "minus.circle.fill" : "nosign").frame(width: 44, height: 44) }
                .accessibilityLabel("\(tag.excluded ? "Include" : "Exclude") \(tag.name)")
        }.buttonStyle(.plain).padding(.leading, 8)
            .foregroundStyle(tag.excluded ? Color.orange : Color.white)
            .background(tag.excluded ? Color.orange.opacity(0.15) : AppTheme.elevatedSurface, in: Capsule())
            .overlay(Capsule().stroke(tag.excluded ? Color.orange.opacity(0.6) : .white.opacity(0.15)))
            .contextMenu {
                Button { UIPasteboard.general.string = tag.name } label: {
                    Label("Copy tag", systemImage: "doc.on.doc")
                }
            }
    }
    private func filterLabel(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon).font(.subheadline).padding(.horizontal, 12).frame(height: 40)
            .background(AppTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(AppTheme.border))
    }
    private func add(_ text: String) {
        for tag in SearchTag.parse(text) {
            if let index = form.tags.firstIndex(where: { $0.id == tag.id }) { form.tags[index].excluded = tag.excluded }
            else { form.tags.append(tag) }
        }
    }
    private func chooseSuggestion(_ suggestion: TagSuggestion) {
        guard suggestionKey == displayedSuggestionKey else { return }
        if isArchive {
            form.archiveCreatorReference = suggestion.value
            form.archiveCreatorLabel = suggestion.label
            form.text = QueryParser.formatted(ParsedQuery(included: [], excluded: QueryParser.parse(form.text).excluded))
            suggestions = []
            focused = false
            submit()
            return
        }
        var parts = form.text.split(whereSeparator: \.isWhitespace).map(String.init)
        let excluded = parts.last?.hasPrefix("-") == true
        if !parts.isEmpty { parts.removeLast() }
        parts.append((excluded ? "-" : "") + suggestion.value)
        add(parts.joined(separator: " ")); form.text = ""; suggestions = []
    }
    private func addTypedTags() { add(form.text); form.text = ""; suggestions = [] }
    private func submit() {
        let isTagProvider = store.selectedProvider == .rule34
        if isTagProvider { addTypedTags() }
        focused = false
        form.provider = store.selectedProvider
        let query: String
        if isTagProvider {
            let tags = form.tags.map { ($0.excluded ? "-" : "") + $0.name }.joined(separator: " ")
            query = form.filters.query(tags: tags, provider: store.selectedProvider)
        } else if store.selectedProvider == .pornhub {
            query = form.pornhub.encodedQuery(form.text)
            form.sort = form.pornhub.order.feedSort
        } else if store.selectedProvider == .redgifs {
            var parsed = QueryParser.parse(form.text)
            if let niche = form.redgifsNiche {
                parsed.included.removeAll { $0.hasPrefix("niche:") }
                parsed.included.insert("niche:" + niche, at: 0)
            }
            query = QueryParser.formatted(parsed)
        } else if isArchive, let reference = form.archiveCreatorReference {
            query = QueryParser.formatted(ParsedQuery(included: [reference], excluded: QueryParser.parse(form.text).excluded))
        } else {
            query = form.text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        store.searchDrafts[tab] = form
        store.commitSearch(query: query, sort: form.sort)
        dismiss()
        Task { await store.refresh(immersive: immersive, trainSearch: true) }
    }
}


/// A lightweight directory for search; artwork is not required for a valid
/// niche and the next page remains reachable even if the current filter is empty.
private struct RedgifsSearchNichePicker: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: String?
    @State private var niches: [RedgifsNiche] = []
    @State private var search = ""
    @State private var nextPage = 1
    @State private var hasMore = true
    @State private var loading = false
    @State private var error: String?
    @State private var directory: [RedgifsNiche] = []
    @State private var directoryQuery: String?
    @State private var searchingDirectory = false
    @State private var directoryError: String?
    @State private var searchRetry = 0
    private var directoryTerm: String { DirectorySearch.nicheQuery(search) }
    private var searching: Bool { !directoryTerm.isEmpty }
    private var hasCurrentResults: Bool { directoryQuery == directoryTerm }

    private var visible: [RedgifsNiche] {
        guard searching else { return niches }
        return DirectorySearch.nicheResults(hasCurrentResults ? directory : [],
                                            loaded: niches, matching: directoryTerm)
    }

    var body: some View {
        NavigationStack {
            List {
                Button {
                    selection = nil; dismiss()
                } label: {
                    HStack {
                        Text("All niches")
                        Spacer()
                        if selection == nil { Image(systemName: "checkmark.circle.fill") }
                    }
                }
                ForEach(visible) { niche in
                    Button {
                        selection = niche.id; dismiss()
                    } label: {
                        HStack {
                            if !niche.imageURL.isEmpty {
                                CachedMediaImage(url: niche.imageURL, pixels: 180, fill: true)
                                    .frame(width: 64, height: 64).clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            } else {
                                Image(systemName: "square.grid.2x2")
                                    .frame(width: 64, height: 64)
                                    .background(AppTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: 8))
                            }
                            Text(niche.name)
                            Spacer()
                            if selection == niche.id { Image(systemName: "checkmark.circle.fill") }
                        }
                    }
                    .accessibilityIdentifier("redgifs-niche-\(niche.id)")
                }
                if searching {
                    if searchingDirectory || !hasCurrentResults && directoryError == nil {
                        HStack { ProgressView(); Text("Searching all niches…") }
                    } else if let directoryError {
                        Text(directoryError).font(.caption).foregroundStyle(.secondary)
                        Button("Retry search") { searchRetry += 1 }
                    } else if visible.isEmpty {
                        Text("No matching niches").foregroundStyle(.secondary)
                    }
                } else {
                if let error {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
                if loading {
                    HStack { ProgressView(); Text("Loading niches…") }
                } else if hasMore {
                    Button(error == nil ? "Load more niches" : "Retry") {
                        Task { await loadNextPage() }
                    }
                    .accessibilityIdentifier("redgifs-load-more-niches")
                } else if visible.isEmpty {
                    Text("No matching niches").foregroundStyle(.secondary)
                }
                }
            }
            .searchable(text: $search, prompt: "Find a niche")
            .navigationTitle("Choose a niche")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } } }
            .task { if niches.isEmpty { await loadNextPage() } }
            .task(id: "\(directoryTerm):\(searchRetry)") {
                let term = directoryTerm
                guard !term.isEmpty else { searchingDirectory = false; directoryError = nil; return }
                searchingDirectory = true; directoryError = nil
                do {
                    try await Task.sleep(for: .milliseconds(260))
                    let result = try await store.api.searchRedgifsNiches(term)
                    try Task.checkCancellation()
                    guard term == directoryTerm else { return }
                    directory = result; directoryQuery = term; searchingDirectory = false
                } catch {
                    if !Task.isCancelled, term == directoryTerm {
                        searchingDirectory = false; directoryError = error.localizedDescription
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    @MainActor private func loadNextPage() async {
        guard !loading, hasMore else { return }
        loading = true; error = nil
        defer { loading = false }
        do {
            let result = try await store.api.redgifsNichesPage(page: nextPage, limit: 24, includeArtwork: true)
            try Task.checkCancellation()
            var known = Set(niches.map(\.id))
            niches.append(contentsOf: result.items.filter { known.insert($0.id).inserted })
            hasMore = result.hasMore
            nextPage += 1
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }
}
