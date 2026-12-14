import SwiftUI

extension EnvironmentValues {
    @Entry var duoMediaScrollInsets = EdgeInsets()
}

#if os(iOS) && !targetEnvironment(macCatalyst)
struct TelevisionBannerAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGPoint>? { nil }

    static func reduce(value: inout Anchor<CGPoint>?, nextValue: () -> Anchor<CGPoint>?) {
        if let anchor = nextValue() { value = anchor }
    }
}
#endif

@MainActor @Observable
final class LinkedTitleCopies {
    private let selected: LibraryEntry
    private(set) var entry: LibraryEntry
    var loading = true
    var isPresented = true

    init(entry: LibraryEntry) {
        selected = entry
        self.entry = entry
    }

    func update(from entries: [LibraryEntry]) {
        guard let match = entries.first(where: { $0.sources.contains { $0.id == selected.id } }) else {
            entry = selected
            return
        }
        var updated = selected.addingCopies(match.sources)
        updated.prefetchedEpisodes = match.prefetchedEpisodes
        entry = updated
    }
}

struct RiftLibraryBrowser: View {
    let library: LibraryDestination
    let catalog: RiftCatalog
    let compact: Bool
    let playTitle: (LibraryEntry, LinkedTitleCopies?, SeriesNavigation) -> Void
    let playClip: (Clip) -> Void
    let goBack: () -> Void
    let initialFolder: LibraryEntry?
    let rootBackLabel: String

    @Binding var parents: [LibraryEntry]
    var usesDuoWidth = false
    var usesExternalBack = false
    var showsParentBackdrop = true
    var posterFocusChanged: ((LibraryEntry, Bool) -> Void)? = nil
    var replaceInitialSeason: ((LibraryEntry) -> Void)? = nil
    @State private var linkedPages: [[String]: [LibraryEntry]] = [:]

    var body: some View {
        let parent = parents.last ?? initialFolder
        let collection = initialFolder.flatMap { $0.title.item.isCollection ? $0 : nil }
        let ancestors = [initialFolder].compactMap { $0 } + parents
        let show = ancestors.dropLast().last(where: { $0.title.item.type == "show" })
        let currentSeries = parent?.title.item.type == "show" ? parent : show
        let inheritedGenres = ancestors.filter { $0.title.item.isTelevisionFolder }.flatMap { folder in
            folder.sources.flatMap(\.item.genres)
        }
        RiftLibraryGrid(library: library, parent: parent, catalog: catalog, compact: compact, usesDuoWidth: usesDuoWidth,
                        backLabel: usesExternalBack ? nil : backLabel, back: goBack, collection: collection, show: show,
                        openSeries: openSeries, inheritedGenres: inheritedGenres, linkedPages: $linkedPages, playClip: playClip,
                        showsParentBackdrop: showsParentBackdrop, posterFocusChanged: posterFocusChanged) { entry, copies in
            if entry.title.item.isTelevisionFolder {
                parents.append(entry)
            } else {
                playTitle(entry, copies, SeriesNavigation(knownShow: currentSeries, open: openSeries))
            }
        }
        .id(parent?.id ?? library.id)
    }

    private func openSeries(_ series: LibraryEntry) {
        let ids = Set(series.sources.map(\.id))
        func matches(_ folder: LibraryEntry) -> Bool {
            folder.sources.contains { ids.contains($0.id) }
        }

        if let initialFolder, matches(initialFolder) {
            parents = []
        } else if let index = parents.lastIndex(where: matches) {
            parents = Array(parents.prefix(index + 1))
        } else if parents.isEmpty, initialFolder?.title.item.type == "season", let replaceInitialSeason {
            replaceInitialSeason(series)
        } else {
            if parents.last?.title.item.type == "season" { parents.removeLast() }
            parents.append(series)
        }
    }

    private var backLabel: String? {
        if parents.count >= 2 { return parents[parents.count - 2].title.item.title }
        if !parents.isEmpty { return initialFolder?.title.item.title ?? library.name }
        return initialFolder != nil ? rootBackLabel : nil
    }
}

private struct RiftLibraryGrid: View {
    let library: LibraryDestination
    let parent: LibraryEntry?
    let catalog: RiftCatalog
    let compact: Bool
    let usesDuoWidth: Bool
    let backLabel: String?
    let back: () -> Void
    let collection: LibraryEntry?
    let show: LibraryEntry?
    let openSeries: (LibraryEntry) -> Void
    let inheritedGenres: [String]
    @Binding var linkedPages: [[String]: [LibraryEntry]]
    let playClip: (Clip) -> Void
    let showsParentBackdrop: Bool
    let posterFocusChanged: ((LibraryEntry, Bool) -> Void)?
    let select: (LibraryEntry, LinkedTitleCopies?) -> Void
    @Environment(\.riftTheme) private var theme
    @Environment(\.duoMediaScrollInsets) private var duoMediaScrollInsets
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var items: [LibraryEntry] = []
    @State private var nextOffset: Int? = 0
    @State private var loading = false
    @State private var silentlyRefreshing = false
    @State private var error: String?
    @State private var loadMore: Task<Void, Never>?
    @State private var atEnd = false
    @State private var openingTrailer = false
    @State private var liveCopies: LinkedTitleCopies?
    @State private var projection = LibraryBrowseProjection()
    @State private var pendingProjection: PendingProjection?
    @State private var scrollAnchor: String?
    @State private var scrolling = false
    @State private var mouseDragging = false
    @State private var itemsRevision = 0
    @State private var projectedRevision = 0
    @State private var projectedOptions = LibraryBrowseOptions()
    @State private var showingBrowseControls = false
    @State private var visibleLetter: String?
    @State private var showingAlphabet = false
    @State private var jumpLetter: String?
    @State private var selectedLetter: String?
    #if os(tvOS)
    @FocusState private var focusedTitle: String?
    #endif

    private struct ProjectionID: Equatable {
        let revision: Int
        let options: LibraryBrowseOptions
        let played: Set<WatchBookmark.Source>
        let reset: Set<WatchBookmark.Source>
        let downloads: Set<UUID>
    }

    private struct PendingProjection {
        let value: LibraryBrowseProjection
        let input: ProjectionID
    }

    private struct RefreshTrigger: Equatable {
        let active: Bool
        let sources: [String]
        let revisions: [Int]
        let parentCopies: [String]
    }

    private var browseID: String { collection.map { "collection/\($0.id)" } ?? library.id }
    private var options: LibraryBrowseOptions { catalog.libraryBrowseSettings[browseID] }
    private var loadFullLibrary: Bool { parent == nil || parent?.title.item.isCollection == true }
    private var loadFolderForSort: Bool { !loadFullLibrary && !isLinked && options.sort != .libraryOrder }
    private var usesAlphabet: Bool { loadFullLibrary && options.sort.isAlphabetical }
    private var alphabet: LibraryAlphabet { projection.alphabet }
    private var projectionIsCurrent: Bool { projectedOptions == options && projectedRevision == itemsRevision }
    private var visibleItems: [LibraryEntry] { projectedOptions == options ? projection.entries : [] }
    private var hasVisibleItems: Bool { !visibleItems.isEmpty }
    private var showsLoadingSlots: Bool {
        !hasVisibleItems && error == nil && (nextOffset == 0 || loading || !projectionIsCurrent)
    }
    private var alphabetIsReady: Bool { hasVisibleItems && !alphabet.sections.isEmpty }
    private var reservesAlphabet: Bool { usesAlphabet && (alphabetIsReady || showsLoadingSlots) }

    private var browsingCollection: Bool { collection != nil }
    private var isScrolling: Bool { scrolling || mouseDragging }
    private var cacheSources: [MediaLibrary] {
        catalog.recentSources(for: library) + (parent?.sources ?? []).map(\.library)
            + (collection?.sources ?? []).map(\.library)
    }
    private var cachePage: [String] {
        [browseID, parent?.id ?? "root", loadFullLibrary ? "library" : "first-page"]
    }

    private var usesWindowTelevisionBanner: Bool {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        parent?.title.item.isTelevisionFolder == true
        #else
        false
        #endif
    }

    private var isLinked: Bool {
        if browsingCollection { return true }
        if case .linked = library { return true }
        return false
    }

    var body: some View {
        let choices = options
        let downloads = choices.offlineOnly ? catalog.downloads.ready : []
        let played = choices.unwatched ? catalog.watchHistory.playedSources : []
        let reset = choices.unwatched ? catalog.watchHistory.resetSources : []
        let input = ProjectionID(revision: itemsRevision, options: choices, played: played, reset: reset,
                                 downloads: Set(downloads.map(\.id)))
        let entries = items
        let alphabetical = usesAlphabet
        let sources = cacheSources
        let refresh = RefreshTrigger(active: scenePhase == .active, sources: sources.map(\.id),
                                     revisions: sources.map { catalog.refreshRevision[$0.provider, default: 0] },
                                     parentCopies: parent?.sources.map(\.id) ?? [])
        return ScrollViewReader { scroll in
            indexedLibrary(scroll: scroll)
            .onChange(of: jumpLetter) { _, letter in
                guard let letter, let target = alphabet.firstTitle(in: letter) else { return }
                scroll.scrollTo(target, anchor: .top)
                visibleLetter = letter
                #if os(tvOS)
                focusedTitle = target
                #endif
                jumpLetter = nil
            }
            .onChange(of: options) {
                visibleLetter = nil
                jumpLetter = nil
                scroll.scrollTo("rift-library-top", anchor: .top)
                if loadFolderForSort, let nextOffset, nextOffset > 0 { requestNextPage() }
            }
            .sheet(isPresented: $showingBrowseControls) {
                LibraryBrowseControls(options: Binding(
                    get: { catalog.libraryBrowseSettings[browseID] },
                    set: { catalog.libraryBrowseSettings[browseID] = $0 }
                ), genres: projection.genres)
            }
            .sheet(isPresented: $showingAlphabet, onDismiss: {
                if let selectedLetter { jumpLetter = selectedLetter }
                selectedLetter = nil
            }) {
                alphabetPicker
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task {
            if nextOffset == 0 {
                if isLinked { requestNextPage() }
                else { await loadPage() }
            } else if loadFolderForSort, nextOffset != nil {
                requestNextPage()
            }
        }
        .task(id: refresh) {
            guard refresh.active else { return }
            if !items.isEmpty { await loadPage(refreshing: true) }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(120)) }
                catch { return }
                await loadPage(refreshing: true)
            }
        }
        .task(id: input) {
            pendingProjection = nil
            guard let updated = await LibraryBrowseProjector.shared.build(entries, options: choices,
                alphabetical: alphabetical, inheritedGenres: inheritedGenres, played: played, reset: reset, downloads: downloads),
                !Task.isCancelled, input.revision == itemsRevision, choices == options else { return }
            if hasVisibleItems && projectedOptions == choices {
                let known = Set(projection.entries.map(\.shelfID))
                let ordered = alphabetical ? updated.alphabet.sections.flatMap(\.entries) : updated.entries
                let start = scrollAnchor.flatMap { anchor in ordered.firstIndex { $0.shelfID == anchor } } ?? 0
                let nearby = ordered.dropFirst(max(0, start - 8)).prefix(32)
                await catalog.prepareHomePosters(nearby.filter { !known.contains($0.shelfID) })
            }
            guard !Task.isCancelled, input.revision == itemsRevision, choices == options else { return }
            pendingProjection = PendingProjection(value: updated, input: input)
            applyProjection()
        }
        .onChange(of: atEnd) { _, visible in
            if visible, !loading, error == nil, let nextOffset, nextOffset > 0 { requestNextPage() }
        }
        .onChange(of: nextOffset) {
            // When the content is shorter than the viewport the footer can stay visible.
            if atEnd && !loading && error == nil && nextOffset != nil { requestNextPage() }
        }
        .onDisappear {
            if liveCopies?.isPresented != true { loadMore?.cancel() }
        }
    }

    private func applyProjection() {
        guard let pendingProjection else { return }
        let input = pendingProjection.input
        guard input.revision == itemsRevision, input.options == options,
              !isScrolling || !hasVisibleItems else { return }
        self.pendingProjection = nil
        let updated = pendingProjection.value
        let sameLayout = projection.entries.elementsEqual(updated.entries) { $0.shelfID == $1.shelfID }
        let showsChanges = hasVisibleItems && projectedOptions == input.options && !sameLayout
        withAnimation(showsChanges && !reduceMotion ? .easeInOut(duration: 0.28) : nil) {
            projection = updated
            projectedOptions = input.options
            projectedRevision = input.revision
        }
    }

    @ViewBuilder private func indexedLibrary(scroll: ScrollViewProxy) -> some View {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        HStack(spacing: 0) {
            libraryScroll
            if reservesAlphabet && !usesDuoWidth {
                LibraryAlphabetRail(available: Set(alphabet.sections.map(\.id)), current: currentLetter) {
                    scroll.scrollTo(LibraryAlphabet.headerID(for: $0), anchor: .top)
                    visibleLetter = $0
                }
                .frame(width: 36)
                .zIndex(1)
                .modifier(AlphabetAvailability(ready: alphabetIsReady))
            }
        }
        #else
        VStack(alignment: .leading, spacing: 0) {
            if reservesAlphabet { alphabetControls.modifier(AlphabetAvailability(ready: alphabetIsReady)) }
            libraryScroll
        }
        #endif
    }

    private var libraryScroll: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                if let backLabel {
                    Button(backLabel, systemImage: "chevron.left", action: back)
                        .accessibilityIdentifier("rift-library-back")
                }
                libraryIntro
                if projectionIsCurrent, !hasVisibleItems, !loading, error == nil, nextOffset == nil {
                    Text(options.hasFilters && !items.isEmpty ?
                         "No titles match these filters." : "This library has no titles here.")
                        .foregroundStyle(theme.secondary)
                        .accessibilityIdentifier("rift-library-empty")
                }
                LazyVGrid(columns: MediaTileLayout.columns(compact: compact, usesDuoWidth: usesDuoWidth),
                          alignment: .leading, spacing: usesDuoWidth ? MediaTileLayout.duoSpacing : MediaTileLayout.spacing) {
                    if showsLoadingSlots {
                        if usesAlphabet {
                            Section {
                                MediaTileLoadingSlots()
                            } header: {
                                alphabetHeader("A").hidden().accessibilityHidden(true)
                            }
                        } else {
                            MediaTileLoadingSlots()
                        }
                    } else if usesAlphabet && hasVisibleItems {
                        ForEach(alphabet.sections) { section in
                            Section {
                                ForEach(section.entries, id: \.shelfID, content: titleButton)
                            } header: {
                                alphabetHeader(section.id)
                                    .id(LibraryAlphabet.headerID(for: section.id))
                            }
                        }
                    } else {
                        ForEach(visibleItems, id: \.shelfID, content: titleButton)
                    }
                    if hasVisibleItems && loading && !silentlyRefreshing && !loadFullLibrary && !isLinked {
                        MediaTileLoadingSlots(count: 6)
                    }
                }
                .scrollTargetLayout()
                if let error {
                    Text(error).foregroundStyle(theme.secondary)
                    Button("Retry", action: requestNextPage)
                }
                if !isLinked, !loadFullLibrary, nextOffset != nil {
                    Color.clear.frame(height: 8)
                        .accessibilityHidden(true)
                        .onScrollVisibilityChange { atEnd = $0 }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(MediaTileLayout.browseInsets(compact: compact, usesDuoWidth: usesDuoWidth))
            #if os(iOS) && !targetEnvironment(macCatalyst)
            .anchorPreference(key: TelevisionBannerAnchor.self, value: .top) {
                usesWindowTelevisionBanner ? $0 : nil
            }
            #endif
            #if targetEnvironment(macCatalyst)
            .dashboardMouseDrag(.vertical) { dragging in
                mouseDragging = dragging
                applyProjection()
            }
            #endif
            .background(alignment: .top) {
                if let parent, !usesWindowTelevisionBanner, showsParentBackdrop || parent.title.item.isTelevisionFolder {
                    MediaBackdrop(color: theme.background, catalog: catalog, entry: parent,
                                  sharpHeight: parent.title.item.isTelevisionFolder ? (compact ? 280 : 450) : nil)
                }
            }
        }
        .contentMargins(.bottom, duoMediaScrollInsets.bottom, for: .scrollContent)
        .scrollPosition(id: $scrollAnchor)
        .onScrollPhaseChange { _, phase in
            scrolling = phase.isScrolling
            applyProjection()
        }
        .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.35) { ids in
            if let letter = alphabet.firstVisibleLetter(ids), letter != visibleLetter { visibleLetter = letter }
        }
    }

    private var libraryIntro: some View {
        VStack(alignment: .leading, spacing: 22) {
            libraryHeading.id("rift-library-top")
            if let parent, parent.title.item.isTelevisionFolder {
                TelevisionFolderPlayButton(folder: parent, catalog: catalog, play: playClip)
                if parent.title.item.type == "show" {
                    WatchlistButton(entry: parent, watchlist: catalog.watchlist)
                    TrailerButton(entry: parent, catalog: catalog, loading: $openingTrailer, play: playClip)
                }
                OfflineEpisodePickerButton(folder: parent, catalog: catalog)
                if parent.title.item.type == "show", let summary = parent.title.item.summary, !summary.isEmpty {
                    Text(summary).frame(maxWidth: 760, alignment: .leading)
                }
            }
            browseControls
            if usesDuoWidth && reservesAlphabet {
                compactAlphabetControls.modifier(AlphabetAvailability(ready: alphabetIsReady))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, duoMediaScrollInsets.leading)
        .padding(.trailing, duoMediaScrollInsets.trailing)
    }

    private var libraryHeading: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                if let parent, parent.title.item.type == "season" {
                    SeriesTitleLink(entry: parent, catalog: catalog, wide: !compact,
                                    navigation: SeriesNavigation(knownShow: show, open: openSeries))
                }
                if let parent, parent.title.item.type == "show" {
                    MediaTitleTreatment(entry: parent, catalog: catalog, name: parent.title.item.title,
                                        wide: !compact, resolveShowMetadata: true)
                        .accessibilityIdentifier("rift-library-heading")
                } else {
                    Text(parent?.title.item.title ?? library.name)
                        .font(.largeTitle.bold())
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("rift-library-heading")
                        .accessibilityValue(showsLoadingSlots ? "Loading titles" : "")
                }
                if let parent, parent.title.item.isTelevisionFolder,
                   let rating = MediaAgeRating(parent.title.item.contentRating ?? show?.title.item.contentRating) {
                    MediaAgeRatingBadge(rating: rating)
                }
                if browsingCollection, let parent {
                    MediaSourceBadges(entry: parent)
                } else if parent?.title.item.isTelevisionFolder != true {
                    Text(library.connectionName).foregroundStyle(theme.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let parent, parent.title.item.isTelevisionFolder {
                MediaTitleSourceRail(entry: parent)
            }
        }
    }

    private func alphabetHeader(_ letter: String) -> some View {
        Text(letter)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private struct AlphabetAvailability: ViewModifier {
        let ready: Bool

        func body(content: Content) -> some View {
            content.opacity(ready ? 1 : 0)
                .disabled(!ready)
                .allowsHitTesting(ready)
                .accessibilityHidden(!ready)
        }
    }

    private var browseControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button("Filters & Sort", systemImage: "line.3.horizontal.decrease") {
                showingBrowseControls = true
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("rift-library-filters")
            .accessibilityValue(options.summary)
            if !options.summary.isEmpty {
                Text(options.summary)
                    .font(.subheadline)
                    .foregroundStyle(theme.secondary)
                    .accessibilityHidden(true)
            }
        }
    }

    private var currentLetter: String {
        visibleLetter ?? alphabet.sections.first?.id ?? "#"
    }

    private var alphabetControls: some View {
        ViewThatFits(in: .horizontal) {
            #if os(iOS)
            HStack(spacing: 2) {
                ForEach(LibraryAlphabet.letters, id: \.self) { letter in
                    Button {
                        jumpLetter = letter
                    } label: {
                        Text(letter)
                            .font(.caption.weight(letter == currentLetter ? .bold : .regular))
                            .foregroundStyle(letter == currentLetter ? theme.accent : Color.primary)
                            .frame(width: 32, height: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(alphabet.firstTitle(in: letter) == nil)
                    .accessibilityAddTraits(letter == currentLetter ? [.isSelected] : [])
                    .accessibilityIdentifier("rift-library-letter-\(letter)")
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            #endif
            compactAlphabetControls
        }
        .padding(.horizontal, MediaTileLayout.browseInsets(compact: compact, usesDuoWidth: usesDuoWidth).leading)
        .padding(.vertical, 4)
    }

    private var compactAlphabetControls: some View {
        HStack {
            Button {
                showingAlphabet = true
            } label: {
                Label("A–Z", systemImage: "textformat.abc")
            }
            .accessibilityLabel("Jump to a letter")
            .accessibilityIdentifier("rift-library-alphabet")
            Text(currentLetter)
                .font(.headline)
                .foregroundStyle(theme.accent)
                .monospaced()
                .accessibilityLabel("Current letter")
                .accessibilityValue(currentLetter)
                .accessibilityIdentifier("rift-library-current-letter")
            Spacer()
        }
    }

    private var alphabetPicker: some View {
        #if os(tvOS)
        let letters = alphabet.sections.map(\.id)
        let columnWidth: CGFloat = 100
        #else
        let letters = LibraryAlphabet.letters
        let columnWidth: CGFloat = 48
        #endif
        return NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: columnWidth), spacing: 12)], spacing: 12) {
                    ForEach(letters, id: \.self) { letter in
                        Button {
                            selectedLetter = letter
                            showingAlphabet = false
                        } label: {
                            Text(letter)
                                .fontWeight(letter == currentLetter ? .bold : .regular)
                                .frame(minWidth: 32, minHeight: 32)
                        }
                        .buttonStyle(.bordered)
                        .disabled(alphabet.firstTitle(in: letter) == nil)
                        .accessibilityAddTraits(letter == currentLetter ? [.isSelected] : [])
                        .accessibilityIdentifier("rift-library-letter-\(letter)")
                    }
                }
                .frame(maxWidth: 720)
                .padding(24)
            }
            .navigationTitle("Jump to a Letter")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { showingAlphabet = false }
                }
            }
        }
    }

    private func titleButton(_ entry: LibraryEntry) -> some View {
        MediaCopyCard(entry: entry, catalog: catalog, shelfID: library.id) { resolved in
            libraryCard(resolved)
        }
        .id(entry.shelfID)
        .transition(.opacity)
    }

    private func libraryCard(_ entry: LibraryEntry) -> some View {
        Button { open(entry) } label: {
            MediaTile(entry: entry, catalog: catalog, name: entry.title.item.title,
                      showEdition: library.kind == "movie", glowsWhileLoading: true)
        }
        #if os(iOS)
        .buttonStyle(.plain)
        #elseif os(tvOS)
        .buttonStyle(MediaGridButtonStyle { focused in
            if focused, let letter = alphabet.letter(for: entry.shelfID), letter != visibleLetter { visibleLetter = letter }
            posterFocusChanged?(entry, focused)
        })
        .focused($focusedTitle, equals: entry.shelfID)
        #endif
        .accessibilityIdentifier("rift-library-title")
        .accessibilityValue(accessibilityValue(for: entry))
        .watchStatusMenu(entry, catalog: catalog)
    }

    private func open(_ entry: LibraryEntry) {
        guard isLinked, loading, !entry.title.item.isTelevisionFolder else {
            select(entry, nil)
            return
        }
        let copies = LinkedTitleCopies(entry: entry)
        liveCopies = copies
        select(entry, copies)
    }

    private func accessibilityValue(for entry: LibraryEntry) -> String {
        let kind = entry.title.item.type == "show" ? "TV show" : entry.title.item.type.capitalized
        let watched = catalog.isWatched(entry) ? ". Watched" : ""
        return "\(kind)\(watched). \(entry.availabilityDescription)"
    }

    private func requestNextPage() {
        guard loadMore == nil else { return }
        loadMore = Task {
            defer { loadMore = nil }
            await loadPage()
        }
    }

    private func loadPage(refreshing: Bool = false) async {
        guard !loading, let offset = refreshing ? 0 : nextOffset else { return }
        let loadedCount = items.count
        loading = true
        silentlyRefreshing = refreshing
        error = nil
        defer {
            loading = false
            silentlyRefreshing = false
        }
        let sources = cacheSources
        let cachePage = cachePage
        if offset == 0, items.isEmpty, let cached = linkedPages[parent?.sources.map(\.id) ?? [library.id]] {
            updateItems(cached)
        }
        if offset == 0, items.isEmpty,
           let saved = await catalog.restoreLibraryCards(page: cachePage, sources: sources) {
            updateItems(saved)
        }
        guard !Task.isCancelled else { return }
        let restored = offset == 0 && !items.isEmpty
        do {
            if let collection, let parent {
                if try await loadJoinedPage(id: parent.sources.map(\.id), restored: restored, refreshing: refreshing, browse: { progress in
                    try await catalog.browseCollection(parent, collection: collection, show: show, onProgress: progress)
                }) {
                    await catalog.saveLibraryCards(items, page: cachePage, sources: sources)
                }
                return
            }
            switch library {
            case .source(let library):
                if loadFullLibrary {
                    let titles = try await catalog.browseAlphabeticalLibrary(library) {
                        if !restored { updateItems($0.map { LibraryEntry($0) }) }
                    }
                    try Task.checkCancellation()
                    updateItems(titles.map { LibraryEntry($0) })
                    nextOffset = nil
                    await catalog.saveLibraryCards(items, page: cachePage, sources: sources)
                    return
                }
                if refreshing {
                    try await refreshLoadedFolder(library, count: loadedCount)
                    await catalog.saveLibraryCards(items, page: cachePage, sources: sources)
                    return
                }
                var start = offset
                while true {
                    let page = try await catalog.browse(parent?.title.library ?? library, parent: parent?.title, offset: start)
                    try Task.checkCancellation()
                    let previous = start == 0 ? [] : items
                    var known = Set(previous.map(\.id))
                    let additions = page.items.filter { known.insert($0.id).inserted }
                    if start == 0 { updateItems(additions.map { LibraryEntry($0) }) }
                    else if !additions.isEmpty { updateItems(previous + additions.map { LibraryEntry($0) }) }
                    let advanced = page.nextOffset.map { $0 > start } ?? false
                    nextOffset = advanced && (page.items.isEmpty || !additions.isEmpty) ? page.nextOffset : nil
                    if start == 0 { await catalog.saveLibraryCards(items, page: cachePage, sources: sources) }
                    guard loadFolderForSort, let nextOffset else { break }
                    start = nextOffset
                }
            case .linked(let group):
                if try await loadJoinedPage(id: [parent?.id ?? group.id], restored: restored, refreshing: refreshing, browse: { progress in
                    try await catalog.browseLinked(group, parent: parent, show: show, refreshing: refreshing, onProgress: progress)
                }) {
                    await catalog.saveLibraryCards(items, page: cachePage, sources: sources)
                }
            }
        } catch {
            liveCopies?.loading = false
            if !Task.isCancelled, !refreshing || items.isEmpty { self.error = error.localizedDescription }
        }
    }

    private func refreshLoadedFolder(_ library: MediaLibrary, count: Int) async throws {
        var fresh: [MediaTitle] = []
        var seen = Set<String>()
        var offset: Int? = 0
        while let start = offset {
            let page = try await catalog.browse(parent?.title.library ?? library, parent: parent?.title, offset: start)
            try Task.checkCancellation()
            let additions = page.items.filter { seen.insert($0.id).inserted }
            fresh.append(contentsOf: additions)
            offset = page.nextOffset.flatMap { $0 > start && (page.items.isEmpty || !additions.isEmpty) ? $0 : nil }
            if !loadFolderForSort && fresh.count >= count { break }
        }
        updateItems(fresh.map { LibraryEntry($0) })
        if !Task.isCancelled { nextOffset = offset }
    }

    private func loadJoinedPage(id: [String], restored: Bool, refreshing: Bool,
                                browse: (@escaping @MainActor ([LibraryEntry]) -> Void) async throws -> LinkedLibraryPage) async throws -> Bool {
        let page = try await browse { entries in
            if !restored { updateItems(entries) }
            liveCopies?.update(from: entries)
        }
        try Task.checkCancellation()
        if page.unavailable.isEmpty || !restored { updateItems(page.entries) }
        liveCopies?.update(from: page.entries)
        liveCopies?.loading = false
        if page.unavailable.isEmpty {
            linkedPages[id] = items
            nextOffset = nil
        } else if !refreshing || items.isEmpty {
            error = "Could not load titles from \(page.unavailable.joined(separator: ", "))."
        }
        return page.unavailable.isEmpty
    }

    private func updateItems(_ entries: [LibraryEntry]) {
        items = items.isEmpty ? entries : catalog.preserveShelfIdentity(entries, from: items)
        itemsRevision += 1
    }
}

#if os(iOS) && !targetEnvironment(macCatalyst)
private struct LibraryAlphabetRail: View {
    let available: Set<String>
    let current: String
    let jump: (String) -> Void

    @Environment(\.riftTheme) private var theme
    @GestureState private var scrubbing = false
    @State private var scrubbedLetter: String?

    private var activeLetter: String { scrubbedLetter ?? current }

    var body: some View {
        GeometryReader { geometry in
            let letters = LibraryAlphabet.letters
            let height = min(max(0, geometry.size.height - 8), CGFloat(letters.count) * 21)
            let rowHeight = height / CGFloat(letters.count)
            if rowHeight > 0 {
                VStack(spacing: 0) {
                    ForEach(letters, id: \.self) { letter in
                        let selected = letter == activeLetter
                        Text(letter)
                            .font(.system(size: min(13, rowHeight * 0.76), weight: selected ? .bold : .medium,
                                          design: .monospaced))
                            .foregroundStyle(selected ? theme.background : available.contains(letter) ? theme.accent : theme.secondary)
                            .frame(width: 26, height: rowHeight)
                            .background(selected ? theme.accent : .clear, in: .capsule)
                    }
                }
                .frame(width: geometry.size.width, height: height)
                .background(theme.surface, in: .capsule)
                .contentShape(.rect)
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($scrubbing) { _, state, _ in state = true }
                    .onChanged { touch in
                        let index = min(letters.count - 1, max(0, Int(touch.location.y / rowHeight)))
                        let letter = letters[index]
                        guard available.contains(letter), scrubbedLetter != letter else { return }
                        scrubbedLetter = letter
                        jump(letter)
                    }
                    .onEnded { _ in
                        if let scrubbedLetter { jump(scrubbedLetter) }
                    })
                .overlay(alignment: .topLeading) {
                    if scrubbing, let scrubbedLetter, let index = letters.firstIndex(of: scrubbedLetter) {
                        Text(scrubbedLetter)
                            .font(.system(size: 28, weight: .bold, design: .monospaced))
                            .foregroundStyle(theme.background)
                            .frame(width: 52, height: 52)
                            .background(theme.accent, in: .rect(cornerRadius: 14))
                            .offset(x: -60, y: max(0, min(height - 52, (CGFloat(index) + 0.5) * rowHeight - 26)))
                            .accessibilityHidden(true)
                            .allowsHitTesting(false)
                    }
                }
                .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
            }
        }
        .onChange(of: scrubbing) { _, active in
            if !active { scrubbedLetter = nil }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Library alphabet")
        .accessibilityValue(activeLetter)
        .accessibilityHint("Swipe up or down to jump between letters.")
        .accessibilityIdentifier("rift-library-alphabet-rail")
        .accessibilityAdjustableAction { direction in
            let letters = LibraryAlphabet.letters.filter { available.contains($0) }
            guard let index = letters.firstIndex(of: current) else { return }
            switch direction {
            case .increment where index + 1 < letters.count: jump(letters[index + 1])
            case .decrement where index > 0: jump(letters[index - 1])
            default: break
            }
        }
    }
}
#endif

struct TrailerButton: View {
    let entry: LibraryEntry
    let catalog: RiftCatalog
    @Binding var loading: Bool
    let play: (Clip) -> Void

    @Environment(\.riftTheme) private var theme
    @State private var openingOn: String?
    @State private var error: String?
    #if os(iOS) && !targetEnvironment(macCatalyst)
    @State private var onlineTrailer: OnlineTrailer?
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("Watch Trailer", systemImage: "film") { loading = true }
                .buttonStyle(.bordered)
                .disabled(loading)
                .accessibilityIdentifier("rift-watch-trailer")
            if loading {
                ProgressView(openingOn.map { "Checking \($0)…" } ?? "Finding trailer…")
            } else if let error {
                Text(error).font(.subheadline).foregroundStyle(theme.secondary)
                    .accessibilityIdentifier("rift-trailer-status")
            }
        }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        .fullScreenCover(item: $onlineTrailer) { OnlineTrailerScreen(trailer: $0) }
        #endif
        .task(id: loading) {
            guard loading else { return }
            error = nil
            defer {
                loading = false
                openingOn = nil
            }
            do {
                let clip = try await catalog.trailer(for: entry) { openingOn = $0 }
                try Task.checkCancellation()
                play(clip)
            } catch {
                guard !Task.isCancelled else { return }
                if entry.title.library.isDemo {
                    self.error = "Couldn’t load the demo trailer. Try again."
                    return
                }
                #if os(iOS) && !targetEnvironment(macCatalyst)
                if let token = MediaServerAccountStore.trailerToken.loadValue(String.self) {
                    openingOn = "TMDB"
                    do {
                        let result = try await TMDBTrailerClient(token: token).trailer(for: entry)
                        try Task.checkCancellation()
                        if let result { onlineTrailer = result }
                        else { self.error = "No trailer is available for this title." }
                    } catch {
                        if !Task.isCancelled {
                            self.error = (error as? OnlineTrailerError)?.errorDescription
                                ?? OnlineTrailerError.unavailable.errorDescription
                        }
                    }
                    return
                }
                if case TrailerError.missing = error {
                    self.error = "No server trailer found. Set up online trailers in Settings → Trailers."
                    return
                }
                #endif
                if case TrailerError.missing = error { self.error = "No trailer is available for this title." }
                else { self.error = "Couldn’t load a trailer. Try again." }
            }
        }
    }
}

enum MediaTileLayout {
    static let duoSpacing: CGFloat = 12
    static let posterAspectRatio: CGFloat = 2 / 3
    static let captionSpacing: CGFloat = 5

    static var spacing: CGFloat {
        #if os(tvOS)
        30
        #else
        16
        #endif
    }

    static func inset(compact: Bool) -> CGFloat {
        #if os(tvOS)
        44
        #else
        compact ? 20 : 32
        #endif
    }

    static func browseInsets(compact: Bool, usesDuoWidth: Bool = false) -> EdgeInsets {
        let inset = inset(compact: compact)
        #if os(tvOS)
        let trailing: CGFloat = 16 // Space for a focused poster to grow.
        #else
        let trailing: CGFloat = 0
        #endif
        return EdgeInsets(top: inset, leading: usesDuoWidth ? duoSpacing : inset, bottom: inset, trailing: trailing)
    }

    static func posterWidth(compact: Bool) -> CGFloat {
        #if os(tvOS)
        210
        #elseif targetEnvironment(macCatalyst)
        148
        #else
        compact ? 104 : 147
        #endif
    }

    static func columns(compact: Bool, usesDuoWidth: Bool = false) -> [GridItem] {
        let width = posterWidth(compact: compact)
        return [GridItem(.adaptive(minimum: width, maximum: width),
                         spacing: usesDuoWidth ? duoSpacing : spacing, alignment: .top)]
    }
}

#if os(tvOS)
struct MediaGridButtonStyle: ButtonStyle {
    var focusChanged: ((Bool) -> Void)? = nil

    func makeBody(configuration: Configuration) -> some View {
        Tile(configuration: configuration, focusChanged: focusChanged)
    }

    private struct Tile: View {
        let configuration: ButtonStyle.Configuration
        let focusChanged: ((Bool) -> Void)?
        @Environment(\.isFocused) private var focused
        @Environment(\.riftTheme) private var theme
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .contentShape(.rect)
                .overlay {
                    if focused {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(theme.accent, lineWidth: 4)
                            .allowsHitTesting(false)
                    }
                }
                .scaleEffect(focused ? 1.035 : 1)
                .opacity(configuration.isPressed ? 0.8 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: focused)
                .onChange(of: focused, initial: true) { _, focused in focusChanged?(focused) }
                .onDisappear { focusChanged?(false) }
        }
    }
}
#endif

struct MediaTile: View {
    let entry: LibraryEntry
    let catalog: RiftCatalog
    var name: String? = nil
    var showEdition = false
    var glowsWhileLoading = false

    var body: some View {
        let title = entry.title
        let caption = name ?? title.displayName
        let edition = showEdition ? title.item.plex?.editionTitle : nil
        VStack(alignment: .leading, spacing: MediaTileLayout.captionSpacing) {
            MediaPoster(entry: entry, catalog: catalog, glowsWhileLoading: glowsWhileLoading)
            MediaTileCaption(name: edition.flatMap { $0.isEmpty ? nil : "\(caption) · \($0)" } ?? caption)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WatchStatusButton: View {
    let entry: LibraryEntry
    let catalog: RiftCatalog
    var item: MediaItem? = nil

    var body: some View {
        if entry.title.item.supportsWatchStatus {
            let watched = catalog.isWatched(entry, item: item)
            Button(watched ? "Mark Unwatched" : "Mark Watched",
                   systemImage: watched ? "arrow.counterclockwise" : "checkmark.circle") {
                catalog.setWatched(!watched, for: entry)
            }
            .accessibilityIdentifier(watched ? "rift-mark-unwatched" : "rift-mark-watched")
        }
    }
}

extension View {
    func watchStatusMenu(_ entry: LibraryEntry, catalog: RiftCatalog) -> some View {
        contextMenu {
            WatchStatusButton(entry: entry, catalog: catalog)
        }
    }
}

struct MediaTileLoadingSlots: View {
    var count = 12

    var body: some View {
        ForEach(0..<count, id: \.self) { _ in
            VStack(alignment: .leading, spacing: MediaTileLayout.captionSpacing) {
                PosterLoadingGlow().aspectRatio(MediaTileLayout.posterAspectRatio, contentMode: .fit)
                MediaTileCaption(name: " ").hidden()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityHidden(true)
        }
    }
}

struct MediaTileCaption: View {
    let name: String

    #if os(tvOS)
    @ScaledMetric(relativeTo: .footnote) private var titleSize = 25.0
    #endif

    private var font: Font {
        #if os(tvOS)
        .system(size: titleSize, weight: .semibold)
        #else
        .footnote.weight(.semibold)
        #endif
    }

    var body: some View {
        Text(name)
            .font(font)
            .multilineTextAlignment(.leading)
            .lineLimit(3, reservesSpace: true)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TelevisionFolderPlayButton: View {
    let folder: LibraryEntry
    let catalog: RiftCatalog
    let play: (Clip) -> Void
    @Environment(\.riftTheme) private var theme
    @State private var request: UUID?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("Play", systemImage: "play.fill") {
                guard request == nil else { return }
                error = nil
                request = UUID()
            }
            .buttonStyle(.borderedProminent)
            .tint(theme.primaryButton)
            .accessibilityIdentifier("rift-folder-play")
            .accessibilityHint("Resumes an episode or plays the next available episode")
            if request != nil {
                ProgressView("Finding episode…")
            }
            if let error {
                Text(error).foregroundStyle(theme.secondary)
            }
        }
        .task(id: request) {
            guard request != nil else { return }
            do {
                let clip = try await catalog.playTelevisionFolder(folder)
                try Task.checkCancellation()
                request = nil
                play(clip)
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
                request = nil
            }
        }
    }
}

struct ContinueWatchingCard: View {
    let bookmark: WatchBookmark
    let catalog: RiftCatalog
    let width: CGFloat?
    let select: (LibraryEntry, LinkedTitleCopies?) -> Void
    var focusChanged: ((UUID, LibraryEntry?) -> Void)? = nil

    @Environment(\.riftTheme) private var theme
    @State private var sources: [MediaTitle] = []
    @State private var liveCopies: LinkedTitleCopies?
    @State private var loading = true
    @State private var attempt = 0
    #if os(tvOS)
    @FocusState private var focused: Bool
    #endif

    private var entry: LibraryEntry? {
        guard let first = sources.first else { return nil }
        return LibraryEntry(first, alternates: Array(sources.dropFirst()))
    }

    private var sourceRevision: [String] {
        let connections = catalog.continueWatchingLibraries(bookmark).map { "\($0.id)@\($0.base)" }
        let references = bookmark.sources.map { "\($0.libraryID)/\($0.itemID)" }
        return connections + references + [String(attempt)]
    }

    var body: some View {
        Button {
            if let entry {
                let copies = loading ? LinkedTitleCopies(entry: entry) : nil
                liveCopies = copies
                select(entry, copies)
            } else {
                attempt += 1
            }
        } label: {
            VStack(alignment: .leading, spacing: MediaTileLayout.captionSpacing) {
                if let entry {
                    MediaPoster(entry: entry, catalog: catalog, glowsWhileLoading: true,
                                seriesPoster: entry.title.item.type == "episode")
                } else if loading {
                    PosterLoadingGlow()
                        .aspectRatio(MediaTileLayout.posterAspectRatio, contentMode: .fit)
                } else {
                    RoundedRectangle(cornerRadius: 10).fill(theme.surface)
                        .aspectRatio(MediaTileLayout.posterAspectRatio, contentMode: .fit)
                        .overlay { Image(systemName: "arrow.clockwise").font(.title) }
                }
                MediaTileCaption(name: bookmark.name)
                ProgressView(value: bookmark.position.fraction ?? 0)
                    .opacity(bookmark.position.fraction == nil ? 0 : 1)
                    .accessibilityHidden(true)
                Text(bookmark.position.resumeAt > 0 ? bookmark.position.timeLabel : "Up Next")
                    .font(.caption).foregroundStyle(theme.secondary)
            }
            .frame(width: width, alignment: .leading)
        }
        #if os(iOS)
        .buttonStyle(.plain)
        #endif
        #if os(tvOS)
        .buttonStyle(MediaGridButtonStyle())
        .focused($focused)
        .onChange(of: focused) { _, isFocused in
            focusChanged?(bookmark.id, isFocused ? entry : nil)
        }
        .onDisappear {
            if focused { focusChanged?(bookmark.id, nil) }
        }
        #endif
        .disabled(sources.isEmpty && loading)
        .accessibilityIdentifier("rift-continue-watching-title")
        .accessibilityValue(entry?.availabilityDescription ?? "")
        .accessibilityHint(sources.isEmpty && !loading ? "Retry loading title" : "Open playback options")
        .contextMenu {
            if let entry {
                WatchStatusButton(entry: entry, catalog: catalog)
            } else {
                Button("Mark Watched", systemImage: "checkmark.circle") { catalog.setWatched(true, for: bookmark.id) }
            }
            Button("Remove from Continue Watching", systemImage: "minus.circle") {
                catalog.watchHistory.removeFromContinueWatching(bookmark.id)
            }
        }
        .accessibilityAction(named: Text("Mark Watched")) { catalog.setWatched(true, for: bookmark.id) }
        .accessibilityAction(named: Text("Remove from Continue Watching")) {
            catalog.watchHistory.removeFromContinueWatching(bookmark.id)
        }
        .task(id: sourceRevision) { await loadCopies() }
    }

    private func loadCopies() async {
        loading = true
        await catalog.resolveContinueWatching(bookmark) { resolved in
            sources = resolved
            liveCopies?.update(from: entry.map { [$0] } ?? [])
            #if os(tvOS)
            if focused { focusChanged?(bookmark.id, entry) }
            #endif
        }
        liveCopies?.loading = false
        if !Task.isCancelled { loading = false }
    }
}

struct RiftSearch: View {
    let catalog: RiftCatalog
    let compact: Bool
    @Binding var query: String
    @Binding var backdropEntry: LibraryEntry?
    var obscured = false
    let select: (LibraryEntry, LibraryDestination) -> Void

    @State private var groups: [ResultGroup] = []
    @State private var results: [String: SourceResults] = [:]
    @State private var activeScope: SearchScope?
    @State private var completedSearch: SearchTaskID?
    @State private var searching = false
    @State private var request = PageRequest()

    private struct SearchScope: Equatable {
        let term: String
        let libraries: [String]
        let sources: [String]
    }

    private struct PageRequest: Equatable {
        var id = UUID()
        var retry = false
    }

    private struct SourceResults {
        var titles: [MediaTitle] = []
        var seen: Set<String> = []
        var nextOffset: Int? = 0
        var failed = false
        var completedRequest: UUID?
    }

    private var unavailable: [String] {
        Set(catalog.includedLibrarySources.filter { results[$0.id]?.failed == true }.map(\.connectionName)).sorted()
    }

    private var hasMore: Bool {
        results.values.contains { !$0.failed && $0.nextOffset != nil }
    }
    #if os(tvOS)
    @State private var focusedResultID: String?
    #elseif os(iOS)
    @FocusState private var focusedResultID: String?
    @State private var hoveredResultID: String?
    @State private var viewport = ResultViewport()
    @State private var visibleResultID: String?
    #endif
    @FocusState private var queryFocused: Bool

    private struct ResultGroup: Identifiable {
        let library: LibraryDestination
        let entries: [LibraryEntry]

        var id: String { library.id }
    }

    #if os(iOS)
    // Visibility can change for several cards per frame. Only the settled preview affects the view.
    private final class ResultViewport {
        var visibleIDs: Set<String> = []
        var scrollPhaseActive = false
        var mouseDragging = false
        var isScrolling: Bool { scrollPhaseActive || mouseDragging }
    }
    #endif

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let libraries = catalog.includedLibraries
        let sources = catalog.includedLibrarySources
        let scope = SearchScope(term: term, libraries: libraries.map(\.id), sources: sources.map {
            "\($0.id)@\($0.base)#\(catalog.refreshRevision[$0.provider, default: 0])"
        })
        let searchID = SearchTaskID(scope: scope, request: request)
        let backdrop = term.count >= 2 && scope == activeScope ? previewEntry(in: groups) : nil
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                Text("Search").font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                queryField
                    .padding(.trailing, MediaTileLayout.inset(compact: compact) - MediaTileLayout.browseInsets(compact: compact).trailing)
                if sources.isEmpty {
                    Text(catalog.linked ? "No included libraries are available to search." : "Connect a media server to search your libraries.")
                } else if term.count < 2 {
                    Text("Enter at least two characters.")
                } else if scope == activeScope && groups.isEmpty && !searching && unavailable.isEmpty && !hasMore {
                    Text("No matching titles.")
                }
                ForEach(scope == activeScope ? groups : []) { group in
                    Text(group.library.name).font(.title3.bold()).accessibilityAddTraits(.isHeader)
                    LazyVGrid(columns: MediaTileLayout.columns(compact: compact), alignment: .leading,
                              spacing: MediaTileLayout.spacing) {
                        ForEach(group.entries) { entry in
                            resultButton(entry, in: group.library)
                        }
                    }
                }
                if searching || (term.count >= 2 && !sources.isEmpty && scope != activeScope) {
                    ProgressView("Searching libraries…")
                }
                if scope == activeScope && !searching {
                    if hasMore {
                        Button("Load More Results") {
                            queryFocused = false
                            request = PageRequest()
                        }
                    }
                    if !unavailable.isEmpty {
                        Text("Couldn’t search \(unavailable.joined(separator: ", ")).")
                        Button("Retry") {
                            queryFocused = false
                            request = PageRequest(retry: true)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(MediaTileLayout.browseInsets(compact: compact))
            #if os(iOS) && !targetEnvironment(macCatalyst)
            .background {
                if queryFocused {
                    Color.clear.contentShape(.rect)
                        .onTapGesture { queryFocused = false }
                        .accessibilityHidden(true)
                }
            }
            #endif
            #if targetEnvironment(macCatalyst)
            .dashboardMouseDrag(.vertical) { dragging in
                viewport.mouseDragging = dragging
                if !viewport.isScrolling { updateVisibleResult() }
            }
            #endif
        }
        #if os(iOS)
        .scrollDismissesKeyboard(.immediately)
        .scrollBounceBehavior(queryFocused ? .always : .basedOnSize, axes: .vertical)
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { queryFocused = false }
            viewport.scrollPhaseActive = phase.isScrolling
            if !viewport.isScrolling { updateVisibleResult() }
        }
        .onChange(of: focusedResultID) {
            if focusedResultID != nil { hoveredResultID = nil }
        }
        #endif
        .onChange(of: backdrop.map { catalog.artworkRequest(for: $0).revision(for: .backdrop) }, initial: true) {
            backdropEntry = backdrop
        }
        .onChange(of: obscured) {
            if obscured { queryFocused = false }
        }
        .onDisappear {
            queryFocused = false
            backdropEntry = nil
        }
        .task(id: searchID) {
            guard activeScope != scope || searchID != completedSearch else { return }
            let initial = activeScope != scope
            if initial {
                activeScope = scope
                groups = []
                results = [:]
                focusedResultID = nil
                #if os(iOS)
                hoveredResultID = nil
                viewport.visibleIDs.removeAll()
                visibleResultID = nil
                #endif
            }
            searching = term.count >= 2 && !sources.isEmpty
            guard searching else { return }
            defer {
                if !Task.isCancelled {
                    completedSearch = searchID
                    searching = false
                }
            }
            if initial {
                do { try await Task.sleep(for: .milliseconds(300)) }
                catch { return }
            }
            let pages = sources.compactMap { library -> (MediaLibrary, Int)? in
                guard let source = results[library.id] else { return (library, 0) }
                guard source.completedRequest != request.id, source.failed == request.retry,
                      let offset = source.nextOffset else { return nil }
                return (library, offset)
            }
            let sourcesByGroup = Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, catalog.recentSources(for: $0).map(\.id)) })
            let destinationBySource = Dictionary(sourcesByGroup.flatMap { group in
                group.value.map { ($0, group.key) }
            }, uniquingKeysWith: { first, _ in first })
            await catalog.search(term, pages: pages) { library, result in
                guard !Task.isCancelled, activeScope == scope else { return }
                var source = results[library.id] ?? SourceResults()
                source.completedRequest = request.id
                switch result {
                case .failure:
                    source.failed = true
                    results[library.id] = source
                case .success(let page):
                    source.failed = false
                    let additions = page.items.filter { source.seen.insert($0.id).inserted }
                    source.titles.append(contentsOf: additions)
                    let advanced = page.nextOffset.map { $0 > (source.nextOffset ?? 0) } ?? false
                    source.nextOffset = advanced && (page.items.isEmpty || !additions.isEmpty) ? page.nextOffset : nil
                    guard !additions.isEmpty,
                          let groupID = destinationBySource[library.id],
                          let destination = libraries.first(where: { $0.id == groupID }) else {
                        results[library.id] = source
                        return
                    }
                    let titles = (sourcesByGroup[groupID] ?? []).compactMap {
                        $0 == library.id ? source.titles : results[$0]?.titles
                    }
                    let entries = await catalog.searchEntries(titles)
                    guard !Task.isCancelled, activeScope == scope else { return }
                    results[library.id] = source
                    let updated = ResultGroup(library: destination, entries: entries)
                    if let index = groups.firstIndex(where: { $0.id == groupID }) {
                        groups[index] = updated
                    } else {
                        let rank = libraries.firstIndex { $0.id == groupID } ?? libraries.endIndex
                        let later = Set(libraries.dropFirst(rank + 1).map(\.id))
                        groups.insert(updated, at: groups.firstIndex { later.contains($0.id) } ?? groups.endIndex)
                    }
                }
            }
        }
    }

    private var queryField: some View {
        HStack(spacing: 8) {
            TextField("Movies and TV shows", text: $query)
                #if os(iOS)
                .textFieldStyle(.roundedBorder)
                #endif
                .focused($queryFocused)
                .submitLabel(.search)
                .onSubmit { queryFocused = false }
                .accessibilityIdentifier("rift-search-query")
            #if os(iOS) && !targetEnvironment(macCatalyst)
            if queryFocused {
                Button {
                    queryFocused = false
                } label: {
                    Image(systemName: "keyboard.chevron.compact.down")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Keyboard")
                .accessibilityIdentifier("rift-search-dismiss-keyboard")
            }
            #endif
        }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        .frame(minHeight: 44)
        #endif
    }

    private struct SearchTaskID: Equatable {
        let scope: SearchScope
        let request: PageRequest
    }

    private func previewEntry(in groups: [ResultGroup]) -> LibraryEntry? {
        let entries = groups.lazy.flatMap(\.entries)
        #if os(iOS)
        if let hoveredResultID, let hovered = entries.first(where: { $0.id == hoveredResultID }) {
            return hovered
        }
        #endif
        if let focusedResultID, let focused = entries.first(where: { $0.id == focusedResultID }) {
            return focused
        }
        #if os(iOS)
        return entries.first { $0.id == visibleResultID }
        #else
        return nil
        #endif
    }

    #if os(iOS)
    private func updateVisibleResult() {
        let firstVisibleID = groups.lazy.flatMap(\.entries).first { viewport.visibleIDs.contains($0.id) }?.id
        if visibleResultID != firstVisibleID { visibleResultID = firstVisibleID }
    }

    private func setResultVisibility(_ id: String, visible: Bool) {
        if visible { viewport.visibleIDs.insert(id) }
        else { viewport.visibleIDs.remove(id) }
        if !viewport.isScrolling { updateVisibleResult() }
    }
    #endif

    private func resultButton(_ entry: LibraryEntry, in library: LibraryDestination) -> some View {
        Button {
            queryFocused = false
            select(entry, library)
        } label: {
            MediaTile(entry: entry, catalog: catalog, showEdition: library.kind == "movie")
        }
        #if os(tvOS)
        .buttonStyle(MediaGridButtonStyle { focused in
            if focused {
                focusedResultID = entry.id
            } else if focusedResultID == entry.id {
                focusedResultID = nil
            }
        })
        #elseif os(iOS)
        .buttonStyle(.plain)
        .focused($focusedResultID, equals: entry.id)
        .onHover { hovering in
            if hovering {
                hoveredResultID = entry.id
            } else if hoveredResultID == entry.id {
                hoveredResultID = nil
            }
        }
        .onScrollVisibilityChange(threshold: 0.6) { visible in
            setResultVisibility(entry.id, visible: visible)
        }
        .onDisappear {
            if hoveredResultID == entry.id { hoveredResultID = nil }
            setResultVisibility(entry.id, visible: false)
        }
        #endif
        .accessibilityIdentifier("rift-search-result")
        .watchStatusMenu(entry, catalog: catalog)
        .accessibilityValue(entry.availabilityDescription)
    }
}

struct MediaRatingMetadata: View {
    let text: String
    let contentRating: String?

    @ViewBuilder var body: some View {
        if let rating = MediaAgeRating(contentRating) {
            HStack(spacing: 8) {
                MediaAgeRatingBadge(rating: rating)
                if !text.isEmpty { Text(text) }
            }
            .accessibilityElement(children: .combine)
        } else if !text.isEmpty {
            Text(text)
        }
    }
}

struct MediaAgeRatingBadge: View {
    let rating: MediaAgeRating
    #if os(tvOS)
    @ScaledMetric(relativeTo: .caption) private var height = 38.0
    #else
    @ScaledMetric(relativeTo: .caption) private var height = 26.0
    #endif

    // BBFC artwork is from Wikimedia Commons. US shapes come from the MPA and TV Parental Guidelines.
    private var movieTint: Color? {
        guard rating.assetName?.hasPrefix("RatingMPA-") == true else { return nil }
        // The MPA's G Is for Golden guide uses green, orange, purple, red and blue.
        switch rating.label {
        case "G": return Color(hex: 0x23753C)
        case "PG": return Color(hex: 0x9A490D)
        case "PG-13": return Color(hex: 0x693C86)
        case "R": return Color(hex: 0xA4272E)
        case "NC-17": return Color(hex: 0x23578C)
        default: return nil
        }
    }

    var body: some View {
        let tint = movieTint
        HStack(spacing: 4) {
            if let assetName = rating.assetName {
                Image(assetName)
                    .renderingMode(tint == nil ? .original : .template)
                    .resizable()
                    .scaledToFit()
                    .frame(height: height)
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(tint ?? .primary)
                    .background(tint == nil ? .clear : .white, in: .rect(cornerRadius: 3))
                if let descriptors = rating.descriptors { textBadge(descriptors) }
            } else {
                textBadge(rating.label)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Age rating \(rating.label)")
        .accessibilityIdentifier("rift-age-rating")
    }

    private func textBadge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Color(hex: 0x4C376A), in: .rect(cornerRadius: 5))
    }
}

struct MediaSourceBadges: View {
    let entry: LibraryEntry

    var body: some View {
        MediaProviderLogos(badges: entry.availableLibraries.map(\.sourceBadge), size: 20)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(entry.availabilityDescription)
    }
}

struct MediaTitleSourceRail: View {
    let entry: LibraryEntry

    var body: some View {
        let libraries = entry.availableLibraries
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(MediaSourceBadge.displayOrder, id: \.self) { badge in
                ForEach(libraries.filter { $0.sourceBadge == badge }) { library in
                    HStack { MediaProviderLogo(badge: badge, size: 28) }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(library.playbackSourceName)
                        .help(library.playbackSourceName)
                }
            }
        }
        .accessibilityIdentifier("rift-title-servers")
    }
}

private struct MediaProviderLogo: View {
    let badge: MediaSourceBadge
    let size: CGFloat

    var body: some View {
        Image(badge.logoAsset)
            .resizable()
            .renderingMode(.original)
            .scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

private struct MediaProviderLogos: View {
    let badges: [MediaSourceBadge]
    let size: CGFloat

    var body: some View {
        HStack(spacing: 4) {
            ForEach(MediaSourceBadge.displayOrder.filter(badges.contains), id: \.self) { badge in
                let count = badges.count { $0 == badge }
                HStack(spacing: 2) {
                    MediaProviderLogo(badge: badge, size: size)
                    if count > 1 {
                        Text(String(count))
                            .font(.system(size: size * 0.65, weight: .bold).monospacedDigit())
                    }
                }
            }
        }
    }
}

extension View {
    func posterSourceBadges(_ badges: [MediaSourceBadge]) -> some View {
        overlay(alignment: .bottomLeading) {
            if !badges.isEmpty {
                MediaProviderLogos(badges: badges, size: 16)
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(.black.opacity(0.79), in: .rect(cornerRadius: 6))
                    .padding(5)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

enum MediaSourceBadge: Hashable {
    case provider(MediaProvider)
    case sharedPlex

    static let displayOrder: [Self] = [.provider(.plex), .sharedPlex, .provider(.jellyfin), .provider(.emby)]

    var logoAsset: String {
        switch self {
        case .provider(let provider): provider.logoAsset
        case .sharedPlex: "ProviderPlexShared"
        }
    }
}

extension MediaLibrary {
    var sourceBadge: MediaSourceBadge { isShared ? .sharedPlex : .provider(provider) }
}

extension MediaProvider {
    var logoAsset: String { "Provider\(rawValue)" }
}

struct JoinedLibrarySettings: View {
    let catalog: RiftCatalog
    @Binding var editing: LinkedLibrary?
    let back: () -> Void
    @Environment(\.riftTheme) private var theme
    @State private var confirmingRemoval = false
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsPageHeader(title: title, back: back)
                .frame(maxWidth: 700, alignment: .leading)
                .padding(.horizontal, 30)
                .padding(.top, 30)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if let editing {
                        editor(editing)
                    } else {
                        groups
                    }
                }
                .frame(maxWidth: 700, alignment: .leading)
                .padding(.horizontal, 30)
                .padding(.top, 8)
                .padding(.bottom, 30)
                .frame(maxWidth: .infinity)
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.immediately)
            #endif
        }
        .onDisappear { cancelEditing() }
    }

    private var title: String {
        guard let editing else { return "Joined Libraries" }
        return editing.isAutomatic || catalog.linkedLibraries.contains { $0.id == editing.id }
            ? "Edit Joined Library" : "Join Libraries Manually"
    }

    private var groups: some View {
        VStack(alignment: .leading, spacing: 20) {
            let automatic = catalog.automaticallyJoinedLibraries
            if !automatic.isEmpty {
                Text("Automatically Joined").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(automatic) { group in
                    Button {
                        editing = group
                    } label: {
                        groupLabel(group)
                    }
                    .accessibilityIdentifier("rift-edit-joined-library-\(group.id)")
                    .accessibilityHint("Edit this automatic join")
                }
            }
            if !catalog.manuallyJoinedLibraries.isEmpty {
                Text("Manually Joined").font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(catalog.manuallyJoinedLibraries) { group in
                    Button {
                        editing = group
                    } label: {
                        groupLabel(group)
                    }
                }
            }
            if Set(catalog.libraries.map(\.serverID)).count >= 2 {
                Button("Join Libraries Manually", systemImage: "plus") { editing = LinkedLibrary() }
                    .accessibilityIdentifier("rift-create-linked-library")
            } else if catalog.linkedLibraries.isEmpty {
                Text("Connect two servers with movie or TV libraries to join them.")
                    .foregroundStyle(theme.secondary)
            }
        }
    }

    private func groupLabel(_ group: LinkedLibrary) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Label(group.name, systemImage: group.kind == "show" ? "tv" : "film").font(.headline)
                Text(group.sources.map { source in
                    group.matchesAutomatically(source) ? source.connectionName : "\(source.name) · \(source.connectionName)"
                }.joined(separator: ", "))
                .font(.caption).foregroundStyle(theme.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "chevron.right").foregroundStyle(theme.secondary)
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }

    private func editor(_ draft: LinkedLibrary) -> some View {
        let existing = catalog.linkedLibraries.contains { $0.id == draft.id }
        let available = catalog.libraries.map(LinkedLibrary.Source.init)
        let availableIDs = Set(available.map(\.id))
        let claimed = catalog.explicitlyJoinedSourceIDs(excluding: draft.id)
        let sources = available + draft.sources.filter { !availableIDs.contains($0.id) }

        return VStack(alignment: .leading, spacing: 18) {
            TextField("Library Name", text: Binding(
                get: { editing?.name ?? draft.name },
                set: { editing?.name = $0 }
            ))
                #if os(iOS)
                .textFieldStyle(.roundedBorder)
                #endif
                .focused($nameFocused)
                .submitLabel(.done)
                .onSubmit { nameFocused = false }
                .accessibilityIdentifier("rift-linked-library-name")
            Text(draft.isAutomatic
                 ? "Matching names join automatically. Select any other libraries you want in this group."
                 : "Choose movie libraries or TV libraries from two or more servers.")
                .foregroundStyle(theme.secondary)
            ForEach(sources) { source in
                let automaticSource = draft.matchesAutomatically(source) && !claimed.contains(source.id)
                let selected = automaticSource || draft.sources.contains { $0.id == source.id }
                let canJoin = availableIDs.contains(source.id) && !claimed.contains(source.id) &&
                    (draft.kind.isEmpty || draft.kind == source.kind)
                Toggle(isOn: Binding(get: { selected }, set: { include in
                    if include { editing?.sources.append(source) }
                    else { editing?.sources.removeAll { $0.id == source.id } }
                })) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(source.name)
                        Text(source.connectionName).font(.caption).foregroundStyle(theme.secondary)
                        if claimed.contains(source.id) {
                            Text("In another joined library").font(.caption).foregroundStyle(theme.secondary)
                        } else if automaticSource {
                            Text("Joined automatically").font(.caption).foregroundStyle(theme.secondary)
                        } else if !availableIDs.contains(source.id) {
                            Text("Unavailable").font(.caption).foregroundStyle(theme.secondary)
                        }
                    }
                }
                .disabled(automaticSource || (!selected && !canJoin))
            }
            Button("Save") {
                catalog.saveLinkedLibrary(draft)
                editing = nil
            }
            .buttonStyle(.borderedProminent)
            .disabled(!draft.canSave || draft.sources.contains { claimed.contains($0.id) })
            .accessibilityIdentifier("rift-save-linked-library")
            Button("Cancel", action: cancelEditing)
            if existing {
                let action = draft.isAutomatic ? "Reset to Automatic Join" : "Remove Manual Join"
                Button(action, role: .destructive) { confirmingRemoval = true }
                    .alert("\(action) for \(draft.name)?", isPresented: $confirmingRemoval) {
                        Button(draft.isAutomatic ? "Reset Join" : "Remove Join", role: .destructive) {
                            catalog.removeLinkedLibrary(draft)
                            editing = nil
                        }
                        Button("Cancel", role: .cancel) {}
                    }
            }
        }
    }

    private func cancelEditing() {
        nameFocused = false
        editing = nil
    }
}

struct RiftAppearance: View {
    @Binding var theme: RiftTheme
    @Environment(\.dismiss) private var dismiss
    @AppStorage(RiftBackgroundColour.storageKey) private var backgroundColour = RiftBackgroundColour.matchTheme

    var body: some View {
        #if os(tvOS)
        let themeColumn = GridItem(.adaptive(minimum: 240, maximum: 320), spacing: 18)
        let inset: CGFloat = 48
        #else
        let themeColumn = GridItem(.adaptive(minimum: 142, maximum: 240), spacing: 18)
        let inset: CGFloat = 24
        #endif
        return VStack(alignment: .leading, spacing: 0) {
            SettingsPageHeader(title: "Appearance", back: { dismiss() })
            .padding(.horizontal, inset)
            .padding(.top, inset)
            .padding(.bottom, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    LazyVGrid(columns: [themeColumn], spacing: 18) {
                        ForEach(RiftTheme.allCases) { choice in
                            Button {
                                theme = choice
                            } label: {
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack(spacing: 6) {
                                        RoundedRectangle(cornerRadius: 5).fill(choice.background)
                                        RoundedRectangle(cornerRadius: 5).fill(choice.surface)
                                        RoundedRectangle(cornerRadius: 5).fill(choice.mark)
                                    }
                                    .frame(height: 40)
                                    .accessibilityHidden(true)
                                    HStack {
                                        Text(choice.rawValue).font(.headline)
                                        Spacer()
                                        if theme == choice {
                                            Image(systemName: "checkmark.circle.fill")
                                                .foregroundStyle(theme.accent)
                                                .accessibilityHidden(true)
                                        }
                                    }
                                }
                                .padding(12)
                                .background(theme.surface, in: .rect(cornerRadius: 10))
                            }
                            #if os(iOS)
                            .buttonStyle(.plain)
                            #elseif os(tvOS)
                            .buttonStyle(MediaGridButtonStyle())
                            #endif
                            .accessibilityAddTraits(theme == choice ? [.isSelected] : [])
                            .accessibilityIdentifier("rift-theme-\(choice.rawValue.lowercased())")
                        }
                    }
                    backgroundColourOptions
                }
                .padding(.horizontal, inset)
                .padding(.top, 8)
                .padding(.bottom, inset)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background { RiftWaveBackdrop().environment(\.riftTheme, theme).ignoresSafeArea() }
        .tint(theme.accent)
        .preferredColorScheme(theme.colorScheme)
        #if os(tvOS)
        .onExitCommand { dismiss() }
        #endif
    }

    private var backgroundColourOptions: some View {
        #if os(tvOS)
        let minimum: CGFloat = 250
        #else
        let minimum: CGFloat = 140
        #endif
        return VStack(alignment: .leading, spacing: 12) {
            Text("Background Colour").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum, maximum: 330), spacing: 12)], spacing: 12) {
                ForEach(RiftBackgroundColour.allCases) { choice in
                    Button {
                        backgroundColour = choice
                    } label: {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(choice.tint(for: theme))
                                .frame(width: 16, height: 16)
                                .accessibilityHidden(true)
                            Text(choice.rawValue)
                            Spacer(minLength: 0)
                            Image(systemName: "checkmark")
                                .foregroundStyle(theme.accent)
                                .opacity(backgroundColour == choice ? 1 : 0)
                                .accessibilityHidden(true)
                        }
                        .padding(12)
                        .background(theme.surface, in: .rect(cornerRadius: 10))
                    }
                    #if os(iOS)
                    .buttonStyle(.plain)
                    #elseif os(tvOS)
                    .buttonStyle(MediaGridButtonStyle())
                    #endif
                    .accessibilityAddTraits(backgroundColour == choice ? [.isSelected] : [])
                    .accessibilityIdentifier("rift-background-\(String(describing: choice))")
                }
            }
        }
    }
}
