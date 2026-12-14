import SwiftUI

enum LibrarySort: String, CaseIterable, Codable, Sendable {
    case libraryOrder = "Library Order"
    case titleAscending = "Title A–Z"
    case titleDescending = "Title Z–A"
    case recentlyAdded = "Recently Added"

    var isAlphabetical: Bool { self == .libraryOrder || self == .titleAscending }
}

struct LibraryBrowseOptions: Codable, Equatable, Sendable {
    var unwatched = false
    var genre: String?
    var offlineOnly = false
    var sort: LibrarySort = .libraryOrder

    var hasFilters: Bool { unwatched || genre != nil || offlineOnly }

    var summary: String {
        [unwatched ? "Unwatched" : nil, genre, offlineOnly ? "Available Offline" : nil,
         sort == .libraryOrder ? nil : sort.rawValue]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

@MainActor @Observable
final class LibraryBrowseSettings {
    private static let key = "riftLibraryBrowsing.v1"
    private let defaults: UserDefaults
    private var saved: [String: LibraryBrowseOptions]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        saved = RiftDiagnostics.shared.decodeSaved([String: LibraryBrowseOptions].self,
            from: defaults.data(forKey: Self.key), operation: .loadLibraryBrowsing) ?? [:]
    }

    subscript(libraryID: String) -> LibraryBrowseOptions {
        get { saved[libraryID] ?? LibraryBrowseOptions() }
        set {
            var updated = saved
            updated[libraryID] = newValue == LibraryBrowseOptions() ? nil : newValue
            guard updated != saved,
                  let data = RiftDiagnostics.shared.encodeSaved(updated, operation: .saveLibraryBrowsing) else { return }
            defaults.set(data, forKey: Self.key)
            saved = updated
        }
    }
}

struct LibraryBrowseControls: View {
    @Binding var options: LibraryBrowseOptions
    let genres: [String]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Filters") {
                    Toggle("Unwatched", isOn: $options.unwatched)
                        .accessibilityIdentifier("rift-library-unwatched")
                    Picker("Genre", selection: $options.genre) {
                        Text("Any Genre").tag(nil as String?)
                        ForEach(genres, id: \.self) { genre in
                            Text(genre).tag(Optional(genre))
                        }
                    }
                    .accessibilityIdentifier("rift-library-genre")
                    Toggle("Available Offline", isOn: $options.offlineOnly)
                        .accessibilityIdentifier("rift-library-offline")
                    if options.hasFilters {
                        Button("Clear Filters") { options = LibraryBrowseOptions(sort: options.sort) }
                    }
                }
                Section("Sort") {
                    Picker("Sort By", selection: $options.sort) {
                        ForEach(LibrarySort.allCases, id: \.self) {
                            Text($0.rawValue).tag($0)
                        }
                    }
                    .accessibilityIdentifier("rift-library-sort")
                }
            }
            .navigationTitle("Filters & Sort")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("rift-library-filters-done")
                }
            }
        }
    }
}

private struct LibraryOfflineIndex {
    private enum Series: Hashable {
        case reference(WatchBookmark.Source)
        case legacy(libraryID: String, name: String)
    }

    private var titles = Set<WatchBookmark.Source>()
    private var series = Set<Series>()
    private var seasons: [Series: Set<Int>] = [:]

    init(_ downloads: [OfflineDownload]) {
        for download in downloads where download.status == .ready {
            titles.formUnion(download.sources)
            guard download.isEpisode else { continue }
            if let episode = download.episode {
                for source in episode.series {
                    let key = Series.reference(source)
                    series.insert(key)
                    seasons[key, default: []].insert(episode.number.season)
                }
            } else if let name = download.series, !name.isEmpty {
                // Older downloads have a library reference and a stored episode subtitle.
                let number = download.subtitle.split(separator: "·").first?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(separator: " ")
                let season = number?.count == 2 && number?.first == "Season" ? number?.last.flatMap { Int($0) } : nil
                for source in download.sources {
                    let key = Series.legacy(libraryID: source.libraryID, name: LibraryBrowseProjection.key(name))
                    series.insert(key)
                    if let season { seasons[key, default: []].insert(season) }
                }
            }
        }
    }

    func contains(_ entry: LibraryEntry) -> Bool {
        (entry.sources + entry.prefetchedEpisodes).contains { source in
            let reference = WatchBookmark.Source(source)
            if titles.contains(reference) { return true }
            switch source.item.type {
            case "show":
                let legacy = Series.legacy(libraryID: source.library.id, name: LibraryBrowseProjection.key(source.item.title))
                return series.contains(.reference(reference)) || series.contains(legacy)
            case "season":
                guard let number = source.item.index else { return false }
                if let id = source.item.seriesID,
                   seasons[.reference(.init(library: source.library, itemID: id))]?.contains(number) == true {
                    return true
                }
                guard let name = source.item.series else { return false }
                let legacy = Series.legacy(libraryID: source.library.id, name: LibraryBrowseProjection.key(name))
                return seasons[legacy]?.contains(number) == true
            default:
                return false
            }
        }
    }
}

struct LibraryBrowseProjection: Sendable {
    var entries: [LibraryEntry] = []
    var genres: [String] = []
    var alphabet: LibraryAlphabet = LibraryAlphabet([])

    static func key(_ genre: String) -> String {
        genre.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }
}

actor LibraryBrowseProjector {
    static let shared = LibraryBrowseProjector()

    func build(_ entries: [LibraryEntry], options: LibraryBrowseOptions, alphabetical: Bool,
               inheritedGenres: [String], played: Set<WatchBookmark.Source>, reset: Set<WatchBookmark.Source>,
               downloads: [OfflineDownload]) -> LibraryBrowseProjection? {
        guard !Task.isCancelled else { return nil }
        let offline = LibraryOfflineIndex(downloads)
        let selectedGenre = options.genre.map(LibraryBrowseProjection.key)
        var genres: [String: String] = [:]
        if let selectedGenre, let name = options.genre { genres[selectedGenre] = name }
        var visible: [LibraryEntry] = []
        for entry in entries {
            guard !Task.isCancelled else { return nil }
            let available = (entry.sources + entry.prefetchedEpisodes).flatMap(\.item.genres)
                .filter { !LibraryBrowseProjection.key($0).isEmpty }
            let allGenres = available.isEmpty ? inheritedGenres : available
            var matchesGenre = selectedGenre == nil
            for name in allGenres {
                let key = LibraryBrowseProjection.key(name)
                guard !key.isEmpty else { continue }
                if genres[key] == nil { genres[key] = name.trimmingCharacters(in: .whitespacesAndNewlines) }
                if key == selectedGenre { matchesGenre = true }
            }

            guard matchesGenre, !options.offlineOnly || offline.contains(entry) else { continue }
            if options.unwatched, entry.sources.contains(where: {
                let source = WatchBookmark.Source($0)
                return !reset.contains(source) && ($0.item.isWatchedInLibrary || played.contains(source))
            }) { continue }
            visible.append(entry)
        }

        switch options.sort {
        case .libraryOrder:
            break
        case .titleAscending where !alphabetical:
            visible.sort { Self.titleOrder($0, $1) }
        case .titleAscending:
            break
        case .titleDescending:
            visible.sort { Self.titleOrder($0, $1, descending: true) }
        case .recentlyAdded:
            let dated: [(entry: LibraryEntry, added: Date)] = visible.map { entry in
                let copies = entry.sources + entry.prefetchedEpisodes
                let date = copies.compactMap { $0.item.dateAdded }.max() ?? Date.distantPast
                return (entry: entry, added: date)
            }
            visible = dated.sorted { left, right in
                if left.added == right.added { return Self.titleOrder(left.entry, right.entry) }
                return left.added > right.added
            }.map { $0.entry }
        }
        let alphabet = alphabetical ? LibraryAlphabet(visible) : LibraryAlphabet([])
        return .init(entries: visible, genres: genres.values.sorted { $0.localizedStandardCompare($1) == .orderedAscending },
                     alphabet: alphabet)
    }

    static func titleOrder(_ lhs: LibraryEntry, _ rhs: LibraryEntry, descending: Bool = false) -> Bool {
        let order = lhs.title.item.title.localizedStandardCompare(rhs.title.item.title)
        return order == .orderedSame ? lhs.id < rhs.id : order == (descending ? .orderedDescending : .orderedAscending)
    }
}

struct LibraryAlphabet: Sendable {
    struct Section: Identifiable, Sendable {
        let id: String
        let entries: [LibraryEntry]
    }

    static let letters = ["#"] + "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init)
    let sections: [Section]
    private let positions: [String: (letter: String, rank: Int)]
    private let firstTitles: [String: String]

    init(_ entries: [LibraryEntry]) {
        let groups = Dictionary(grouping: entries) { entry -> String in
            let title = entry.title.item.title.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
                .folding(options: [.diacriticInsensitive, .widthInsensitive], locale: .current)
            let letter = title.first.map { String($0).uppercased() } ?? "#"
            return Self.letters.contains(letter) ? letter : "#"
        }
        sections = Self.letters.compactMap { letter in
            guard let group = groups[letter] else { return nil }
            return Section(id: letter, entries: group.sorted { LibraryBrowseProjector.titleOrder($0, $1) })
        }
        var ranks: [String: (letter: String, rank: Int)] = [:]
        for section in sections {
            for entry in section.entries { ranks[entry.shelfID] = (section.id, ranks.count) }
        }
        positions = ranks
        firstTitles = Dictionary(uniqueKeysWithValues: sections.compactMap { section in
            section.entries.first.map { (section.id, $0.shelfID) }
        })
    }

    func firstTitle(in letter: String) -> String? { firstTitles[letter] }
    static func headerID(for letter: String) -> String { "alphabet/\(letter)" }
    func letter(for entryID: String) -> String? { positions[entryID]?.letter }
    func firstVisibleLetter(_ ids: [String]) -> String? {
        ids.compactMap { positions[$0] }.min { $0.rank < $1.rank }?.letter
    }
}
