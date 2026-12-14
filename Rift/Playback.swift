import AVKit
import SwiftUI

@MainActor
final class BrowsingThemePlayer {
    private var player: AVAudioPlayer?
    var duration: TimeInterval? { player?.duration }
    private var previousSession: (AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)?

    @discardableResult
    func play(_ data: Data) -> Bool {
        guard let audio = try? AVAudioPlayer(data: data) else { return false }
        stop()
        let session = AVAudioSession.sharedInstance()
        let previous = (session.category, session.mode, session.categoryOptions)
        do {
            try session.setCategory(.ambient, mode: .default)
            previousSession = previous
        } catch {
            // Some hosts do not allow changing categories. Keep their current audio session.
        }
        audio.volume = 0.25
        player = audio
        guard audio.play() else {
            stop()
            return false
        }
        return true
    }

    func stop() {
        player?.stop()
        player = nil
        guard let previousSession else { return }
        self.previousSession = nil
        let session = AVAudioSession.sharedInstance()
        if session.category == .ambient, session.mode == .default {
            try? session.setCategory(previousSession.0, mode: previousSession.1, options: previousSession.2)
        }
    }
}

struct Clip: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let source: String
    let streams: [Stream]
    let codec: String?
    var resumeAt: Double
    var serverID: String? = nil
    var fallbackSources: [PlaybackSource] = []
    var saveProgress: (@MainActor @Sendable (WatchPosition) -> Void)? = nil
    var watchPlayback: (@MainActor @Sendable (UUID, Bool) -> Void)? = nil
    var findNextEpisode: (@MainActor @Sendable (String?) async throws -> UpNextEpisode?)? = nil
    var isTrailer = false
    var information: PlaybackInformation? = nil
    var serverTracks: [PlaybackTrack] = []
    var selectedServerAudio: Int? = nil
    var selectedServerSubtitles: PlaybackPreferences.Subtitles? = nil
    var playbackLogSource: PlaybackLog.Source? = nil
    var languages: PlaybackLanguages? = nil
    var configure: (@MainActor @Sendable (PlaybackPreferences) async throws -> Clip)? = nil
    #if os(iOS) && !targetEnvironment(macCatalyst)
    var onlineTrailerEntry: LibraryEntry? = nil
    #endif

    struct Stream: Sendable {
        let url: URL
        let mode: Mode
        var route: String? = nil
        var report: PlaybackReport.Sender? = nil
        var stop: (@Sendable () async -> Void)? = nil
        var nativeTracks: NativePlaybackTracks? = nil
        var localPlan: LocalMKVPlayback.Plan? = nil
        var localSubtitle: LocalSubtitle? = nil
        var bluray: BlurayPlayback.Source? = nil
        var authorization: String? = nil
        var fileAccess: PersonalFolderAccess? = nil

        enum Mode: String, Codable, Sendable {
            case offline = "Offline Download"
            case original = "Direct Play"
            case localRemux = "Repackaged on Device"
            case directStream = "Direct Stream"
            case server = "Server conversion"

            var usesServerStream: Bool { self == .directStream || self == .server }
        }
    }

}

struct NativePlaybackTracks: Sendable {
    let audio: PlaybackTrack?
    let subtitle: PlaybackTrack?

    var needsSelection: Bool { audio != nil || subtitle != nil }
}

struct UpNextEpisode: Sendable {
    static let autoplayKey = "riftAutoplayNextEpisode"
    static let countdownSeconds = 10

    let title: String
    let subtitle: String?
    let load: @MainActor @Sendable () async throws -> Clip
}

struct PlaybackReport: Sendable {
    typealias Sender = @Sendable (PlaybackReport) async throws -> Void

    enum Event: String, Sendable { case start, progress, pause, resume, stop }
    enum State: String, Sendable { case playing, paused, buffering, stopped }

    let event: Event
    let state: State
    let seconds: Double
    let duration: Double?
    var rate: Float = 1
}

@MainActor
private final class PlaybackCheckIn {
    let send: PlaybackReport.Sender
    var acknowledgedStart = false
    var latestProgress: UUID?
    var lastSendFailed = false

    init(send: @escaping PlaybackReport.Sender) {
        self.send = send
    }
}

struct PlaybackInformation: Sendable {
    let subtitle: String
    let summary: String?
    let duration: Double?
    var contentRating: String? = nil
    let thumbnail: @MainActor @Sendable () async -> UIImage?
    let backdrop: @MainActor @Sendable () async -> UIImage?
}

enum PlaybackQuality: String, CaseIterable, Identifiable, Sendable {
    case automatic = "Automatic"
    case original = "Play Original"
    case hd20 = "1080p · 20 Mbps"
    case hd12 = "1080p · 12 Mbps"
    case hd10 = "1080p · 10 Mbps"
    case hd = "1080p · 8 Mbps"
    case medium = "720p · 4 Mbps"
    case medium3 = "720p · 3 Mbps"
    case medium2 = "720p · 2 Mbps"
    case low = "480p · 2 Mbps"
    case low1500 = "480p · 1.5 Mbps"
    case low700 = "360p · 0.7 Mbps"

    var id: Self { self }
    var limits: (width: Int, height: Int, kbps: Int)? {
        switch self {
        case .automatic, .original: nil
        case .hd20: (1920, 1080, 20_000)
        case .hd12: (1920, 1080, 12_000)
        case .hd10: (1920, 1080, 10_000)
        case .hd: (1920, 1080, 8_000)
        case .medium: (1280, 720, 4_000)
        case .medium3: (1280, 720, 3_000)
        case .medium2: (1280, 720, 2_000)
        case .low: (854, 480, 2_000)
        case .low1500: (854, 480, 1_500)
        case .low700: (640, 360, 700)
        }
    }
}

enum OriginalPlaybackError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        "Direct Play is unavailable for this file or its selected tracks."
    }
}

private enum PlaybackSpeed: Float, CaseIterable, Identifiable {
    case half = 0.5
    case threeQuarters = 0.75
    case normal = 1
    case oneAndQuarter = 1.25
    case oneAndHalf = 1.5
    case oneAndThreeQuarters = 1.75
    case double = 2

    var id: Self { self }
    var title: String {
        self == .normal ? "Normal (1×)" : "\(rawValue.formatted(.number.precision(.fractionLength(0...2))))×"
    }
}

struct PlaybackTrack: Identifiable, Sendable {
    enum Kind: Sendable { case audio, subtitles }

    let id: Int
    let kind: Kind
    let name: String
    var isDefault = false
    var codec: String? = nil
    var language: String? = nil
    var isForced = false
    var channels: Int? = nil
    var isExternal = false
    var streamIndex: Int? = nil
    var externalSubtitleURL: URL? = nil

    var audioFormat: PlaybackAudioFormat? {
        PlaybackAudioFormat(codec: codec, name: name)
    }

    var isSupplementalAudio: Bool { Self.isSupplementalAudio(name) }

    var menuName: String {
        var details: [String] = []
        if kind == .audio, let codec {
            let codecLabel = Self.codecLabel(codec)
            if !name.localizedCaseInsensitiveContains(codec) && !name.localizedCaseInsensitiveContains(codecLabel) {
                details.append(codecLabel)
            }
        }
        if kind == .audio, let channels, channels > 0 {
            let layout = switch channels {
            case 1: "Mono"
            case 2: "Stereo"
            case 6: "5.1"
            case 8: "7.1"
            default: "\(channels) channels"
            }
            if !name.localizedCaseInsensitiveContains(layout) { details.append(layout) }
        }
        if kind == .subtitles, isForced, !name.localizedCaseInsensitiveContains("Forced") { details.append("Forced") }
        return ([name] + details).joined(separator: " · ")
    }

    static func codecLabel(_ codec: String) -> String {
        switch codec.lowercased() {
        case "ac3", "ac-3": "Dolby Digital"
        case "eac3", "ec-3": "Dolby Digital Plus"
        case "truehd", "mlpa": "Dolby TrueHD"
        case "dca", "dts", "dtsc": "DTS"
        case "dts-hd ma", "dtshd_ma", "dtsl": "DTS-HD MA"
        case "dtsh", "dts-hd", "dtshd": "DTS-HD"
        case "aac", "mp4a": "AAC"
        default: codec.uppercased()
        }
    }

    static func isSupplementalAudio(_ name: String) -> Bool {
        ["commentary", "audio description", "descriptive audio"].contains(where: name.localizedCaseInsensitiveContains)
    }
}

enum PlaybackAudioFormat: String {
    case aac, ac3, eac3, otherCompatible, trueHD, unsupported

    init?(codec: String?, name: String = "") {
        func normalize(_ value: String) -> String {
            value.lowercased().replacingOccurrences(of: "+", with: "plus").filter { $0.isLetter || $0.isNumber }
        }
        switch normalize(codec ?? "") {
        case "aac", "aaclc", "heaac", "mp4a": self = .aac
        case "ac3", "a52", "dolbydigital": self = .ac3
        case "eac3", "ec3", "ddp", "ddplus", "dolbydigitalplus": self = .eac3
        case "truehd", "dolbytruehd", "mlp", "mlpa": self = .trueHD
        case "dts", "dtshd", "dtshdma", "dca", "dtsc", "dtsh", "dtsl", "opus", "vorbis": self = .unsupported
        case "alac", "flac", "mp3", "lpcm", "pcm", "wave", "wav": self = .otherCompatible
        default:
            let label = normalize(name + " " + (codec ?? ""))
            if label.contains("truehd") { self = .trueHD }
            else if label.contains("dts") { self = .unsupported }
            else if ["dolbydigitalplus", "eac3", "ec3", "ddplus", "ddp"].contains(where: label.contains) { self = .eac3 }
            else if ["dolbydigital", "ac3"].contains(where: label.contains) { self = .ac3 }
            else if label.contains("aac") { self = .aac }
            else { return nil }
        }
    }
}

enum PlaybackAudioPreset: String, CaseIterable, Identifiable, Sendable {
    static let defaultsKey = "riftPreferredPlaybackAudio"
    static let avoidTrueHDKey = "riftAvoidTrueHD"

    case automatic, dolbyDigitalPlus, dolbyDigital, aac

    var id: Self { self }
    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .dolbyDigitalPlus: "Dolby Digital Plus (E-AC-3)"
        case .dolbyDigital: "Dolby Digital (AC-3)"
        case .aac: "AAC"
        }
    }
    var format: PlaybackAudioFormat? {
        switch self {
        case .automatic: nil
        case .dolbyDigitalPlus: .eac3
        case .dolbyDigital: .ac3
        case .aac: .aac
        }
    }
}

struct PlaybackPreferences: Equatable, Sendable {
    enum Subtitles: Equatable, Sendable { case automatic, off, track(Int) }

    var quality = PlaybackQuality.automatic
    var audio: Int?
    var subtitles = Subtitles.automatic
    var audioPreset = PlaybackAudioPreset.automatic
    var avoidTrueHD = Self.appleTV
    var convertsAudio = false
    var languages: PlaybackLanguages?

    var requiresConversion: Bool {
        if case .track = subtitles { return true }
        return quality.limits != nil || audio != nil || convertsAudio
    }
    var allowsTrueHD: Bool { Self.appleTV && !avoidTrueHD }
    var allowsOriginal: Bool { quality.limits == nil && !convertsAudio }
    var allowsVideoCopy: Bool {
        if case .track = subtitles { return false }
        return quality == .automatic
    }

    func nativeTracks(in tracks: [PlaybackTrack], fileDefaultAudio: Int? = nil) -> NativePlaybackTracks? {
        guard allowsOriginal else { return nil }
        let serverDefault = tracks.first { $0.kind == .audio && $0.isDefault }?.id
        let audioID = audio ?? (fileDefaultAudio != nil && fileDefaultAudio != serverDefault ? serverDefault : nil)
        let audioTrack = audioID.flatMap { id in tracks.first { $0.kind == .audio && $0.id == id } }
        guard audioID == nil || (audioTrack != nil && audioTrack?.audioFormat != .unsupported &&
                                 (!avoidTrueHD || audioTrack?.audioFormat != .trueHD)) else { return nil }
        var subtitleTrack: PlaybackTrack?
        if case .track(let id) = subtitles {
            if LocalSubtitle.selected(in: tracks, preferences: self) != nil {
                return NativePlaybackTracks(audio: audioTrack, subtitle: nil)
            }
            subtitleTrack = tracks.first { $0.kind == .subtitles && $0.id == id }
            guard let subtitleTrack, !subtitleTrack.isExternal else { return nil }
        }
        return NativePlaybackTracks(audio: audioTrack, subtitle: subtitleTrack)
    }

    func resolvingTracks(in tracks: [PlaybackTrack], defaultCodec: String? = nil) -> Self {
        var result = resolvingAudio(in: tracks, defaultCodec: defaultCodec)
        guard subtitles == .automatic, let languages else { return result }
        let matches = tracks.filter {
            $0.kind == .subtitles && languages.subtitles != nil &&
                PlaybackLanguages.code(for: $0.language) == languages.subtitles
        }
        let full = matches.filter { !$0.isForced }
        let selected = full.first(where: \.isDefault) ?? full.first ?? matches.first
        result.subtitles = selected.map { .track($0.id) } ?? .off
        return result
    }

    func resolvingAudio(in tracks: [PlaybackTrack], defaultCodec: String? = nil) -> Self {
        guard avoidTrueHD || audioPreset != .automatic || languages?.audio != nil else { return self }
        let audioTracks = tracks.filter { $0.kind == .audio }
        let defaultTrack = audioTracks.first(where: \.isDefault) ?? audioTracks.first
        var result = self
        if let audio {
            result.convertsAudio = avoidTrueHD &&
                audioTracks.first { $0.id == audio }?.audioFormat == .trueHD
            return result
        }

        let matches = audioTracks.filter {
            languages?.audio != nil && PlaybackLanguages.code(for: $0.language) == languages?.audio &&
                (!$0.isSupplementalAudio || $0.id == defaultTrack?.id)
        }
        let preferredLanguageTrack = matches.first { $0.id == defaultTrack?.id } ?? matches.first
        let baseline = preferredLanguageTrack ?? defaultTrack
        let baselineLanguage = PlaybackLanguages.code(for: baseline?.language)
        let format = baseline?.audioFormat ?? PlaybackAudioFormat(codec: defaultCodec)
        let candidates = matches.isEmpty ? audioTracks : matches
        let compatible = candidates.filter { track in
            guard let format = track.audioFormat, format != .trueHD, format != .unsupported,
                  !track.isSupplementalAudio || track.id == baseline?.id else { return false }
            guard let baselineLanguage, let alternate = PlaybackLanguages.code(for: track.language) else { return true }
            return baselineLanguage == alternate
        }
        let preferred = audioPreset.format.flatMap { preferred in
            compatible.first { $0.audioFormat == preferred && $0.id == baseline?.id }
                ?? compatible.first { $0.audioFormat == preferred }
        }
        let needsConversion = avoidTrueHD && format == .trueHD
        let selected = preferred ?? (needsConversion ? compatible.first : nil) ?? baseline
        if let selected, selected.id != defaultTrack?.id {
            result.audio = selected.id
            result.convertsAudio = avoidTrueHD && selected.audioFormat == .trueHD
        } else {
            result.convertsAudio = needsConversion
        }
        return result
    }

    private static var appleTV: Bool {
        #if os(tvOS)
        true
        #else
        false
        #endif
    }
}

private struct PlaybackMenuOption: Identifiable, Equatable {
    enum Choice: Equatable { case native(Int), nativeOff, server(Int), serverOff }

    let choice: Choice
    let name: String
    let selected: Bool
    var id: String { String(describing: choice) }
}

struct PlaybackLanguagePicker: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    let title: String
    @Binding var selection: String
    let back: () -> Void
    @State private var search = ""
    #if os(iOS)
    @FocusState private var searchFocused: Bool
    #endif

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let options = PlaybackLanguages.options(in: locale).filter {
            query.isEmpty || $0.name.localizedStandardContains(query) || $0.id == PlaybackLanguages.code(for: query)
        }
        let inset = MediaTileLayout.inset(compact: horizontalSizeClass == .compact)
        return VStack(alignment: .leading, spacing: 0) {
            SettingsPageHeader(title: title, back: back)
                .padding(.horizontal, inset)
                .padding(.top, inset)
                .padding(.bottom, 18)
            TextField("Search languages", text: $search)
                #if os(iOS)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .focused($searchFocused)
                .submitLabel(.search)
                .onSubmit { searchFocused = false }
                #endif
                .padding(.horizontal, inset)
                .padding(.bottom, 12)
            List {
                if query.isEmpty { option("System Language", code: PlaybackLanguages.system) }
                ForEach(options) { language in option(language.name, code: language.id) }
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.immediately)
            #endif
        }
    }

    private func option(_ name: String, code: String) -> some View {
        Button {
            #if os(iOS)
            searchFocused = false
            #endif
            selection = code
            dismiss()
        } label: {
            HStack {
                Text(name)
                Spacer()
                if selection == code { Image(systemName: "checkmark").accessibilityHidden(true) }
            }
        }
        .accessibilityAddTraits(selection == code ? .isSelected : [])
    }
}

enum TrailerError: LocalizedError {
    case missing

    var errorDescription: String? { "No playable trailer was found." }
}

struct WatchPosition: Codable, Equatable, Sendable {
    let seconds: Double
    let duration: Double?
    var completed: Bool? = nil

    var resumeAt: Double { seconds >= 1 ? seconds : 0 }
    var fraction: Double? {
        guard let duration, duration > 0 else { return nil }
        return min(seconds / duration, 1)
    }
    var timeLabel: String {
        let total = Int(resumeAt)
        return total >= 3_600
            ? String(format: "%d:%02d:%02d", total / 3_600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

struct WatchState: Codable, Equatable, Sendable {
    let position: WatchPosition
    let played: Bool
    let date: Date
    var markedUnwatched: Bool? = nil

    var isUnwatchedReset: Bool { markedUnwatched == true }

    func matchesServerState(_ other: Self?) -> Bool {
        if isUnwatchedReset { return other == nil }
        if let other { return matches(other) }
        return false
    }

    func matches(_ other: Self) -> Bool {
        played == other.played && abs(position.seconds - other.position.seconds) < 1
    }

    func isNewer(than other: Self) -> Bool {
        if date != other.date { return date > other.date }
        if played != other.played { return played }
        return position.seconds > other.position.seconds
    }
}

struct FolderPlaybackEpisode {
    let entry: LibraryEntry
    let position: WatchPosition?
    let activityDate: Date
    let watched: Bool

    var resumeAt: Double { position?.completed == true ? 0 : position?.resumeAt ?? 0 }

    static func select(from episodes: [Self], entireShow: Bool) -> (episode: Self, resumeAt: Double)? {
        let ordered = episodes.enumerated().sorted {
            let left = $0.element.entry.title.item.episodeNumber
            let right = $1.element.entry.title.item.episodeNumber
            if left == right { return $0.offset < $1.offset }
            guard let left else { return false }
            guard let right else { return true }
            return left < right
        }.map(\.element)
        if let inProgress = ordered.filter({ $0.resumeAt > 0 }).max(by: { $0.activityDate < $1.activityDate }) {
            return (inProgress, inProgress.resumeAt)
        }

        let regular = ordered.filter { $0.entry.title.item.episodeNumber?.season != 0 }
        let playable = entireShow && !regular.isEmpty ? regular : ordered
        guard let first = playable.first else { return nil }
        let completed = playable.indices.filter { playable[$0].watched }
        if let lastWatched = completed.max(by: { (playable[$0].activityDate, $0) < (playable[$1].activityDate, $1) }),
           let next = playable.dropFirst(lastWatched + 1).first(where: { !$0.watched }) {
            return (next, 0)
        }
        return (playable.first(where: { !$0.watched }) ?? first, 0)
    }
}

struct WatchBookmark: Codable, Identifiable, Sendable {
    struct Source: Codable, Hashable, Sendable {
        let libraryID: String
        let itemID: String
        let isPlex: Bool

        init(_ title: MediaTitle) {
            self.init(library: title.library, itemID: title.item.id)
        }

        init(library: MediaLibrary, itemID: String) {
            libraryID = library.id
            self.itemID = itemID
            isPlex = library.provider == .plex
        }
    }

    struct ResumeSource: Codable, Sendable {
        let source: Source
        let selectedAt: Date
    }

    struct Episode: Codable, Equatable, Sendable {
        struct SeriesSource: Codable, Hashable, Sendable {
            let serverID: String
            let seriesID: String
        }

        let number: EpisodeNumber
        var series: Set<SeriesSource>

        init?(_ entry: LibraryEntry) {
            guard let number = entry.title.item.episodeNumber else { return nil }
            let series = Set(entry.sources.compactMap { source -> SeriesSource? in
                guard source.item.episodeNumber == number,
                      let id = source.item.seriesID, !id.isEmpty else { return nil }
                return SeriesSource(serverID: source.library.serverID, seriesID: id)
            })
            guard !series.isEmpty else { return nil }
            self.number = number
            self.series = series
        }

        static func combining(_ episodes: [Self]) -> Self? {
            guard var result = episodes.first else { return nil }
            for episode in episodes where episode.number == result.number {
                result.series.formUnion(episode.series)
            }
            return result
        }
    }

    let id: UUID
    let name: String
    var sources: [Source]
    let position: WatchPosition
    var state: WatchState? = nil
    var pending: Bool? = nil
    var resumeSource: ResumeSource? = nil
    var removedFromContinueWatchingAt: Date? = nil
    var nextEpisodeAt: Date? = nil
    var plexOnDeck: Set<Source>? = nil
    var episode: Episode? = nil

    var isInContinueWatching: Bool {
        removedFromContinueWatchingAt == nil &&
            (position.resumeAt > 0 || (state?.played != true && (nextEpisodeAt != nil || plexOnDeck?.isEmpty == false)))
    }

    var continueWatchingDate: Date { max(state?.date ?? .distantPast, nextEpisodeAt ?? .distantPast) }

    static func showingNextEpisodePerSeries(_ bookmarks: [Self]) -> [Self] {
        // Matching copies of the same episode link their series across servers.
        var groups: [Set<Episode.SeriesSource>] = []
        for sources in bookmarks.compactMap(\.episode?.series) where sources.count > 1 {
            var combined = sources
            groups.removeAll {
                guard !$0.isDisjoint(with: sources) else { return false }
                combined.formUnion($0)
                return true
            }
            groups.append(combined)
        }
        var groupsBySource: [Episode.SeriesSource: Episode.SeriesSource] = [:]
        for group in groups {
            guard let representative = group.first else { continue }
            for source in group { groupsBySource[source] = representative }
        }

        func series(for bookmark: Self) -> Episode.SeriesSource? {
            guard let source = bookmark.episode?.series.first else { return nil }
            return groupsBySource[source] ?? source
        }

        let inProgress = Set(bookmarks.filter { $0.position.resumeAt > 0 }.compactMap { series(for: $0) })
        var nextBySeries: [Episode.SeriesSource: Self] = [:]
        for bookmark in bookmarks where bookmark.position.resumeAt == 0 {
            guard let group = series(for: bookmark), !inProgress.contains(group),
                  let number = bookmark.episode?.number else { continue }
            if let previous = nextBySeries[group]?.episode?.number, previous <= number { continue }
            nextBySeries[group] = bookmark
        }
        return bookmarks.filter { bookmark in
            guard bookmark.position.resumeAt == 0, let group = series(for: bookmark) else { return true }
            return nextBySeries[group]?.id == bookmark.id
        }
    }
}

private struct StoredWatchBookmark: Sendable {
    var bookmark: WatchBookmark
    let order: Int
}

private final class WatchHistoryStore: @unchecked Sendable {
    private static let legacyKey = "riftWatchHistory.v1"
    static var fileURL: URL {
        #if os(tvOS)
        let directory = URL.cachesDirectory
        #else
        let directory = URL.applicationSupportDirectory
        #endif
        return directory.appending(path: "Rift", directoryHint: .isDirectory)
            .appending(path: "WatchHistory.json")
    }

    private struct EncodedBookmark {
        let data: Data
        let order: Int
    }

    enum Change: Sendable {
        case save(StoredWatchBookmark)
        case remove
    }

    private let url: URL
    // Mutable state belongs to this serial queue.
    private let queue = DispatchQueue(label: "rift.watch-history", qos: .utility)
    private var encoded: [UUID: EncodedBookmark] = [:]
    private var pending: [UUID: Change]
    private var scheduled: DispatchWorkItem?
    private var stopped = false

    init(url: URL, records: [UUID: StoredWatchBookmark]) {
        self.url = url
        pending = records.mapValues { .save($0) }
    }

    @MainActor
    static func load(from url: URL, defaults: UserDefaults) -> [WatchBookmark] {
        do {
            let data = try Data(contentsOf: url)
            if let saved = RiftDiagnostics.shared.decodeSaved([WatchBookmark].self, from: data, operation: .loadWatchHistory) {
                if defaults.object(forKey: legacyKey) != nil { defaults.removeObject(forKey: legacyKey) }
                return saved
            }
        } catch CocoaError.fileReadNoSuchFile {
            // The previous release stored the JSON array in preferences.
        } catch {
            RiftDiagnostics.shared.recordLocalError(.loadWatchHistory, error: error)
        }
        guard let legacy = defaults.data(forKey: legacyKey),
              let saved = RiftDiagnostics.shared.decodeSaved([WatchBookmark].self, from: legacy,
                                                            operation: .loadWatchHistory) else { return [] }
        do {
            try write(legacy, to: url)
            defaults.removeObject(forKey: legacyKey)
        } catch {
            RiftDiagnostics.shared.recordLocalError(.saveWatchHistory, error: error)
        }
        return saved
    }

    private static func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    func save(_ changes: [UUID: Change], immediate: Bool) {
        guard !changes.isEmpty else { return }
        queue.async { [self] in
            guard !self.stopped else { return }
            self.pending.merge(changes) { _, latest in latest }
            if immediate {
                self.flush()
            } else if self.scheduled == nil {
                let work = DispatchWorkItem { [weak self] in self?.flush() }
                self.scheduled = work
                self.queue.asyncAfter(deadline: .now() + .milliseconds(150), execute: work)
            }
        }
    }

    private func flush() {
        scheduled?.cancel()
        scheduled = nil
        guard !pending.isEmpty, !stopped else { return }

        let encoder = JSONEncoder()
        var updated = encoded
        do {
            for (id, change) in pending {
                switch change {
                case .save(let record):
                    updated[id] = EncodedBookmark(data: try encoder.encode(record.bookmark), order: record.order)
                case .remove:
                    updated[id] = nil
                }
            }
        } catch {
            Task { @MainActor in RiftDiagnostics.shared.record(.saveWatchHistory, reason: .encodingFailed) }
            return
        }

        // Keep the existing JSON array format and order. Only changed records need encoding.
        let ordered = updated.values.sorted { $0.order > $1.order }
        var data = Data()
        data.reserveCapacity(ordered.reduce(2) { $0 + $1.data.count + 1 })
        data.append(91) // [
        for (index, record) in ordered.enumerated() {
            if index > 0 { data.append(44) } // ,
            data.append(record.data)
        }
        data.append(93) // ]
        do {
            try Self.write(data, to: url)
        } catch {
            Task { @MainActor in RiftDiagnostics.shared.recordLocalError(.saveWatchHistory, error: error) }
            return
        }
        encoded = updated
        pending.removeAll(keepingCapacity: true)
    }

    func stop() {
        queue.sync {
            stopSaving()
        }
    }

    func clear() throws {
        try queue.sync {
            do { try FileManager.default.removeItem(at: url) }
            catch CocoaError.fileNoSuchFile { }
            stopSaving()
        }
    }

    private func stopSaving() {
        stopped = true
        scheduled?.cancel()
        scheduled = nil
        pending.removeAll()
    }
}

@MainActor @Observable
final class WatchHistory {
    private let defaults = UserDefaults.standard
    private let store: WatchHistoryStore
    private var records: [UUID: StoredWatchBookmark]
    @ObservationIgnored private var sourceIndex: [WatchBookmark.Source: Set<UUID>] = [:]
    @ObservationIgnored private var order: Int
    @ObservationIgnored private var batch: [UUID: WatchHistoryStore.Change]?

    var bookmarks: [WatchBookmark] { records.values.map(\.bookmark) }
    private(set) var playedSources: Set<WatchBookmark.Source> = []
    private(set) var resetSources: Set<WatchBookmark.Source> = []

    init() {
        let file = WatchHistoryStore.fileURL
        let saved = WatchHistoryStore.load(from: file, defaults: defaults)
        var loaded: [UUID: StoredWatchBookmark] = [:]
        for (offset, bookmark) in saved.enumerated() where loaded[bookmark.id] == nil {
            var migrated = bookmark
            if bookmark.state == nil, bookmark.position.resumeAt > 0 {
                migrated.state = WatchState(position: bookmark.position, played: false, date: .distantPast)
                migrated.pending = true
            }
            loaded[bookmark.id] = StoredWatchBookmark(bookmark: migrated, order: saved.count - offset)
        }
        records = loaded
        order = saved.count
        store = WatchHistoryStore(url: file, records: loaded)
        for record in loaded.values {
            for source in record.bookmark.sources { sourceIndex[source, default: []].insert(record.bookmark.id) }
            if record.bookmark.state?.played == true { playedSources.formUnion(record.bookmark.sources) }
            if record.bookmark.state?.isUnwatchedReset == true { resetSources.formUnion(record.bookmark.sources) }
        }
    }

    func bookmark(for entry: LibraryEntry) -> WatchBookmark? {
        bookmark(for: entry.sources.map(WatchBookmark.Source.init))
    }

    func bookmark(for references: [WatchBookmark.Source]) -> WatchBookmark? {
        let records = records
        return matchingIDs(for: references).compactMap { records[$0] }.max { $0.order < $1.order }?.bookmark
    }

    private func matchingIDs(for references: [WatchBookmark.Source]) -> Set<UUID> {
        references.reduce(into: Set<UUID>()) { ids, source in
            if let matches = sourceIndex[source] { ids.formUnion(matches) }
        }
    }

    func rememberSource(_ selection: WatchBookmark.ResumeSource, for entry: LibraryEntry) {
        guard let id = bookmark(for: entry)?.id, var record = records[id],
              (record.bookmark.resumeSource?.selectedAt ?? .distantPast) <= selection.selectedAt else { return }
        record.bookmark.resumeSource = selection
        if !record.bookmark.sources.contains(selection.source) {
            record.bookmark.sources.append(selection.source)
        }
        update(record)
        persist([id: .save(record)], immediate: true)
    }

    func merge(_ state: WatchState, for entry: LibraryEntry, pending: Bool, preferIncoming: Bool = false,
               resumeSource: WatchBookmark.ResumeSource? = nil) {
        merge(state, sources: entry.sources.map(WatchBookmark.Source.init), name: entry.title.displayName,
              pending: pending, preferIncoming: preferIncoming, resumeSource: resumeSource,
              episode: WatchBookmark.Episode(entry))
    }

    func merge(_ state: WatchState, sources: [WatchBookmark.Source], name: String, pending: Bool,
               preferIncoming: Bool = false, resumeSource: WatchBookmark.ResumeSource? = nil,
               episode: WatchBookmark.Episode? = nil) {
        let matches = matchingIDs(for: sources).compactMap { records[$0] }
            .sorted { $0.order > $1.order }.map(\.bookmark)
        let previous = matches.compactMap(\.state).max { $1.isNewer(than: $0) }
        let preference = (matches.compactMap(\.resumeSource) + [resumeSource].compactMap { $0 })
            .max { $0.selectedAt < $1.selectedAt }
        var seen = Set<WatchBookmark.Source>()
        let aliases = (sources + matches.flatMap(\.sources) + [preference?.source].compactMap { $0 })
            .filter { seen.insert($0).inserted }
        let winner: WatchState
        if let previous, !preferIncoming, previous.matches(state) || previous.isNewer(than: state) {
            winner = previous
        } else {
            winner = state
        }
        let removedAt = matches.compactMap(\.removedFromContinueWatchingAt).max()
        let resumed = winner.position.resumeAt > 0 &&
            (preferIncoming || removedAt.map { winner.date > $0 } == true)
        let bookmark = WatchBookmark(id: matches.first?.id ?? UUID(), name: name,
                                     sources: aliases, position: winner.position, state: winner,
                                     pending: pending || matches.contains { $0.pending == true }, resumeSource: preference,
                                     removedFromContinueWatchingAt: resumed ? nil : removedAt,
                                     nextEpisodeAt: winner.played ? nil : matches.compactMap(\.nextEpisodeAt).max(),
                                     plexOnDeck: winner.played ? nil : Set(matches.compactMap(\.plexOnDeck).joined()),
                                     episode: WatchBookmark.Episode.combining([episode].compactMap { $0 } + matches.compactMap(\.episode)))
        var changes: [UUID: WatchHistoryStore.Change] = [:]
        for match in matches where match.id != bookmark.id {
            remove(match.id)
            changes[match.id] = .remove
        }
        order += 1
        let record = StoredWatchBookmark(bookmark: bookmark, order: order)
        update(record)
        changes[bookmark.id] = .save(record)
        persist(changes, immediate: preferIncoming)
    }

    func suggestNextEpisode(_ entry: LibraryEntry, at date: Date) {
        updateNextEpisode(entry) { bookmark in
            guard date > (bookmark.removedFromContinueWatchingAt ?? .distantPast) else { return }
            bookmark.nextEpisodeAt = max(bookmark.nextEpisodeAt ?? .distantPast, date)
            bookmark.removedFromContinueWatchingAt = nil
        }
    }

    func rememberEpisode(_ entry: LibraryEntry) {
        guard let episode = WatchBookmark.Episode(entry),
              let bookmark = bookmark(for: entry), var record = records[bookmark.id],
              let combined = WatchBookmark.Episode.combining([episode, bookmark.episode].compactMap { $0 }),
              combined != bookmark.episode else { return }
        record.bookmark.episode = combined
        update(record)
        persist([bookmark.id: .save(record)])
    }

    func updatePlexOnDeck(_ titles: [MediaTitle], libraryID: String) {
        let sources = Set(titles.map(WatchBookmark.Source.init))
        batchUpdates {
            for (id, var record) in records {
                guard let previous = record.bookmark.plexOnDeck else { continue }
                let remaining = previous.filter { $0.libraryID != libraryID || sources.contains($0) }
                guard remaining != previous else { continue }
                record.bookmark.plexOnDeck = remaining.isEmpty ? nil : remaining
                if record.bookmark.state == nil, record.bookmark.nextEpisodeAt == nil,
                   remaining.isEmpty, record.bookmark.removedFromContinueWatchingAt == nil {
                    remove(id)
                    persist([id: .remove])
                } else {
                    update(record)
                    persist([id: .save(record)])
                }
            }
            for title in titles {
                updateNextEpisode(LibraryEntry(title)) { bookmark in
                    bookmark.plexOnDeck = (bookmark.plexOnDeck ?? []).union([WatchBookmark.Source(title)])
                }
            }
        }
    }

    private func updateNextEpisode(_ entry: LibraryEntry, change: (inout WatchBookmark) -> Void) {
        let sources = entry.sources.map(WatchBookmark.Source.init)
        let existing = bookmark(for: sources)
        guard existing?.state?.played != true else { return }
        var bookmark = existing ?? WatchBookmark(id: UUID(), name: entry.title.displayName, sources: sources,
                                                 position: WatchPosition(seconds: 0, duration: nil))
        let previous = bookmark
        change(&bookmark)
        bookmark.episode = WatchBookmark.Episode.combining([WatchBookmark.Episode(entry), bookmark.episode].compactMap { $0 })
        guard bookmark.nextEpisodeAt != previous.nextEpisodeAt || bookmark.plexOnDeck != previous.plexOnDeck ||
                bookmark.episode != previous.episode else { return }
        let aliases = sources.filter { !bookmark.sources.contains($0) }
        bookmark.sources += aliases
        order += 1
        let record = StoredWatchBookmark(bookmark: bookmark, order: order)
        update(record)
        persist([bookmark.id: .save(record)])
    }

    func removeFromContinueWatching(_ id: UUID) {
        guard var record = records[id], record.bookmark.isInContinueWatching else { return }
        record.bookmark.removedFromContinueWatchingAt = max(.now, record.bookmark.state?.date ?? .distantPast)
        records[id] = record
        persist([id: .save(record)], immediate: true)
    }

    func visibleBookmark(_ id: UUID) -> WatchBookmark? {
        guard let bookmark = records[id]?.bookmark, bookmark.isInContinueWatching else { return nil }
        return bookmark
    }

    func finishSync(_ bookmark: WatchBookmark) {
        guard var record = records[bookmark.id], record.bookmark.state == bookmark.state else { return }
        record.bookmark.pending = false
        records[bookmark.id] = record
        persist([bookmark.id: .save(record)])
    }

    func contains(_ bookmark: WatchBookmark) -> Bool {
        guard let stored = records[bookmark.id]?.bookmark else { return false }
        return stored.state == bookmark.state
    }

    func discoveredLibraries(_ ids: [String]) {
        let key = "riftWatchHistory.knownLibraries"
        let known = Set(defaults.stringArray(forKey: key) ?? [])
        let discovered = Set(ids).subtracting(known)
        guard !discovered.isEmpty else { return }
        defaults.set(Array(known.union(discovered)), forKey: key)
        var changes: [UUID: WatchHistoryStore.Change] = [:]
        for (id, var record) in records where record.bookmark.state != nil && record.bookmark.pending != true {
            record.bookmark.pending = true
            records[id] = record
            changes[id] = .save(record)
        }
        persist(changes, immediate: true)
    }

    func removePlexSources() {
        var changes: [UUID: WatchHistoryStore.Change] = [:]
        for (id, var record) in records {
            let bookmark = record.bookmark
            let sources = bookmark.sources.filter { !$0.isPlex }
            if sources.isEmpty {
                remove(id)
                changes[id] = .remove
            } else if sources.count != bookmark.sources.count || bookmark.resumeSource?.source.isPlex == true {
                let resumeSource = bookmark.resumeSource.flatMap { $0.source.isPlex ? nil : $0 }
                record.bookmark.sources = sources
                record.bookmark.resumeSource = resumeSource
                record.bookmark.plexOnDeck = nil
                update(record)
                changes[id] = .save(record)
            }
        }
        persist(changes, immediate: true)
    }

    func batchUpdates(_ updates: () -> Void) {
        batch = [:]
        updates()
        let changes = batch ?? [:]
        batch = nil
        persist(changes)
    }

    func stopPersisting() { store.stop() }
    func clearStorage() throws { try store.clear() }

    private func update(_ record: StoredWatchBookmark) {
        let id = record.bookmark.id
        let previous = unindex(id)
        records[id] = record
        for source in record.bookmark.sources { sourceIndex[source, default: []].insert(id) }
        if previous?.state != nil || record.bookmark.state != nil {
            refreshWatchStatus(Set((previous?.sources ?? []) + record.bookmark.sources))
        }
    }

    private func remove(_ id: UUID) {
        guard let previous = unindex(id), previous.state != nil else { return }
        refreshWatchStatus(Set(previous.sources))
    }

    private func unindex(_ id: UUID) -> WatchBookmark? {
        guard let previous = records.removeValue(forKey: id)?.bookmark else { return nil }
        for source in previous.sources {
            sourceIndex[source]?.remove(id)
            if sourceIndex[source]?.isEmpty == true { sourceIndex[source] = nil }
        }
        return previous
    }

    private func refreshWatchStatus(_ references: Set<WatchBookmark.Source>) {
        for source in references {
            let states = sourceIndex[source]?.compactMap { records[$0]?.bookmark.state } ?? []
            let played = states.contains { $0.played }
            if played && !playedSources.contains(source) { playedSources.insert(source) }
            if !played && playedSources.contains(source) { playedSources.remove(source) }
            let reset = !played && states.contains { $0.isUnwatchedReset }
            if reset && !resetSources.contains(source) { resetSources.insert(source) }
            if !reset && resetSources.contains(source) { resetSources.remove(source) }
        }
    }

    private func persist(_ changes: [UUID: WatchHistoryStore.Change], immediate: Bool = false) {
        if batch != nil {
            batch?.merge(changes) { _, latest in latest }
        } else {
            store.save(changes, immediate: immediate)
        }
    }
}

struct PlaybackSource: Sendable {
    let serverID: String
    let name: String
    let load: @MainActor @Sendable () async throws -> Clip

    @MainActor
    static func prepare(_ sources: [Self], afterFailure: Bool = false, isTrailer: Bool = false,
                        configure: (Clip) async throws -> Clip = { $0 },
                        opening: (String) -> Void) async throws -> Clip {
        var fallingBack = afterFailure || isTrailer
        var unavailable = Set<String>()
        var lastError: Error = isTrailer ? TrailerError.missing : LibrarySourceError.unavailable
        for (index, source) in sources.enumerated() where !unavailable.contains(source.serverID) {
            try Task.checkCancellation()
            opening(source.name)
            do {
                let loaded = try await source.load()
                var clip = try await configure(loaded)
                try Task.checkCancellation()
                clip.serverID = source.serverID
                clip.fallbackSources = sources.dropFirst(index + 1).filter { !unavailable.contains($0.serverID) }
                return clip
            } catch TrailerError.missing {
                try Task.checkCancellation()
            } catch {
                try Task.checkCancellation()
                let unreachable = PlaybackAvailability.isUnreachable(error)
                guard unreachable || fallingBack else { throw error }
                fallingBack = true
                if unreachable { unavailable.insert(source.serverID) }
                lastError = error
            }
        }
        throw lastError
    }
}

enum PlaybackAvailability {
    static func isUnreachable(_ error: Error) -> Bool {
        switch error {
        case LibrarySourceError.unavailable, PlexError.noSecureConnection: return true
        case PlexError.http(let code), JellyfinError.http(let code), EmbyError.http(let code):
            return retryableStatus(code)
        default: break
        }

        var current: NSError? = error as NSError
        for _ in 0..<8 {
            guard let failure = current else { break }
            if isUnreachable(domain: failure.domain, code: failure.code) { return true }
            current = failure.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    static func isUnreachable(domain: String, code: Int) -> Bool {
        if retryableStatus(code) { return true }
        guard domain == NSURLErrorDomain else { return false }
        let codes: Set<URLError.Code> = [
            .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed,
            .notConnectedToInternet, .secureConnectionFailed, .serverCertificateUntrusted,
            .serverCertificateHasBadDate, .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot
        ]
        return codes.contains(URLError.Code(rawValue: code))
    }

    private static func retryableStatus(_ code: Int) -> Bool {
        code == 408 || code == 429 || (500...599).contains(code)
    }
}

struct PlaybackScreen: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var session: PlaybackSession
    @State private var controlsVisible = true
    @State private var controlsActivity = UUID()
    @State private var controlPoster: UIImage?
    @State private var showingDetails = false
    @State private var showingDiagnostics = false
    #if RIFT_MKV_REMUX
    @State private var showingDiscBrowser = false
    @State private var pausedForDiscBrowser: PlaybackSession?
    #endif
    @AppStorage(UpNextEpisode.autoplayKey) private var autoplayNextEpisode = false
    @State private var upNext: UpNextEpisode?
    @State private var findingUpNext = false
    @State private var activePlaybackScene = false
    @State private var autoplayGeneration = UUID()
    @State private var nextLookupError = false
    @State private var nextLookupAttempt = 0
    @State private var countdown: UUID?
    @State private var secondsRemaining: Int?
    @State private var nextRequest: UUID?
    @State private var nextError: String?
    #if os(tvOS)
    @FocusState private var nextButtonFocused: Bool
    @FocusState private var sampleControlsFocus: SampleControlsFocus?
    @State private var showingSampleTimeEntry = false
    @State private var sampleTimeEntry = ""

    private enum SampleControlsFocus: Hashable { case reveal, back, playPause, forward, goToTime, settings, close }
    #endif

    private struct NextLookup: Equatable {
        let session: ObjectIdentifier
        let attempt: Int
    }

    private var showsUpNext: Bool { upNext != nil || nextLookupError }

    #if os(iOS)
    @State private var showingPlaybackSettings = false
    @State private var scrubPosition: Double?
    @State private var scrubbing = false
    #endif

    private var controlsCanFade: Bool {
        guard activePlaybackScene, !voiceOverEnabled, session.isPlaying, !session.opening,
              !session.reachedEnd, session.failure == nil, session.switchingSource == nil,
              !showsUpNext, !showingDetails, !showingDiagnostics else { return false }
        #if RIFT_MKV_REMUX
        if showingDiscBrowser { return false }
        #endif
        #if os(tvOS)
        return session.usingSampleBuffers && !showingSampleTimeEntry
        #else
        return !showingPlaybackSettings && !scrubbing
        #endif
    }

    private func showControls() {
        controlsActivity = UUID()
        setControlsVisible(true)
    }

    private func setControlsVisible(_ visible: Bool) {
        guard controlsVisible != visible else { return }
        #if os(tvOS)
        controlsVisible = visible
        #else
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { controlsVisible = visible }
        #endif
    }
    #if os(iOS) && !targetEnvironment(macCatalyst)
    private let duoCatalog: RiftCatalog?
    private let onlineTrailerEntry: LibraryEntry?
    @State private var onlineTrailer: OnlineTrailer?
    @State private var duoPane = DuoPane.nowPlaying
    @State private var portraitBookPane = DuoPane.libraries
    @State private var openedDuoLibraries = false

    private enum DuoPane {
        case nowPlaying, libraries
    }

    init(clip: Clip, duoCatalog: RiftCatalog) {
        _session = State(initialValue: PlaybackSession(clip: clip))
        self.duoCatalog = duoCatalog
        onlineTrailerEntry = clip.onlineTrailerEntry
    }
    #endif

    init(clip: Clip) {
        _session = State(initialValue: PlaybackSession(clip: clip))
        #if os(iOS) && !targetEnvironment(macCatalyst)
        duoCatalog = nil
        onlineTrailerEntry = clip.onlineTrailerEntry
        #endif
    }

    var body: some View {
        Group {
            #if os(iOS) && !targetEnvironment(macCatalyst)
            if #available(iOS 27.1, *), let duoCatalog {
                duoPlayer(catalog: duoCatalog)
            } else {
                fullScreenPlayer
            }
            #else
            fullScreenPlayer
            #endif
        }
        .sheet(isPresented: $showingDiagnostics) { DiagnosticsScreen() }
        #if RIFT_MKV_REMUX
        .sheet(isPresented: $showingDiscBrowser, onDismiss: resumeAfterDiscBrowser) {
            if let stream = session.discStream {
                BlurayDiscBrowser(name: session.clip.title, stream: stream) { playlist, start in
                    pausedForDiscBrowser = nil
                    showingDiscBrowser = false
                    if stream.bluray?.playlist == playlist, session.failure == nil {
                        session.scrub(to: start, autoplay: true)
                    } else {
                        var selection = BlurayPlayback.clip(url: stream.url, authorization: stream.bluray?.authorization,
                                                            access: stream.fileAccess, playlist: playlist, start: start,
                                                            displayTitle: session.clip.title)
                        if let details = session.clip.information {
                            let names = DiscSavedDetails.load(for: stream.url).partNames
                            let label = names[playlist] ?? String(format: "Playlist %05d", playlist)
                            selection.information = PlaybackInformation(subtitle: label, summary: details.summary,
                                                                        duration: nil, thumbnail: details.thumbnail,
                                                                        backdrop: details.backdrop)
                        }
                        replacePlayback(with: selection)
                    }
                }
            }
        }
        #endif
        #if os(tvOS)
        .alert("Playback Settings", isPresented: Binding(
            get: { session.configurationError != nil && session.failure == nil },
            set: { if !$0 { session.dismissConfigurationError() } }
        )) {
            Button("OK", role: .cancel) { session.dismissConfigurationError() }
        } message: {
            Text(session.configurationError ?? "")
        }
        #endif
        #if os(iOS) && !targetEnvironment(macCatalyst)
        .fullScreenCover(item: $onlineTrailer) { OnlineTrailerScreen(trailer: $0) }
        .task(id: session.failure != nil) {
            guard session.failure != nil, let onlineTrailerEntry,
                  let token = MediaServerAccountStore.trailerToken.loadValue(String.self) else { return }
            let result = try? await TMDBTrailerClient(token: token).trailer(for: onlineTrailerEntry)
            if !Task.isCancelled { onlineTrailer = result }
        }
        #endif
        .task(id: session.reachedEnd ? NextLookup(session: ObjectIdentifier(session), attempt: nextLookupAttempt) : nil) {
            await loadUpNext()
        }
        .task(id: countdown) {
            guard let countdown else { return }
            await runCountdown(countdown)
        }
        .task(id: nextRequest) {
            guard let nextRequest, let upNext else { return }
            await openNextEpisode(upNext, request: nextRequest)
        }
        .task(id: controlsCanFade && controlsVisible ? controlsActivity : nil) {
            guard controlsCanFade && controlsVisible else { return }
            do { try await Task.sleep(for: .seconds(4)) }
            catch { return }
            guard !Task.isCancelled, controlsCanFade else { return }
            setControlsVisible(false)
        }
        .onChange(of: controlsCanFade) { _, ready in
            if !ready { showControls() }
        }
        .task(id: session.clip.id) {
            controlPoster = nil
            let poster = await session.clip.information?.thumbnail()
            if !Task.isCancelled { controlPoster = poster }
        }
        .task(id: ObjectIdentifier(session)) { [session] in
            session.start()
            while !Task.isCancelled {
                session.updateDetails()
                do { try await Task.sleep(for: .milliseconds(500)) }
                catch { break }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.failedToPlayToEndTimeNotification)) { notice in
            if let item = notice.object as? AVPlayerItem {
                let error = notice.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                session.playbackFailed(for: item, error: error)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.playbackStalledNotification)) { notice in
            if let item = notice.object as? AVPlayerItem { session.playbackStalled(for: item) }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.didPlayToEndTimeNotification)) { notice in
            if let item = notice.object as? AVPlayerItem { session.finished(item) }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVPlayerItem.timeJumpedNotification)) { notice in
            if let item = notice.object as? AVPlayerItem { session.positionJumped(for: item) }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            activePlaybackScene = phase == .active
            if !activePlaybackScene {
                session.checkpoint()
                suppressAutoplay()
                nextRequest = nil
            }
        }
        .onChange(of: autoplayNextEpisode) { _, enabled in
            if !enabled { suppressAutoplay() }
        }
        .onChange(of: showingDiagnostics) { _, visible in
            if visible { suppressAutoplay() }
        }
        .onDisappear {
            clearUpNext()
            session.stop()
        }
        #if os(tvOS)
        .onExitCommand(perform: showsUpNext ? clearUpNext : nil)
        #endif
        .preferredColorScheme(.dark)
    }

    private func loadUpNext() async {
        let finished = session
        let retrying = nextLookupError
        clearUpNext()
        guard finished.reachedEnd, finished.findNextEpisode != nil else { return }
        let generation = autoplayGeneration
        findingUpNext = true
        defer { if !Task.isCancelled, session === finished { findingUpNext = false } }
        do {
            let episode = try await finished.upcomingEpisode()
            guard !Task.isCancelled, session === finished, finished.reachedEnd else { return }
            upNext = episode
            #if os(iOS)
            if episode != nil { showingPlaybackSettings = false }
            #endif
            if episode != nil, autoplayNextEpisode, activePlaybackScene, !showingDiagnostics, !retrying,
               autoplayGeneration == generation {
                secondsRemaining = UpNextEpisode.countdownSeconds
                countdown = UUID()
            }
        } catch {
            guard !Task.isCancelled, session === finished, finished.reachedEnd else { return }
            nextLookupError = true
        }
    }

    private func runCountdown(_ id: UUID) async {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(UpNextEpisode.countdownSeconds)
        for left in (1...UpNextEpisode.countdownSeconds).reversed() {
            guard !Task.isCancelled, countdown == id, session.reachedEnd else { return }
            secondsRemaining = left
            do { try await clock.sleep(until: deadline - .seconds(left - 1)) }
            catch { return }
        }
        guard !Task.isCancelled, countdown == id, session.reachedEnd, activePlaybackScene else { return }
        playNextNow()
    }

    private func playNextNow() {
        cancelCountdown()
        guard upNext != nil, nextRequest == nil, session.reachedEnd else { return }
        nextError = nil
        nextRequest = UUID()
    }

    private func openNextEpisode(_ episode: UpNextEpisode, request: UUID) async {
        let finished = session
        do {
            let clip = try await episode.load()
            guard !Task.isCancelled, request == nextRequest, session === finished, finished.reachedEnd else {
                for stream in clip.streams { await stream.stop?() }
                return
            }
            replacePlayback(with: clip)
        } catch {
            guard !Task.isCancelled, request == nextRequest, session === finished else { return }
            nextError = error.localizedDescription
            nextRequest = nil
        }
    }

    private func cancelCountdown() {
        countdown = nil
        secondsRemaining = nil
    }

    private func suppressAutoplay() {
        autoplayGeneration = UUID()
        cancelCountdown()
    }

    private func clearUpNext() {
        cancelCountdown()
        upNext = nil
        findingUpNext = false
        nextLookupError = false
        nextRequest = nil
        nextError = nil
    }

    private func replacePlayback(with clip: Clip) {
        clearUpNext()
        session.stop()
        session = PlaybackSession(clip: clip)
        showControls()
        showingDetails = false
        #if os(iOS)
        scrubPosition = nil
        #endif
        #if os(iOS) && !targetEnvironment(macCatalyst)
        duoPane = .nowPlaying
        #endif
    }

    @ViewBuilder private var nativePlayer: some View {
        #if RIFT_MKV_REMUX
        if let playback = session.samplePlayback {
            #if os(tvOS)
            sampleBufferTVPlayer(playback)
            #else
            SampleBufferSurface(layer: playback.layer)
            #endif
        } else {
            avPlayerView
        }
        #else
        avPlayerView
        #endif
    }

    #if os(tvOS) && RIFT_MKV_REMUX
    private func sampleBufferTVPlayer(_ playback: SampleBufferPlayback) -> some View {
        SampleBufferSurface(layer: playback.layer, displayCriteria: session.sampleDisplayCriteria)
            .overlay(alignment: .bottom) {
                ZStack {
                    if controlsVisible {
                        sampleBufferTVControls.transition(.opacity)
                    } else {
                        Button(action: showControls) {
                            Color.clear
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PlaybackRevealButtonStyle())
                        .focusEffectDisabled()
                        .accessibilityLabel("Show Playback Controls")
                        .focused($sampleControlsFocus, equals: .reveal)
                        .onMoveCommand { _ in showControls() }
                        .transition(.identity)
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: controlsVisible)
            }
            .defaultFocus($sampleControlsFocus, controlsVisible ? .playPause : .reveal)
            .onChange(of: controlsVisible) { _, visible in sampleControlsFocus = visible ? .playPause : .reveal }
            .onChange(of: sampleControlsFocus) { _, focus in
                if controlsVisible, let focus, focus != .reveal { showControls() }
            }
            .onPlayPauseCommand {
                showControls()
                session.togglePlayback()
            }
            .sheet(isPresented: $showingDetails) {
                PlaybackDetails(session: session, close: { showingDetails = false })
            }
            .alert("Go to Time", isPresented: $showingSampleTimeEntry) {
                TextField("MM:SS", text: $sampleTimeEntry).keyboardType(.numbersAndPunctuation)
                Button("Go") { session.goToTime(sampleTimeEntry) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Enter minutes and seconds, or hours, minutes and seconds.")
            }
    }

    private struct PlaybackRevealButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View { configuration.label }
    }

    private var sampleBufferTVControls: some View {
        HStack(alignment: .bottom, spacing: 22) {
            playbackPoster(height: 105)
            VStack(spacing: 8) {
                HStack(spacing: 16) {
                    Text(session.elapsed)
                    if let duration = session.duration, duration > 0 {
                        ProgressView(value: min(session.position, duration), total: duration)
                            .tint(.white)
                            .accessibilityLabel("Playback position")
                    } else {
                        Spacer()
                    }
                    Text(session.total)
                }
                .font(.caption2.monospacedDigit())
                sampleBufferTVButtons
            }
            .frame(maxWidth: .infinity)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 42)
        .padding(.top, 20)
        .padding(.bottom, 22)
        .frame(maxWidth: .infinity)
        .background(alignment: .bottom) { transportShade }
    }

    private var sampleBufferTVButtons: some View {
        HStack(spacing: 14) {
            Button("Back 10 Seconds", systemImage: "gobackward.10") {
                showControls()
                session.scrub(to: session.position - 10)
            }
            .focused($sampleControlsFocus, equals: .back)
            Button(session.isPlaying ? "Pause" : "Play", systemImage: session.isPlaying ? "pause.fill" : "play.fill") {
                showControls()
                session.togglePlayback()
            }
            .focused($sampleControlsFocus, equals: .playPause)
            Button("Forward 10 Seconds", systemImage: "goforward.10") {
                showControls()
                session.scrub(to: session.position + 10)
            }
            .focused($sampleControlsFocus, equals: .forward)
            Button("Go to Time", systemImage: "clock") {
                sampleTimeEntry = ""
                showingSampleTimeEntry = true
            }
            .focused($sampleControlsFocus, equals: .goToTime)
            Button("Playback Settings", systemImage: "gearshape") { showingDetails = true }
                .focused($sampleControlsFocus, equals: .settings)
            Button("Close Player", systemImage: "xmark") { dismiss() }
                .focused($sampleControlsFocus, equals: .close)
        }
        .labelStyle(.iconOnly)
    }
    #endif

    @ViewBuilder private func playbackPoster(height: CGFloat) -> some View {
        if let controlPoster {
            let width = controlPoster.size.height > 0
                ? height * min(1.65, max(0.55, controlPoster.size.width / controlPoster.size.height)) : height * 0.67
            Image(uiImage: controlPoster)
                .resizable()
                .scaledToFill()
                .frame(width: width, height: height)
                .clipShape(.rect(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.white.opacity(0.18)) }
                .accessibilityHidden(true)
        }
    }

    private var transportShade: some View {
        LinearGradient(colors: [.black.opacity(0.74), .black.opacity(0.43), .clear],
                       startPoint: .bottom, endPoint: .top)
            .ignoresSafeArea(.container, edges: [.bottom, .horizontal])
            .allowsHitTesting(false)
    }

    private var avPlayerView: some View {
        NativePlayer(session: session, menuRevision: session.menuRevision, interactive: !showsUpNext,
                     browseDisc: browseDisc, dismiss: { dismiss() })
            .id(ObjectIdentifier(session))
            .overlay {
                if session.usesLocalSubtitles {
                    TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                        LocalSubtitleOverlay(cues: session.visibleSubtitles, videoSize: session.subtitleVideoSize)
                    }
                    .allowsHitTesting(false)
                }
            }
    }

    private func browseDisc() {
        #if RIFT_MKV_REMUX
        if session.isPlaying && session.failure == nil && session.duration != nil {
            session.togglePlayback()
            if !session.isPlaying { pausedForDiscBrowser = session }
        }
        showingDiscBrowser = true
        #endif
    }

    #if RIFT_MKV_REMUX
    private func resumeAfterDiscBrowser() {
        if pausedForDiscBrowser === session, session.failure == nil, !session.isPlaying {
            session.togglePlayback()
        }
        pausedForDiscBrowser = nil
    }
    #endif

    @ViewBuilder private var discBrowserButton: some View {
        if session.discStream != nil {
            Button("Disc Titles and Chapters", systemImage: "opticaldisc", action: browseDisc)
                .accessibilityIdentifier("rift-disc-titles")
        }
    }

    private var fullScreenPlayer: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ZStack {
                nativePlayer.ignoresSafeArea()
                #if os(iOS)
                fullScreenControls
                #endif
                playbackFeedback
            }
            .allowsHitTesting(!showsUpNext)
            .accessibilityHidden(showsUpNext)
            upNextOverlay()
        }
    }

    @ViewBuilder private func upNextOverlay(fillsSafeArea: Bool = true) -> some View {
        if showsUpNext {
            ZStack {
                Color.black.opacity(0.7).ignoresSafeArea(edges: fillsSafeArea ? .all : [])
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 12) {
                    Text("Up Next").font(.headline).accessibilityAddTraits(.isHeader)
                    if let upNext {
                        Text(upNext.title).font(.title2.bold()).lineLimit(2)
                        if let subtitle = upNext.subtitle { Text(subtitle).foregroundStyle(.secondary) }
                        if let secondsRemaining {
                            Text("Playing in \(secondsRemaining) seconds")
                                .monospacedDigit()
                                .accessibilityIdentifier("rift-up-next-countdown")
                        }
                        if nextRequest != nil { ProgressView("Opening next episode…") }
                        if let nextError { Text(nextError).foregroundStyle(.secondary) }
                    } else {
                        Text("Rift couldn’t load the next episode.").foregroundStyle(.secondary)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack { upNextButtons }
                        VStack(alignment: .leading) { upNextButtons }
                    }
                }
                .padding(24)
                .frame(maxWidth: 620, alignment: .leading)
                .background(.black.opacity(0.9), in: .rect(cornerRadius: 16))
                .padding(16)
                #if os(tvOS)
                .focusSection()
                .defaultFocus($nextButtonFocused, true)
                #endif
            }
            .accessibilityIdentifier("rift-up-next")
        }
    }

    @ViewBuilder private var upNextButtons: some View {
        if upNext != nil {
            Button("Play Next", systemImage: "play.fill", action: playNextNow)
                .buttonStyle(.borderedProminent)
                .disabled(nextRequest != nil)
                .accessibilityIdentifier("rift-play-next")
                #if os(tvOS)
                .focused($nextButtonFocused)
                #endif
            if countdown != nil {
                Button("Cancel Autoplay", action: cancelCountdown)
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("rift-cancel-autoplay")
            }
        } else if nextLookupError {
            Button("Retry") { nextLookupAttempt += 1 }
                .buttonStyle(.borderedProminent)
                #if os(tvOS)
                .focused($nextButtonFocused)
                #endif
        }
        Button("Close Up Next", action: clearUpNext)
            .buttonStyle(.bordered)
            .accessibilityIdentifier("rift-close-up-next")
    }

    #if os(iOS)
    @ViewBuilder private var fullScreenControls: some View {
        if session.failure == nil {
            controlsRevealSurface
                .gesture(DragGesture(minimumDistance: 25).onEnded { drag in
                    if drag.translation.height > 40 && drag.translation.height > abs(drag.translation.width) {
                        showDetails(true)
                    }
                })
            if controlsVisible {
                playerControls.transition(.opacity)
            }
            if showingDetails {
                Color.black.opacity(0.45).ignoresSafeArea()
                    .onTapGesture { showDetails(false) }.accessibilityHidden(true)
                PlaybackDetails(session: session, close: { showDetails(false) })
                    .frame(maxWidth: 660, maxHeight: 450)
                    .clipShape(.rect(cornerRadius: 22))
                    .padding(.horizontal, 14)
                    .padding(.top, 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .accessibilityIdentifier("rift-player-info")
            }
        }
    }

    private var controlsRevealSurface: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(perform: showControls)
            .accessibilityHidden(true)
            .accessibilityIdentifier("rift-player-reveal-surface")
    }
    #endif

    @ViewBuilder private var playbackFeedback: some View {
        if (session.opening || session.switchingSource != nil) && session.failure == nil && !showingDetails {
            let message = session.switchingSource.map { "Switching to \($0)…" } ??
                (session.mode.usesServerStream ? "Opening server stream…" : "Opening video…")
            ProgressView(message)
                .padding(18)
                .background(.black.opacity(0.75), in: .rect(cornerRadius: 12))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
        }

        if findingUpNext {
            ProgressView("Finding the next episode…")
                .padding(18)
                .background(.black.opacity(0.75), in: .rect(cornerRadius: 12))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(false)
        }

        if let failure = session.failure {
            ContentUnavailableView {
                Label("Couldn’t Play This Video", systemImage: "exclamationmark.circle")
            } description: {
                Text(failure)
            } actions: {
                if session.preferences.quality == .original && session.canAdjustQuality {
                    Button("Use Automatic") { session.setQuality(.automatic) }
                        .buttonStyle(.borderedProminent)
                        .disabled(session.updatingPreferences)
                }
                discBrowserButton
                Button("Diagnostics") { showingDiagnostics = true }
                Button("Close") { dismiss() }.buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
        }
    }

    #if os(iOS) && !targetEnvironment(macCatalyst)
    private struct DuoPlaybackSplit {
        let video: CGRect
        let controls: CGRect
        let isPortraitBook: Bool

        @available(iOS 27.1, *)
        init?(geometry: GeometryProxy) {
            let size = geometry.size
            let bounds = CGRect(origin: .zero, size: size)
            let divisions = geometry.reservedRegions(kind: .division, layoutDirectionBehavior: .fixed)
            guard let fold = divisions.first?.frame.intersection(bounds), !fold.isEmpty else { return nil }
            isPortraitBook = fold.width >= fold.height
            if !isPortraitBook {
                guard fold.minX >= 240, size.width - fold.maxX >= 280 else { return nil }
                video = CGRect(x: 0, y: 0, width: fold.minX, height: size.height)
                controls = CGRect(x: fold.maxX, y: 0, width: size.width - fold.maxX, height: size.height)
            } else {
                guard fold.minY >= 160, size.height - fold.maxY >= 220, size.width >= 280 else { return nil }
                video = CGRect(x: 0, y: 0, width: size.width, height: fold.minY)
                controls = CGRect(x: 0, y: fold.maxY, width: size.width, height: size.height - fold.maxY)
            }
        }
    }

    @available(iOS 27.1, *)
    private func duoPlayer(catalog: RiftCatalog) -> some View {
        GeometryReader { geometry in
            let split = DuoPlaybackSplit(geometry: geometry)
            let video = split?.video ?? CGRect(origin: .zero, size: geometry.size)
            let isPortraitBook = split?.isPortraitBook == true
            ZStack {
                Color.black.ignoresSafeArea()
                ZStack {
                    ZStack {
                        nativePlayer.ignoresSafeArea(.container, edges: split == nil ? .all : [])
                        if split == nil { fullScreenControls }
                        if !isPortraitBook || session.failure == nil { playbackFeedback }
                    }
                    .allowsHitTesting(!isPortraitBook && !showsUpNext)
                    .accessibilityHidden(showsUpNext)
                    if split != nil && !showsUpNext { controlsRevealSurface }
                    if !isPortraitBook { upNextOverlay() }
                }
                .frame(width: video.width, height: video.height)
                .position(x: video.midX, y: video.midY)
                if let controls = split?.controls {
                    ZStack {
                        duoControls(catalog: catalog, pane: isPortraitBook ? $portraitBookPane : $duoPane)
                            .allowsHitTesting(!isPortraitBook || !showsUpNext)
                            .accessibilityHidden(isPortraitBook && showsUpNext)
                        if isPortraitBook {
                            if session.failure != nil { playbackFeedback }
                            upNextOverlay(fillsSafeArea: false)
                        }
                    }
                    .frame(width: controls.width, height: controls.height)
                    .clipped()
                    .position(x: controls.midX, y: controls.midY)
                }
            }
            .onChange(of: split != nil) {
                showingDetails = false
                scrubPosition = nil
                scrubbing = false
                showControls()
            }
        }
    }

    private func duoControls(catalog: RiftCatalog, pane: Binding<DuoPane>) -> some View {
        let selection = pane.wrappedValue
        return VStack(spacing: 8) {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text(session.clip.title)
                        .font(.headline)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    discBrowserButton.labelStyle(.iconOnly).buttonStyle(.bordered)
                    Button("Close Player", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                }
                .padding(.horizontal, 12)

                if session.failure == nil {
                    controlsBar().padding(.horizontal, 8)
                }
            }
            .opacity(controlsVisible ? 1 : 0)
            .allowsHitTesting(controlsVisible)
            .accessibilityHidden(!controlsVisible)
            .overlay {
                if !controlsVisible { controlsRevealSurface }
            }

            Picker("Playback Pane", selection: pane) {
                Text("Now Playing").tag(DuoPane.nowPlaying)
                Text("Libraries").tag(DuoPane.libraries)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12)
            .accessibilityIdentifier("rift-duo-playback-pane")
            .onChange(of: selection, initial: true) {
                if selection == .libraries { openedDuoLibraries = true }
                showControls()
            }

            ZStack {
                PlaybackDetails(session: session, showsTitle: false)
                    .opacity(selection == .nowPlaying ? 1 : 0)
                    .allowsHitTesting(selection == .nowPlaying)
                    .accessibilityHidden(selection != .nowPlaying)
                if openedDuoLibraries || selection == .libraries {
                    DuoPlaybackBrowser(catalog: catalog, play: openDuoClip)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .opacity(selection == .libraries ? 1 : 0)
                        .allowsHitTesting(selection == .libraries)
                        .accessibilityHidden(selection != .libraries)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.top, 8)
        .foregroundStyle(.white)
        .background(.black)
    }

    private func openDuoClip(_ clip: Clip) {
        replacePlayback(with: clip)
    }
    #endif

    #if os(iOS)
    private func showDetails(_ visible: Bool) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.23)) { showingDetails = visible }
    }

    private var playerControls: some View {
        VStack {
            Spacer()
            controlsBar(showsScreenActions: true)
                .padding(.horizontal, 14)
                .padding(.top, 12)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity)
                .background(alignment: .bottom) { transportShade }
        }
        .tint(.white)
        .foregroundStyle(.white)
        .accessibilityHidden(showingDetails)
    }

    private func controlsBar(showsScreenActions: Bool = false) -> some View {
        HStack(alignment: .bottom, spacing: 12) {
            playbackPoster(height: 60)
            transportButtons(showsScreenActions: showsScreenActions)
        }
        .frame(maxWidth: .infinity)
    }

    private func transportButtons(showsScreenActions: Bool) -> some View {
        VStack(spacing: 3) {
            let position = scrubPosition ?? session.position
            HStack(spacing: 9) {
                Text(PlaybackSession.timeLabel(position))
                    .accessibilityIdentifier("rift-player-elapsed")
                if let duration = session.duration {
                    Slider(value: Binding(
                        get: { min(position, duration) },
                        set: { scrubPosition = $0 }
                    ), in: 0...duration, onEditingChanged: { isEditing in
                        scrubbing = isEditing
                        showControls()
                        if !isEditing, let scrubPosition {
                            session.scrub(to: scrubPosition)
                            self.scrubPosition = nil
                        }
                    })
                    .accessibilityLabel("Playback position")
                    .accessibilityIdentifier("rift-player-timeline")
                    .tint(Color(red: 0.47, green: 0.79, blue: 1))
                } else {
                    Capsule().fill(.white.opacity(0.25)).frame(height: 3).frame(maxWidth: .infinity)
                }
                Text(session.total)
                    .accessibilityIdentifier("rift-player-duration")
            }
            .font(.caption2.monospacedDigit())
            HStack(spacing: 4) {
                playerButton("Back 10 Seconds", icon: "gobackward.10") { session.scrub(to: session.position - 10) }
                playerButton(session.isPlaying ? "Pause" : "Play", icon: session.isPlaying ? "pause.fill" : "play.fill") {
                    session.togglePlayback()
                }
                .accessibilityIdentifier("rift-player-play-pause")
                playerButton("Forward 10 Seconds", icon: "goforward.10") { session.scrub(to: session.position + 10) }
                Spacer(minLength: 0)
                if session.updatingPreferences { ProgressView().controlSize(.small).accessibilityLabel("Applying playback settings") }
                playerButton("Playback Settings", icon: "gearshape") { showingPlaybackSettings.toggle() }
                    .accessibilityIdentifier("rift-player-settings")
                    .popover(isPresented: $showingPlaybackSettings) {
                        PlaybackOptions(session: session)
                            .presentationCompactAdaptation(.popover)
                    }
                if showsScreenActions {
                    discBrowserButton.labelStyle(.iconOnly)
                    playerButton("Details", icon: "info.circle") { showDetails(true) }
                        .accessibilityHint("Swipe down on the video to open details")
                    playerButton("Close", icon: "xmark", action: { dismiss() })
                }
            }
            .font(.body)
            .buttonStyle(.plain)
            if let error = session.configurationError {
                Text(error).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func playerButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button {
            showControls()
            action()
        } label: {
            Label(title, systemImage: icon).labelStyle(.iconOnly).frame(width: 40, height: 44)
                .contentShape(Rectangle())
        }
    }

    #endif
}

@MainActor
@Observable
private final class PlaybackSession {
    // Jellyfin and Emby track a single Now Playing item per device, including across player screens.
    private static var latestReportTask: Task<Void, Never>?

    struct MenuRevision: Equatable {
        let quality: PlaybackQuality?
        let speed: PlaybackSpeed
        let audio: [PlaybackMenuOption]
        let subtitles: [PlaybackMenuOption]
        let busy: Bool
    }

    private(set) var clip: Clip
    let player: AVPlayer
    private var item: AVPlayerItem?
    private var streamIndex = 0
    private let logSession = UUID()
    private var loggedPlaybackStart = false
    private var loggedRouteOpen = false
    private var outputLogTask: Task<Void, Never>?
    private var startedAt = ContinuousClock.now
    private var seekTarget: Double?
    private var stallStartedAt: ContinuousClock.Instant?
    private var bufferingObservation: (started: ContinuousClock.Instant, recorded: Bool)?
    private var seekTask: Task<Void, Never>?
    private var detailsTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var subtitleTask: Task<Void, Never>?
    private var externalSubtitleCues: [SubtitleCue] = []
    private var bufferedDirectPlay: BufferedDirectPlay?
    private var bufferedGeneration: UUID?
    private var bufferedOrigin: BufferedMediaOrigin?
    #if RIFT_MKV_REMUX
    private var localRemux: LocalMKVSession?
    private var localRemuxTask: Task<Void, Never>?
    private var localSeekDeadline: ContinuousClock.Instant?
    private(set) var samplePlayback: SampleBufferPlayback?
    private var samplePlaybackFailed = false
    private var lastSampleRecoveryPosition: Double?
    private var lastRangeRecoveryLog: ContinuousClock.Instant?
    private var useAVPlayerForSession = false
    #if os(tvOS)
    private(set) var sampleDisplayCriteria: AVDisplayCriteria?
    #endif
    #endif
    private var checkIn: PlaybackCheckIn?
    private var reportTask: Task<Void, Never>?
    private var lastReportedAt: ContinuousClock.Instant?
    private var lastReportedState: PlaybackReport.State?
    private var reportPositionJump = false
    private var groupsLoaded = false
    private var audioGroup: AVMediaSelectionGroup?
    private var subtitleGroup: AVMediaSelectionGroup?
    private let saveProgress: (@MainActor @Sendable (WatchPosition) -> Void)?
    private let watchPlayback: (@MainActor @Sendable (UUID, Bool) -> Void)?
    let findNextEpisode: (@MainActor @Sendable (String?) async throws -> UpNextEpisode?)?
    private var nextEpisodeTask: Task<UpNextEpisode?, Error>?
    private var watchPlaybackID: UUID?
    private var lastSavedPosition: Double?
    private(set) var reachedEnd = false
    private var resumeAfterSeek = true
    private var preferredAudioName: String?
    private var preferredSubtitleName: String?
    private var nativeSubtitlesOff = false
    private var configurationTask: Task<Void, Never>?
    private(set) var preferences = PlaybackPreferences()
    private(set) var speed = PlaybackSpeed.normal
    private(set) var configurationError: String?
    private(set) var updatingPreferences = false
    private(set) var position = 0.0
    private(set) var duration: Double?
    private(set) var isPlaying = true
    private(set) var audioOptions: [PlaybackMenuOption] = []
    private(set) var subtitleOptions: [PlaybackMenuOption] = []
    private(set) var audio = "Detecting…"
    private(set) var subtitles = "Detecting…"
    private(set) var failure: String?
    private(set) var opening = true
    private(set) var switchingSource: String?

    private var otherServers: [PlaybackSource] {
        clip.fallbackSources.filter { $0.serverID != (bufferedOrigin?.serverID ?? clip.serverID) }
    }

    var playbackSource: String { bufferedOrigin?.name ?? clip.source }

    var usingSampleBuffers: Bool {
        #if RIFT_MKV_REMUX
        samplePlayback != nil
        #else
        false
        #endif
    }

    func prepareAirPlay() {
        #if RIFT_MKV_REMUX
        guard samplePlayback != nil else { return }
        useAVPlayerForSession = true
        reopenLocalWithAVPlayer(reason: "Switching to AVPlayer for AirPlay")
        #endif
    }

    var mode: Clip.Stream.Mode { clip.streams[streamIndex].mode }

    var discStream: Clip.Stream? {
        let stream = clip.streams[streamIndex]
        return stream.bluray == nil ? nil : stream
    }
    private var itemTimeOffset: Double {
        #if RIFT_MKV_REMUX
        return localRemux?.sourceStart ?? 0
        #else
        return 0
        #endif
    }

    private var currentSourceTime: Double {
        #if RIFT_MKV_REMUX
        if let samplePlayback { return samplePlayback.position }
        #endif
        return player.currentTime().seconds + itemTimeOffset
    }

    private var playbackIsReady: Bool {
        #if RIFT_MKV_REMUX
        if let samplePlayback { return samplePlayback.isReady }
        #endif
        return item?.status == .readyToPlay
    }

    private var playbackStatus: AVPlayer.TimeControlStatus {
        #if RIFT_MKV_REMUX
        if let samplePlayback {
            if samplePlayback.isPlaying { return .playing }
            return isPlaying ? .waitingToPlayAtSpecifiedRate : .paused
        }
        #endif
        return player.timeControlStatus
    }

    var usesLocalSubtitles: Bool { clip.streams[streamIndex].localSubtitle != nil }
    var subtitleVideoSize: CGSize { item?.presentationSize ?? .zero }

    var visibleSubtitles: [SubtitleCue] {
        guard seekTarget == nil else { return [] }
        let seconds = currentSourceTime
        #if RIFT_MKV_REMUX
        if case .embedded = clip.streams[streamIndex].localSubtitle, let localRemux {
            return localRemux.subtitles(at: seconds)
        }
        #endif
        return SubtitleCue.visible(in: externalSubtitleCues, at: seconds)
    }

    var elapsed: String { Self.timeLabel(position) }
    var total: String { duration.map(Self.timeLabel) ?? "–:–" }
    var canAdjustQuality: Bool { clip.configure != nil }
    private var awaitingNativeTracks: Bool {
        !groupsLoaded && clip.streams[streamIndex].nativeTracks != nil
    }
    var qualityValue: String {
        preferences.quality.limits == nil ? "\(preferences.quality.rawValue) · \(mode.rawValue)"
            : preferences.quality.rawValue
    }
    var menuRevision: MenuRevision {
        MenuRevision(quality: canAdjustQuality ? preferences.quality : nil, speed: speed,
                     audio: audioOptions, subtitles: subtitleOptions, busy: updatingPreferences)
    }

    static func timeLabel(_ seconds: Double) -> String {
        WatchPosition(seconds: seconds, duration: nil).timeLabel
    }

    init(clip: Clip) {
        self.clip = clip
        saveProgress = clip.saveProgress
        watchPlayback = clip.watchPlayback
        findNextEpisode = clip.findNextEpisode
        player = AVPlayer()
        duration = clip.information?.duration
    }

    func start() {
        guard item == nil, !usingSampleBuffers, recoveryTask == nil, failure == nil else { return }
        beginWatchPlayback()
        open(at: clip.resumeAt)
    }

    private func recordPlayback(_ event: PlaybackLog.Event, _ details: String = "") {
        guard clip.streams.indices.contains(streamIndex) else { return }
        PlaybackLog.shared.record(event, session: logSession, mode: mode, details: details)
    }

    private var playbackInputDescription: String {
        let routes = clip.streams.map(\.mode.rawValue).joined(separator: ", ")
        let source = clip.playbackLogSource
        let audio = clip.serverTracks.filter { $0.kind == .audio }
        let fileDefault = audio.first { $0.id == source?.defaultAudio }
            ?? audio.first(where: \.isDefault) ?? audio.first
        let selected = audio.first { $0.id == clip.selectedServerAudio }
            ?? audio.first(where: \.isDefault) ?? fileDefault
        let subtitles: String
        switch clip.selectedServerSubtitles ?? preferences.subtitles {
        case .automatic: subtitles = "automatic"
        case .off: subtitles = "off"
        case .track: subtitles = "enabled"
        }
        var fields = [
            "Quality \(preferences.quality.rawValue)", "Routes \(routes)",
            "Default audio \(PlaybackLog.formatCode(fileDefault?.codec) ?? "unknown")",
            "Selected audio \(PlaybackLog.formatCode(selected?.codec) ?? "unknown")",
            "Subtitles \(subtitles)"
        ]
        if let source {
            let container = PlaybackLog.formatCode(source.container) ?? "unknown container"
            let video = PlaybackLog.formatCode(source.video) ?? "unknown video"
            var format = "Source \(source.provider.rawValue) \(container) \(video)"
            if let width = source.width, let height = source.height, width > 0, height > 0 {
                format += " \(width)×\(height)"
            }
            fields.insert(format, at: 0)
            fields.append("Repackaging: \(source.eligibility.rawValue)")
        }
        return fields.joined(separator: " · ")
    }

    private func open(at time: Double, allowBuffering: Bool = true, autoplay: Bool = true) {
        guard clip.streams.indices.contains(streamIndex) else {
            RiftDiagnostics.shared.record(.openPlayer, reason: .invalidPlayerState)
            failure = "Rift couldn’t open the video player."
            endWatchPlayback()
            return
        }
        startedAt = .now
        stallStartedAt = nil
        #if RIFT_MKV_REMUX
        lastRangeRecoveryLog = nil
        #endif
        seekTarget = time > 0 ? time : nil
        position = time
        resumeAfterSeek = autoplay
        isPlaying = autoplay
        groupsLoaded = false
        audioGroup = nil
        subtitleGroup = nil
        audioOptions = []
        subtitleOptions = []
        opening = true
        audio = "Detecting…"
        subtitles = "Detecting…"
        let stream = clip.streams[streamIndex]
        loggedPlaybackStart = false
        loggedRouteOpen = true
        let plexRoute = clip.playbackLogSource?.provider == .plex ? stream.route : nil
        let connection = plexRoute.map { " · Connection \($0)" } ?? ""
        recordPlayback(.opening, playbackInputDescription + connection + " · Position \(Self.timeLabel(time))")
        if case .externalSRT(let url) = stream.localSubtitle {
            subtitleTask = Task { [weak self] in
                do {
                    let cues = try await LocalSubtitle.download(url)
                    guard let self, !Task.isCancelled else { return }
                    externalSubtitleCues = cues
                } catch {
                    guard let self, !Task.isCancelled else { return }
                    recordPlayback(.failed, "Could not load the SRT track")
                    if clip.streams.indices.contains(streamIndex + 1) {
                        advanceStream(at: seekTarget ?? position, autoplay: resumeAfterSeek)
                    } else {
                        failure = "Rift couldn’t load the selected subtitles."
                        closeStream()
                        endWatchPlayback()
                    }
                }
            }
        }
        #if RIFT_MKV_REMUX
        if stream.mode == .localRemux {
            let codec = (clip.playbackLogSource?.video ?? clip.codec)?.lowercased()
            let container = clip.playbackLogSource?.container?.lowercased() ?? ""
            if !samplePlaybackFailed, !useAVPlayerForSession, !SampleBufferPlayback.hasAirPlayOutput,
               (codec == "hevc" || codec == "h265"), ["mkv", "mp4", "m4v", "mov"].contains(container),
               stream.localSubtitle == nil,
               let plan = stream.localPlan, plan.decoder == .dts || plan.decoder == .trueHD {
                seekTarget = time
                samplePlayback = SampleBufferPlayback(url: stream.url, plan: plan, start: time,
                                                      largerSequentialReads: plexRoute == "Local")
                recordPlayback(.opening, "Sample-buffer playback · No local HTTP listener")
                return
            }
            // AVPlayer otherwise starts a growing HLS playlist near its live edge.
            seekTarget = time
            let remux = LocalMKVSession(source: stream.url, audio: stream.localPlan, subtitle: stream.localSubtitle, start: time,
                                        disc: stream.bluray, largerSequentialReads: plexRoute == "Local")
            localRemux = remux
            localRemuxTask = Task { [weak self] in
                do {
                    let url = try await remux.start()
                    guard let self, !Task.isCancelled, localRemux === remux else { return }
                    if duration == nil { duration = remux.sourceDuration }
                    installItem(AVPlayerItem(url: url))
                } catch {
                    guard let self, !Task.isCancelled, localRemux === remux else { return }
                    let reason = remux.failureCode.map { "FFmpeg \($0)" }
                        ?? PlaybackLog.errorCode(error) ?? "Could not prepare local HLS"
                    let details = remux.readFailure.map { "\(reason) · \($0)" } ?? reason
                    recordPlayback(.failed, details)
                    localRemuxFailed(at: seekTarget ?? position, autoplay: resumeAfterSeek, code: remux.failureCode,
                                     message: stream.bluray == nil ? nil : BlurayPlayback.failure(remux.failureCode))
                }
            }
            return
        }
        #endif
        let next: AVPlayerItem
        if stream.authorization != nil || (allowBuffering && !clip.isTrailer && stream.mode == .original &&
            stream.url.scheme == "https" && clip.serverID != nil && !otherServers.isEmpty) {
            let generation = UUID()
            let primary = BufferedMediaOrigin(url: stream.url, serverID: clip.serverID ?? "personal-files", name: clip.source,
                                              route: stream.route, report: stream.report, authorization: stream.authorization)
            let loader = BufferedDirectPlay(primary: primary, candidates: otherServers) { [weak self] origin in
                await self?.bufferedSourceChanged(to: origin, generation: generation)
            }
            bufferedGeneration = generation
            bufferedDirectPlay = loader
            next = loader.makeItem()
        } else {
            next = AVPlayerItem(url: stream.url)
        }
        installItem(next)
    }

    private func installItem(_ next: AVPlayerItem) {
        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = clip.title as NSString
        var metadata = [title]
        if let summary = clip.information?.summary, !summary.isEmpty {
            let description = AVMutableMetadataItem()
            description.identifier = .commonIdentifierDescription
            description.value = summary as NSString
            metadata.append(description)
        }
        next.externalMetadata = metadata
        item = next
        player.replaceCurrentItem(with: next)
        if seekTarget == nil && resumeAfterSeek && !awaitingNativeTracks { player.play() }
    }

    #if RIFT_MKV_REMUX
    private func restartLocalPlayback(at time: Double) {
        recordPlayback(.seek, "Reopening the original file at \(Self.timeLabel(time))")
        let autoplay = resumeAfterSeek
        closeStream()
        open(at: time, autoplay: autoplay)
    }

    private func localRemuxFailed(at time: Double, autoplay: Bool, code: Int32? = nil, message: String? = nil) {
        let alternatives = otherServers
        if code == -EIO, !clip.streams[streamIndex].url.isFileURL, !alternatives.isEmpty {
            switchServer(to: alternatives, at: time, tryCurrentServerRoutesIfUnavailable: true)
        } else if clip.streams.indices.contains(streamIndex + 1) {
            advanceStream(at: time, autoplay: autoplay)
        } else if !alternatives.isEmpty {
            switchServer(to: alternatives, at: time)
        } else {
            failure = message ?? "Rift couldn’t repackage this file for playback."
            closeStream()
            endWatchPlayback()
        }
    }
    #endif

    private func bufferedSourceChanged(to origin: BufferedMediaOrigin, generation: UUID) {
        guard bufferedGeneration == generation else { return }
        recordPlayback(.fallback, "Direct Play continued from another linked server")
        stopReporting()
        bufferedOrigin = origin
        stallStartedAt = nil
        updatePlaybackReport()
    }

    func stop() {
        if loggedRouteOpen {
            recordPlayback(.stopped, "Position \(elapsed)")
            loggedRouteOpen = false
        }
        savePosition(force: true)
        configurationTask?.cancel()
        configurationTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        switchingSource = nil
        closeStream()
        endWatchPlayback()
    }

    private func beginWatchPlayback() {
        guard let watchPlayback, watchPlaybackID == nil else { return }
        let id = UUID()
        watchPlaybackID = id
        watchPlayback(id, true)
    }

    private func endWatchPlayback() {
        if let watchPlayback, let id = watchPlaybackID {
            watchPlaybackID = nil
            let pending = reportTask
            // Let the server handle the final position before mirroring saved progress.
            Task {
                await pending?.value
                watchPlayback(id, false)
            }
        }
    }

    func upcomingEpisode() async throws -> UpNextEpisode? {
        prepareNextEpisode()
        do {
            return try await nextEpisodeTask?.value
        } catch {
            nextEpisodeTask = nil
            throw error
        }
    }

    private func prepareNextEpisode() {
        guard nextEpisodeTask == nil, let findNextEpisode else { return }
        let serverID = bufferedOrigin?.serverID ?? clip.serverID
        // Keep the Home suggestion lookup alive if the player is dismissed after the credits.
        nextEpisodeTask = Task { try await findNextEpisode(serverID) }
    }

    func finished(_ finishedItem: AVPlayerItem) {
        guard finishedItem === item else { return }
        finishPlayback()
    }

    private func finishPlayback() {
        guard !reachedEnd else { return }
        reachedEnd = true
        isPlaying = false
        stopReporting(completed: true)
        saveProgress?(WatchPosition(seconds: 0, duration: duration, completed: true))
        endWatchPlayback()
        prepareNextEpisode()
    }

    func positionJumped(for changedItem: AVPlayerItem) {
        guard changedItem === item else { return }
        reportPositionJump = true
    }

    func togglePlayback() {
        #if RIFT_MKV_REMUX
        if let samplePlayback {
            if reachedEnd { scrub(to: 0, autoplay: true); return }
            isPlaying.toggle()
            resumeAfterSeek = isPlaying
            if isPlaying && !loggedPlaybackStart { startedAt = .now }
            samplePlayback.update(autoplay: isPlaying, rate: speed.rawValue)
            if !isPlaying { savePosition(force: true) }
            updatePlaybackReport()
            return
        }
        #endif
        guard let item else { return }
        if reachedEnd {
            lastSavedPosition = nil
            scrub(to: 0, autoplay: true)
        } else if seekTarget != nil || item.status != .readyToPlay || awaitingNativeTracks {
            resumeAfterSeek.toggle()
            isPlaying = resumeAfterSeek
            if resumeAfterSeek && seekTarget == nil && !awaitingNativeTracks { player.play() }
            else { player.pause() }
        } else if isPlaying {
            player.pause()
            isPlaying = false
            savePosition(force: true)
        } else {
            player.play()
            isPlaying = true
        }
    }

    func scrub(to time: Double, autoplay: Bool? = nil) {
        guard let duration, item?.status == .readyToPlay || mode == .localRemux else { return }
        resumeAfterSeek = autoplay ?? isPlaying
        if reachedEnd {
            nextEpisodeTask?.cancel()
            nextEpisodeTask = nil
            beginWatchPlayback()
        }
        reachedEnd = false
        seekTask?.cancel()
        seekTask = nil
        player.currentItem?.cancelPendingSeeks()
        let target = min(max(time, 0), max(duration - 0.01, 0))
        #if RIFT_MKV_REMUX
        if samplePlayback != nil {
            recordPlayback(.seek, "Reopening sample-buffer playback at \(Self.timeLabel(target))")
            let autoplay = resumeAfterSeek
            closeStream(keepReporting: true, keepSampleDisplay: true)
            open(at: target, autoplay: autoplay)
            return
        }
        if mode == .localRemux {
            let relativeTime = target - itemTimeOffset
            localSeekDeadline = nil
            localRemux?.cancelPreparedSeek()
            if localRemux?.keeps(relativeTime) != true || !itemCanSeek(to: relativeTime) {
                if localRemux?.prepareNearbySeek(to: relativeTime) == true {
                    localSeekDeadline = .now + .seconds(8)
                    player.pause()
                } else {
                    restartLocalPlayback(at: target)
                    return
                }
            }
        }
        #endif
        position = target
        seekTarget = target
        if let item, !awaitingNativeTracks { seek(item: item, to: target) }
    }

    #if os(tvOS)
    func goToTime(_ text: String) {
        let fields = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false)
        let values = fields.compactMap { Int($0) }
        guard (2...3).contains(fields.count), values.count == fields.count,
              values[0] >= 0, values.dropFirst().allSatisfy({ (0..<60).contains($0) }) else { return }
        scrub(to: values.reduce(0.0) { $0 * 60 + Double($1) })
    }
    #endif

    func setQuality(_ quality: PlaybackQuality) {
        var next = preferences
        next.quality = quality
        apply(next)
    }

    func dismissConfigurationError() { configurationError = nil }

    func setSpeed(_ speed: PlaybackSpeed) {
        guard player.defaultRate != speed.rawValue else { return }
        player.defaultRate = speed.rawValue
        if !reachedEnd, seekTarget == nil, player.timeControlStatus != .paused {
            player.rate = speed.rawValue
        }
        self.speed = speed
        reportPositionJump = true
    }

    func select(_ option: PlaybackMenuOption, kind: PlaybackTrack.Kind) {
        if option.selected { return }
        switch option.choice {
        case .native(let index):
            let group = kind == .audio ? audioGroup : subtitleGroup
            guard let group, group.options.indices.contains(index), let item else { return }
            let media = group.options[index]
            item.select(media, in: group)
            if kind == .audio {
                recordPlayback(.trackChanged, "Native audio \(PlaybackLog.formatCode(Self.codec(of: media)) ?? "unknown")")
            } else {
                recordPlayback(.trackChanged, "Native subtitles enabled")
            }
            if kind == .audio { preferredAudioName = media.displayName }
            else {
                preferredSubtitleName = media.displayName
                nativeSubtitlesOff = false
            }
            refreshTrackOptions(for: item)
        case .nativeOff:
            guard let subtitleGroup, let item else { return }
            item.select(nil, in: subtitleGroup)
            recordPlayback(.trackChanged, "Native subtitles off")
            preferredSubtitleName = nil
            nativeSubtitlesOff = true
            refreshTrackOptions(for: item)
        case .server(let id):
            var next = preferences
            if kind == .audio { next.audio = id }
            else { next.subtitles = .track(id) }
            apply(next)
        case .serverOff:
            var next = preferences
            next.subtitles = .off
            apply(next)
        }
    }

    private func apply(_ next: PlaybackPreferences) {
        guard next != preferences, let configure = clip.configure, !updatingPreferences, recoveryTask == nil else { return }
        updatingPreferences = true
        configurationError = nil
        configurationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    updatingPreferences = false
                    configurationTask = nil
                }
            }
            do {
                var updated = try await configure(next)
                try Task.checkCancellation()
                updated.serverID = clip.serverID
                updated.fallbackSources = clip.fallbackSources
                let time = seekTarget ?? position
                let autoplay = isPlaying
                let restartingAfterFailure = failure != nil
                savePosition(force: true)
                if preferences.audio != next.audio { preferredAudioName = nil }
                if preferences.subtitles != next.subtitles {
                    preferredSubtitleName = nil
                    nativeSubtitlesOff = false
                }
                closeStream()
                clip = updated
                preferences = next
                streamIndex = 0
                failure = nil
                if restartingAfterFailure { beginWatchPlayback() }
                open(at: time, autoplay: autoplay)
            } catch {
                guard !Task.isCancelled else { return }
                configurationError = (error as? OriginalPlaybackError)?.localizedDescription
                    ?? "Couldn’t apply playback settings."
                let reason = PlaybackLog.errorCode(error) ?? configurationError ?? "Playback settings unavailable"
                recordPlayback(.settingsRejected, "\(next.quality.rawValue) · \(reason)")
            }
        }
    }

    func savePosition(force: Bool = false) {
        guard let saveProgress, playbackIsReady, seekTarget == nil, !reachedEnd else { return }
        let seconds = currentSourceTime
        guard seconds.isFinite, seconds >= 0, seconds != lastSavedPosition else { return }
        guard lastSavedPosition != nil || seconds >= 0.5 else { return }
        guard force || abs(seconds - (lastSavedPosition ?? 0)) >= 5 else { return }
        let itemDuration = item?.duration.seconds ?? .nan
        let duration = mode == .localRemux ? (self.duration ?? (itemTimeOffset + itemDuration)) : itemDuration
        saveProgress(WatchPosition(seconds: seconds, duration: duration.isFinite && duration > 0 ? duration : nil))
        lastSavedPosition = seconds
    }

    func checkpoint() {
        savePosition(force: true)
        reportPositionJump = true
        updatePlaybackReport()
    }

    private func closeStream(keepReporting: Bool = false, keepSampleDisplay: Bool = false) {
        endBufferingObservation(resumed: false)
        #if RIFT_MKV_REMUX
        logRangeRecovery(force: true)
        #endif
        if !keepReporting { stopReporting() }
        seekTask?.cancel()
        seekTask = nil
        detailsTask?.cancel()
        detailsTask = nil
        outputLogTask?.cancel()
        outputLogTask = nil
        bufferedGeneration = nil
        bufferedDirectPlay?.stop()
        bufferedDirectPlay = nil
        bufferedOrigin = nil
        subtitleTask?.cancel()
        subtitleTask = nil
        externalSubtitleCues = []
        #if RIFT_MKV_REMUX
        #if os(tvOS)
        if !keepSampleDisplay { sampleDisplayCriteria = nil }
        #endif
        samplePlayback?.stop()
        samplePlayback = nil
        localRemuxTask?.cancel()
        localRemuxTask = nil
        localSeekDeadline = nil
        localRemux?.stop()
        localRemux = nil
        #endif
        guard item != nil else { return }
        if let metrics = item?.accessLog()?.events.last,
           metrics.numberOfStalls > 0 || metrics.numberOfDroppedVideoFrames > 0 {
            let counts = "Stalls \(max(0, metrics.numberOfStalls)) · Dropped video frames \(max(0, metrics.numberOfDroppedVideoFrames))"
            let rate = metrics.observedBitrate
            let bitrate = rate.isFinite && rate > 0 ? String(format: " · Observed bitrate %.1f Mbps", rate / 1_000_000) : ""
            recordPlayback(.streamMetrics, counts + bitrate)
        }
        let cleanup = clip.streams[streamIndex].stop
        player.pause()
        player.replaceCurrentItem(with: nil)
        item = nil
        if let cleanup {
            let previous = reportTask
            Task {
                await previous?.value
                await cleanup()
            }
        }
    }

    func playbackStalled(for pausedItem: AVPlayerItem) {
        guard pausedItem === item else { return }
        if !opening, stallStartedAt == nil { stallStartedAt = .now }
    }

    private func observeBuffering(_ status: AVPlayer.TimeControlStatus) {
        guard loggedPlaybackStart, isPlaying, seekTarget == nil, !reachedEnd,
              status == .waitingToPlayAtSpecifiedRate else {
            endBufferingObservation(resumed: status == .playing)
            return
        }
        let now = ContinuousClock.now
        if bufferingObservation == nil { bufferingObservation = (now, false) }
        if let buffering = bufferingObservation, !buffering.recorded, now - buffering.started >= .seconds(2) {
            bufferingObservation?.recorded = true
            recordPlayback(.buffering, "Position \(elapsed)")
        }
    }

    private func endBufferingObservation(resumed: Bool) {
        let buffering = bufferingObservation
        bufferingObservation = nil
        guard let buffering, buffering.recorded else { return }
        let outcome = resumed ? "Playback resumed" : "Playback did not resume on this route"
        recordPlayback(.bufferingEnded, "\(outcome) after \(Self.diagnosticDuration(since: buffering.started)) · Position \(elapsed)")
    }

    private static func diagnosticDuration(since start: ContinuousClock.Instant) -> String {
        let components = (ContinuousClock.now - start).components
        return String(format: "%.1f s", Double(components.seconds) + Double(components.attoseconds) / 1e18)
    }

    #if RIFT_MKV_REMUX
    private func logRangeRecovery(force: Bool = false) {
        if !force, let lastRangeRecoveryLog, .now - lastRangeRecoveryLog < .seconds(30) { return }
        guard let recovery = samplePlayback?.takeReadRecovery() ?? localRemux?.takeReadRecovery() else { return }
        lastRangeRecoveryLog = .now
        recordPlayback(.rangeRecovered, "Successful retries \(recovery.count) · \(recovery.lastCause) · Position \(elapsed)")
    }
    #endif

    func playbackFailed(for failedItem: AVPlayerItem, error: Error? = nil, timedOut: Bool = false) {
        guard failedItem === item, failure == nil else { return }
        let error = error ?? failedItem.error
        let event = failedItem.errorLog()?.events.last
        let stream = clip.streams[streamIndex]
        var issue = timedOut ? "Timed out while opening or buffering" : "Player could not read the stream"
        if let code = PlaybackLog.errorCode(error) { issue += " · \(code)" }
        if let status = event?.errorStatusCode, (400...599).contains(status) { issue += " · HTTP \(status)" }
        recordPlayback(.failed, issue + " · Position \(elapsed)")
        let recordedLocalFailure = error.map { RiftDiagnostics.shared.recordLocalPlaybackFailure($0, mode: stream.mode) } ?? false

        let seconds = currentSourceTime
        let resume = seekTarget ?? (seconds.isFinite && seconds >= 0 ? seconds : clip.resumeAt)
        let autoplay = isPlaying
        savePosition(force: true)
        if opening, stream.authorization == nil, let loader = bufferedDirectPlay, loader.unsupported || !loader.requestFailed {
            recordPlayback(.fallback, "Retrying without Rift’s network buffer")
            closeStream()
            open(at: resume, allowBuffering: false, autoplay: autoplay)
            return
        }
        let streamURL = bufferedOrigin?.url ?? stream.url
        if !recordedLocalFailure, streamURL.scheme == "https" || streamURL.scheme == "http",
           (error as? URLError)?.code != .cancelled, !(error is CancellationError) {
            let streamFailure: MediaServerFailure
            if let status = event?.errorStatusCode, (400...599).contains(status) {
                streamFailure = .http(status)
            } else if let networkError = error as? URLError {
                streamFailure = .network(networkError.code.rawValue)
            } else if let error = error as? BufferedPlaybackError, case .http(let status) = error {
                streamFailure = .http(status)
            } else {
                streamFailure = timedOut ? .playbackTimedOut : .streamFailed
            }
            MediaServerDiagnostics.shared.record(provider: nil, serverName: playbackSource, url: streamURL,
                                                 activity: .init(.play, title: clip.title), failure: streamFailure)
        }

        let alternatives = otherServers
        let unreachable = error.map(PlaybackAvailability.isUnreachable) == true ||
            event.map { PlaybackAvailability.isUnreachable(domain: $0.errorDomain, code: $0.errorStatusCode) } == true
        let useAnotherServer = !alternatives.isEmpty &&
            (unreachable || bufferedOrigin != nil || timedOut)
        if !useAnotherServer && clip.streams.indices.contains(streamIndex + 1) {
            advanceStream(at: resume, autoplay: autoplay)
        } else if !alternatives.isEmpty {
            switchServer(to: alternatives, at: resume, tryCurrentServerRoutesIfUnavailable: useAnotherServer)
        } else {
            configurationTask?.cancel()
            configurationTask = nil
            updatingPreferences = false
            if preferences.quality == .original {
                failure = OriginalPlaybackError.unavailable.localizedDescription
            } else {
                failure = mode == .offline ? "Rift couldn’t play this download."
                    : "The available servers could not provide a playable stream."
            }
            closeStream()
            endWatchPlayback()
        }
    }

    private func advanceStream(at time: Double, autoplay: Bool) {
        if clip.streams.indices.contains(streamIndex + 1) {
            recordPlayback(.fallback, "Trying \(clip.streams[streamIndex + 1].mode.rawValue) at \(Self.timeLabel(time))")
        }
        closeStream()
        streamIndex += 1
        open(at: time, autoplay: autoplay)
    }

    private func switchServer(to sources: [PlaybackSource], at position: Double,
                              tryCurrentServerRoutesIfUnavailable: Bool = false) {
        recordPlayback(.fallback, "Trying another linked server at \(Self.timeLabel(position))")
        configurationTask?.cancel()
        configurationTask = nil
        updatingPreferences = false
        let quality = preferences.quality
        let autoplay = isPlaying
        closeStream()
        switchingSource = sources.first?.name
        let switchStarted = ContinuousClock.now
        recoveryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    switchingSource = nil
                    recoveryTask = nil
                }
            }

            do {
                var next = try await PlaybackSource.prepare(sources, afterFailure: true,
                                                            isTrailer: clip.isTrailer) { candidate in
                    guard quality == .original else { return candidate }
                    guard let configure = candidate.configure else {
                        throw OriginalPlaybackError.unavailable
                    }
                    return try await configure(PlaybackPreferences(quality: .original))
                } opening: { name in
                    self.switchingSource = name
                }
                try Task.checkCancellation()
                preferences = PlaybackPreferences()
                if quality == .original {
                    preferences.quality = .original
                } else if quality != .automatic, let configure = next.configure,
                   var configured = try? await configure(PlaybackPreferences(quality: quality)) {
                    configured.serverID = next.serverID
                    configured.fallbackSources = next.fallbackSources
                    preferences.quality = quality
                    next = configured
                }
                try Task.checkCancellation()
                clip = next
                streamIndex = 0
                duration = next.information?.duration
                #if RIFT_MKV_REMUX
                samplePlaybackFailed = false
                lastSampleRecoveryPosition = nil
                #endif
                let provider = next.playbackLogSource?.provider.rawValue ?? "Linked server"
                recordPlayback(.sourceSelected, "\(provider) · Ready in \(Self.diagnosticDuration(since: switchStarted))")
                open(at: next.isTrailer ? 0 : position, autoplay: autoplay)
            } catch {
                guard !Task.isCancelled else { return }
                let reason = PlaybackLog.errorCode(error).map { " · \($0)" } ?? ""
                recordPlayback(.failed, "Could not open another copy after \(Self.diagnosticDuration(since: switchStarted))\(reason)")
                if tryCurrentServerRoutesIfUnavailable, clip.streams.indices.contains(streamIndex + 1) {
                    clip.fallbackSources.removeAll()
                    advanceStream(at: position, autoplay: autoplay)
                    return
                }
                failure = "Rift could not continue playback. \(error.localizedDescription)"
                endWatchPlayback()
            }
        }
    }

    func updateDetails() {
        #if RIFT_MKV_REMUX
        logRangeRecovery()
        if let samplePlayback {
            updateSamplePlayback(samplePlayback)
            return
        }
        if let localRemux, let code = localRemux.failureCode {
            let reason = "On-device repackager stopped · FFmpeg \(code)"
            recordPlayback(.failed, localRemux.readFailure.map { "\(reason) · \($0)" } ?? reason)
            localRemuxFailed(at: seekTarget ?? position, autoplay: resumeAfterSeek, code: code)
            return
        }
        if seekTarget == nil { localRemux?.advance(to: currentSourceTime - itemTimeOffset) }
        #endif
        guard let item else { return }
        // AVKit's native speed control also sets defaultRate.
        if let actualSpeed = PlaybackSpeed(rawValue: player.defaultRate), speed != actualSpeed {
            speed = actualSpeed
            reportPositionJump = true
        }
        bufferedDirectPlay?.measureBuffer(for: item, at: player.currentTime())
        observeBuffering(player.timeControlStatus)
        let limits: Duration = mode.usesServerStream ? .seconds(40) : mode == .localRemux ? .seconds(24) : .seconds(12)
        if item.status == .failed || (opening && .now - startedAt > limits) {
            playbackFailed(for: item, timedOut: item.status != .failed)
            return
        }

        if !opening && !otherServers.isEmpty && player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            if let since = stallStartedAt, .now - since > .seconds(15) {
                playbackFailed(for: item, timedOut: true)
                return
            }
            if stallStartedAt == nil { stallStartedAt = .now }
        } else {
            stallStartedAt = nil
        }
        guard item.status == .readyToPlay else { return }
        let total = item.duration.seconds
        if total.isFinite, total > 0 {
            #if RIFT_MKV_REMUX
            if localRemux == nil { duration = total }
            else if duration == nil, localRemux?.isComplete == true { duration = itemTimeOffset + total }
            #else
            duration = total
            #endif
        }
        if awaitingNativeTracks {
            if detailsTask == nil { loadMediaGroups(for: item) }
            return
        }
        if let target = seekTarget {
            #if RIFT_MKV_REMUX
            if let deadline = localSeekDeadline {
                if itemCanSeek(to: target - itemTimeOffset) {
                    localSeekDeadline = nil
                } else if .now >= deadline {
                    restartLocalPlayback(at: target)
                    return
                }
            }
            #endif
            if seekTask == nil { seek(item: item, to: target) }
            return
        }

        let seconds = currentSourceTime
        if seconds.isFinite, seconds >= 0 {
            position = seconds
            if reachedEnd && player.timeControlStatus == .playing && seconds < itemTimeOffset + item.duration.seconds - 1 {
                beginWatchPlayback()
                reachedEnd = false
                lastSavedPosition = nil
            }
        }
        if !opening { isPlaying = player.timeControlStatus != .paused && !reachedEnd }
        updatePlaybackReport()
        savePosition()
        let dimensions = item.presentationSize
        if dimensions.width > 0, dimensions.height > 0 {
            opening = false
            if !loggedPlaybackStart, player.timeControlStatus == .playing,
               dimensions.width.isFinite, dimensions.height.isFinite {
                logPlaybackStarted(for: item, dimensions: dimensions)
            }
        }
        if !groupsLoaded, detailsTask == nil { loadMediaGroups(for: item) }
        if groupsLoaded { refreshTrackOptions(for: item) }
    }

    #if RIFT_MKV_REMUX
    private func reopenLocalWithAVPlayer(reason: String) {
        let resume = seekTarget ?? position
        let autoplay = isPlaying
        recordPlayback(.fallback, reason)
        closeStream(keepReporting: true)
        open(at: resume, autoplay: autoplay)
    }

    private func updateSamplePlayback(_ playback: SampleBufferPlayback) {
        if SampleBufferPlayback.hasAirPlayOutput {
            prepareAirPlay()
            return
        }
        #if os(tvOS)
        if sampleDisplayCriteria == nil, let criteria = playback.makeDisplayCriteria() { sampleDisplayCriteria = criteria }
        #endif
        playback.update(autoplay: isPlaying, rate: speed.rawValue)
        observeBuffering(playbackStatus)
        let starting = opening || (isPlaying && !loggedPlaybackStart)
        let waiting = playback.isReady && isPlaying && !playback.isPlaying && !playback.ended
        stallStartedAt = waiting ? (stallStartedAt ?? .now) : nil
        let stalled = stallStartedAt.map { .now - $0 > .seconds(15) } ?? false
        let reason = playback.failureReason ?? (stalled ? "Buffering timed out" : nil)
            ?? (starting && .now - startedAt > .seconds(24) ? "Startup timed out" : nil)
        if let reason {
            let resume = seekTarget ?? (playback.position.isFinite ? max(0, playback.position) : position)
            recordPlayback(.failed, "\(reason) · Position \(Self.timeLabel(resume))")
            let alternatives = otherServers
            if !alternatives.isEmpty, playback.inputFailed || (stalled && loggedPlaybackStart) {
                savePosition(force: true)
                samplePlaybackFailed = true
                switchServer(to: alternatives, at: resume, tryCurrentServerRoutesIfUnavailable: true)
                return
            }
            let recentlyRetried = lastSampleRecoveryPosition.map { abs(resume - $0) < 60 } ?? false
            if loggedPlaybackStart && !recentlyRetried {
                lastSampleRecoveryPosition = resume
                let autoplay = isPlaying
                savePosition(force: true)
                recordPlayback(.fallback, "Reopening the original stream at \(Self.timeLabel(resume))")
                closeStream(keepReporting: true)
                open(at: resume, autoplay: autoplay)
                return
            }
            position = resume
            samplePlaybackFailed = true
            reopenLocalWithAVPlayer(reason: "Sample-buffer route could not continue · Retrying the existing local player")
            return
        }
        if duration == nil { duration = playback.duration }
        guard playback.isReady else { return }
        opening = false
        if !groupsLoaded {
            groupsLoaded = true
            refreshTrackOptions(for: nil)
        }
        if seekTarget != nil {
            seekTarget = nil
            reportPositionJump = true
        }
        if playback.position.isFinite { position = playback.position }
        if playback.ended { finishPlayback(); return }
        if !loggedPlaybackStart, playback.isPlaying, playback.layer.isReadyForDisplay {
            loggedPlaybackStart = true
            let dimensions = playback.dimensions
            let outputAudio = playback.channels > 0 ? "\(playback.channels) channels · PCM" : "No audio at this position"
            let transfer = playback.hdrTransfer.map { " · HDR transfer \($0)" } ?? ""
            let startup = Self.diagnosticDuration(since: startedAt)
            recordPlayback(.playing, "Sample-buffer output \(Int(dimensions.width))×\(Int(dimensions.height)) · \(outputAudio)\(transfer) · Startup \(startup)")
        }
        updatePlaybackReport()
        savePosition()
    }
    #endif

    private func logPlaybackStarted(for item: AVPlayerItem, dimensions: CGSize) {
        loggedPlaybackStart = true
        let resolution = "\(Int(dimensions.width))×\(Int(dimensions.height))"
        let startup = Self.diagnosticDuration(since: startedAt)
        var details = "Output \(resolution) · Position \(elapsed) · Startup \(startup)"
        #if RIFT_MKV_REMUX
        if mode == .localRemux, let codec = clip.streams[streamIndex].localPlan?.legacyVideo {
            details += " · \(codec.rawValue) video converted on device to H.264"
        }
        if let audio = localRemux?.decodedAudio {
            details += " · \(audio.decoder.rawValue) decoded on device to FLAC · \(audio.channels) channels"
        } else if let channels = localRemux?.copiedFLACChannels {
            details += " · FLAC copied on device · \(channels) channels"
        }
        #endif
        recordPlayback(.playing, details)

        outputLogTask = Task { [weak self, weak item] in
            guard let item else { return }
            let asset = item.asset
            let videoTracks = try? await asset.loadTracks(withMediaType: .video)
            let audioTracks = try? await asset.loadTracks(withMediaType: .audio)
            let video = await Self.assetCodec(videoTracks?.first)
            let audio = await Self.assetCodec(audioTracks?.count == 1 ? audioTracks?.first : nil)
            guard let self, !Task.isCancelled, item === self.item else { return }
            let selectedAudio = audioGroup.flatMap { item.currentMediaSelection.selectedMediaOption(in: $0) }
                .flatMap { Self.codec(of: $0) }
            let videoCode = PlaybackLog.formatCode(video) ?? "not reported"
            let audioCode = PlaybackLog.formatCode(selectedAudio ?? audio) ?? "not reported"
            recordPlayback(.outputTracks, "Video \(videoCode) · Audio \(audioCode)")
            outputLogTask = nil
        }
    }

    private static func assetCodec(_ track: AVAssetTrack?) async -> String? {
        guard let track, let formats = try? await track.load(.formatDescriptions), let format = formats.first else {
            return nil
        }
        return fourCC(CMFormatDescriptionGetMediaSubType(format))
    }

    private func itemCanSeek(to seconds: Double) -> Bool {
        guard seconds >= 0 else { return false }
        let target = CMTime(seconds: seconds, preferredTimescale: 600)
        return item?.seekableTimeRanges.contains { $0.timeRangeValue.containsTime(target) } ?? false
    }

    private func seek(item: AVPlayerItem, to time: Double) {
        let relativeTime = max(0, time - itemTimeOffset)
        #if RIFT_MKV_REMUX
        // The first published segment can arrive before the requested time is seekable.
        if let localRemux, relativeTime > 0, !itemCanSeek(to: relativeTime) {
            guard localRemux.isComplete, item.duration.seconds.isFinite,
                  relativeTime < item.duration.seconds, localRemux.keeps(relativeTime) else { return }
        }
        #endif
        seekTask = Task { [weak self] in
            guard let self else { return }
            let duration = item.duration.seconds
            let target = mode != .localRemux && duration.isFinite && relativeTime >= duration ? 0 : relativeTime
            let completed = await player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                                              toleranceBefore: .zero, toleranceAfter: .zero)
            guard item === self.item, !Task.isCancelled else { return }
            let actual = currentSourceTime
            let landed = actual.isFinite ? Self.timeLabel(actual) : "unknown"
            recordPlayback(.seek, "\(Self.timeLabel(time)) → \(landed)\(completed ? "" : " · interrupted")")
            seekTarget = nil
            seekTask = nil
            #if RIFT_MKV_REMUX
            localRemux?.cancelPreparedSeek()
            #endif
            reportPositionJump = true
            if resumeAfterSeek { player.play() }
            else { player.pause() }
        }
    }

    private func updatePlaybackReport() {
        guard !clip.isTrailer, !reachedEnd, playbackIsReady, seekTarget == nil else { return }
        let sender = bufferedOrigin == nil ? clip.streams[streamIndex].report : bufferedOrigin?.report
        guard let sender else { return }
        let state: PlaybackReport.State
        switch playbackStatus {
        case .playing: state = .playing
        case .paused: state = .paused
        case .waitingToPlayAtSpecifiedRate: state = .buffering
        @unknown default: return
        }
        let now = ContinuousClock.now
        let event: PlaybackReport.Event
        if checkIn == nil {
            // Wait for the player to start, or to be ready with playback explicitly paused.
            guard state == .playing || (state == .paused && !isPlaying) else { return }
            beginWatchPlayback()
            checkIn = PlaybackCheckIn(send: sender)
            event = .start
        } else if let previous = lastReportedState, state != previous {
            let wasPaused = previous != .playing
            let paused = state != .playing
            event = wasPaused == paused ? .progress : (paused ? .pause : .resume)
        } else {
            let retryingStart = checkIn?.acknowledgedStart == false && checkIn?.lastSendFailed == true
            let interval: Duration = retryingStart ? .seconds(2) : .seconds(10)
            guard reportPositionJump || lastReportedAt.map({ now - $0 >= interval }) == true else { return }
            event = .progress
        }
        guard let checkIn else { return }
        lastReportedState = state
        lastReportedAt = now
        let positionJump = reportPositionJump
        reportPositionJump = false
        enqueueReport(event, state: state, using: checkIn, positionJump: positionJump)
    }

    private func stopReporting(completed: Bool = false) {
        if let checkIn {
            enqueueReport(.stop, state: .stopped, using: checkIn, completed: completed)
        } else if completed && !clip.isTrailer {
            let sender = bufferedOrigin == nil ? clip.streams[streamIndex].report : bufferedOrigin?.report
            if let sender {
                enqueueReport(.stop, state: .stopped, using: PlaybackCheckIn(send: sender), completed: true)
            }
        }
        checkIn = nil
        lastReportedAt = nil
        lastReportedState = nil
        reportPositionJump = false
    }

    private func enqueueReport(_ event: PlaybackReport.Event, state: PlaybackReport.State,
                               using checkIn: PlaybackCheckIn, completed: Bool = false,
                               positionJump: Bool = false) {
        let time = currentSourceTime
        let current = time.isFinite && time >= 0 ? time : position
        let duration = self.duration
        let seconds = completed ? max(current, duration ?? 0) : current
        let rate = player.defaultRate
        let logSession = self.logSession
        let mode = self.mode
        let provider = clip.playbackLogSource?.provider.rawValue ?? "Media server"
        let previous = Self.latestReportTask
        let progressID = UUID()
        if event != .start { checkIn.latestProgress = progressID }
        let pending: Task<Void, Never> = Task {
            await previous?.value
            // Keep a slow connection from building a queue of out-of-date progress reports.
            guard event == .start || event == .stop || checkIn.latestProgress == progressID else { return }
            let sentEvent = event != .stop && !checkIn.acknowledgedStart ? .start : event
            let report = PlaybackReport(event: sentEvent, state: state, seconds: seconds, duration: duration, rate: rate)
            let action = positionJump && sentEvent == .progress ? "seek" : sentEvent.rawValue
            let details = "\(provider) \(action) (\(state.rawValue))"
            do {
                try await checkIn.send(report)
                if sentEvent == .start { checkIn.acknowledgedStart = true }
                if sentEvent != .progress || positionJump || checkIn.lastSendFailed {
                    PlaybackLog.shared.record(.serverCheckIn, session: logSession, mode: mode, details: details)
                }
                checkIn.lastSendFailed = false
            } catch is CancellationError {
                return
            } catch {
                if !checkIn.lastSendFailed || sentEvent == .stop {
                    let code = PlaybackLog.errorCode(error).map { " · \($0)" } ?? ""
                    PlaybackLog.shared.record(.serverCheckInFailed, session: logSession, mode: mode,
                                              details: details + code)
                }
                checkIn.lastSendFailed = true
            }
        }
        reportTask = pending
        Self.latestReportTask = pending
    }

    private func loadMediaGroups(for item: AVPlayerItem) {
        detailsTask = Task { [weak self] in
            let audio = try? await item.asset.loadMediaSelectionGroup(for: .audible)
            let subtitles = try? await item.asset.loadMediaSelectionGroup(for: .legible)
            guard let self, item === self.item, !Task.isCancelled else { return }
            let nativeTracks = clip.streams[streamIndex].nativeTracks
            let chosenAudio = Self.nativeOption(for: nativeTracks?.audio, in: audio)
            let chosenSubtitle = Self.nativeOption(for: nativeTracks?.subtitle, in: subtitles)
            if (nativeTracks?.audio != nil && chosenAudio == nil) ||
                (nativeTracks?.subtitle != nil && chosenSubtitle == nil) {
                if preferences.quality == .original {
                    playbackFailed(for: item)
                    return
                }
                if clip.streams.indices.contains(streamIndex + 1) {
                    advanceStream(at: seekTarget ?? position, autoplay: resumeAfterSeek)
                    return
                }
            }
            audioGroup = audio
            subtitleGroup = subtitles
            if let audio {
                if let name = preferredAudioName, let option = audio.options.first(where: { $0.displayName == name }) {
                    item.select(option, in: audio)
                } else if let chosenAudio {
                    item.select(chosenAudio, in: audio)
                } else if let language = clip.languages?.audio, !mode.usesServerStream {
                    let matching = audio.options.filter {
                        Self.language(of: $0) == language &&
                            !$0.hasMediaCharacteristic(.describesVideoForAccessibility) &&
                            !PlaybackTrack.isSupplementalAudio($0.displayName)
                    }
                    if let option = matching.first, !matching.contains(where: {
                        $0 == item.currentMediaSelection.selectedMediaOption(in: audio)
                    }) {
                        item.select(option, in: audio)
                    }
                }
            }
            if let subtitles {
                if (nativeSubtitlesOff || preferences.subtitles == .off || clip.streams[streamIndex].localSubtitle != nil)
                    && subtitles.allowsEmptySelection {
                    item.select(nil, in: subtitles)
                }
                else if let name = preferredSubtitleName,
                        let option = subtitles.options.first(where: { $0.displayName == name }) {
                    item.select(option, in: subtitles)
                } else if let chosenSubtitle {
                    item.select(chosenSubtitle, in: subtitles)
                } else if let languages = clip.languages, !mode.usesServerStream || languages.subtitles == nil {
                    let matches = subtitles.options.filter {
                        languages.subtitles != nil && Self.language(of: $0) == languages.subtitles
                    }
                    let option = matches.first { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) } ?? matches.first
                    if option != nil || subtitles.allowsEmptySelection { item.select(option, in: subtitles) }
                }
            }
            groupsLoaded = true
            refreshTrackOptions(for: item)
            detailsTask = nil
            if nativeTracks != nil && seekTarget == nil && resumeAfterSeek { player.play() }
        }
    }

    private static func nativeOption(for track: PlaybackTrack?, in group: AVMediaSelectionGroup?) -> AVMediaSelectionOption? {
        guard let track, let group else { return nil }
        let language = PlaybackLanguages.code(for: track.language)
        var candidates = group.options.filter { option in
            guard option.isPlayable else { return false }
            if let language, let nativeLanguage = Self.language(of: option), language != nativeLanguage { return false }
            if track.kind == .subtitles {
                return option.hasMediaCharacteristic(.containsOnlyForcedSubtitles) == track.isForced
            }
            if let format = track.audioFormat,
               let nativeFormat = PlaybackAudioFormat(codec: Self.codec(of: option)) { return nativeFormat == format }
            return true
        }
        if let language {
            let matching = candidates.filter { Self.language(of: $0) == language }
            if !matching.isEmpty { candidates = matching }
        }
        let named = candidates.filter { $0.displayName.localizedCaseInsensitiveCompare(track.name) == .orderedSame }
        if named.count == 1 { return named.first }
        if candidates.count == 1, let candidate = candidates.first,
           language == nil || Self.language(of: candidate) == language { return candidate }
        return nil
    }

    private static func codec(of option: AVMediaSelectionOption) -> String? {
        guard let value = option.mediaSubTypes.first?.uint32Value else { return nil }
        return fourCC(value)
    }

    private static func fourCC(_ value: UInt32) -> String? {
        let bytes = [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
        guard bytes.allSatisfy({ (32...126).contains($0) }),
              let fourCC = String(bytes: bytes, encoding: .ascii) else { return nil }
        return fourCC.trimmingCharacters(in: .whitespaces)
    }

    private static func language(of option: AVMediaSelectionOption) -> String? {
        PlaybackLanguages.code(for: option.extendedLanguageTag ?? option.locale?.identifier)
    }

    private func refreshTrackOptions(for item: AVPlayerItem?) {
        let selectedAudio = audioGroup.flatMap { item?.currentMediaSelection.selectedMediaOption(in: $0) }
        let selectedSubtitle = subtitleGroup.flatMap { item?.currentMediaSelection.selectedMediaOption(in: $0) }

        func options(_ group: AVMediaSelectionGroup?, selected: AVMediaSelectionOption?,
                     kind: PlaybackTrack.Kind) -> [PlaybackMenuOption] {
            let native = group?.options ?? []
            let available = clip.serverTracks.filter { $0.kind == kind }
            let hasLocalSubtitle = kind == .subtitles && available.contains { LocalSubtitle.Format($0.codec) != nil }
            let useServer = clip.configure != nil && !available.isEmpty && (available.count > native.count || hasLocalSubtitle)
            if useServer {
                let serverSubtitles = clip.selectedServerSubtitles ?? preferences.subtitles
                let names = distinctTrackNames(available.map(\.menuName))
                let tracks = zip(available, names).map { track, name in
                    let selected = kind == .audio
                        ? ((preferences.audio ?? clip.selectedServerAudio).map { $0 == track.id } ?? track.isDefault)
                        : (serverSubtitles == .track(track.id) ||
                           (serverSubtitles == .automatic && track.isDefault))
                    return PlaybackMenuOption(choice: .server(track.id), name: name, selected: selected)
                }
                if kind == .audio { return tracks }
                let off = serverSubtitles == .off ||
                    (serverSubtitles == .automatic && selected == nil && !tracks.contains(where: \.selected))
                return [PlaybackMenuOption(choice: .serverOff, name: "Off", selected: off)] + tracks
            }

            let names = distinctTrackNames(native.map { option in
                let codec = kind == .audio ? Self.codec(of: option) : nil
                return PlaybackTrack(id: 0, kind: kind, name: option.displayName, codec: codec,
                                     isForced: option.hasMediaCharacteristic(.containsOnlyForcedSubtitles)).menuName
            })
            let tracks = names.enumerated().map { index, name in
                PlaybackMenuOption(choice: .native(index), name: name, selected: native[index] == selected)
            }
            if kind == .subtitles, group?.allowsEmptySelection == true, !tracks.isEmpty {
                return [PlaybackMenuOption(choice: .nativeOff, name: "Off", selected: selected == nil)] + tracks
            }
            return tracks
        }

        let audioChoices = options(audioGroup, selected: selectedAudio, kind: .audio)
        let subtitleChoices = options(subtitleGroup, selected: selectedSubtitle, kind: .subtitles)
        if audioOptions != audioChoices { audioOptions = audioChoices }
        if subtitleOptions != subtitleChoices { subtitleOptions = subtitleChoices }
        audio = audioChoices.first(where: \.selected)?.name ?? selectedAudio?.displayName ?? "Default"
        subtitles = subtitleChoices.first(where: \.selected)?.name ?? selectedSubtitle?.displayName ?? "Off"
    }

    private func distinctTrackNames(_ names: [String]) -> [String] {
        let counts = Dictionary(grouping: names, by: { $0 }).mapValues(\.count)
        return names.enumerated().map { index, name in
            counts[name, default: 0] > 1 ? "\(name) · Track \(index + 1)" : name
        }
    }
}

private struct NativePlayer: UIViewControllerRepresentable {
    let session: PlaybackSession
    let menuRevision: PlaybackSession.MenuRevision
    let interactive: Bool
    let browseDisc: () -> Void
    let dismiss: () -> Void

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = session.player
        controller.view.isUserInteractionEnabled = interactive
        #if os(tvOS)
        controller.speeds = PlaybackSpeed.allCases.map { AVPlaybackSpeed(rate: $0.rawValue, localizedName: $0.title) }
        let details = UIHostingController(rootView: PlaybackDetails(session: session))
        details.overrideUserInterfaceStyle = .dark
        details.title = "Playback Details"
        controller.customInfoViewControllers = [details]
        #else
        controller.showsPlaybackControls = false
        #endif
        return controller
    }

    final class Coordinator {
        var installedMenu: PlaybackSession.MenuRevision?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== session.player { controller.player = session.player }
        controller.view.isUserInteractionEnabled = interactive
        #if os(tvOS)
        guard context.coordinator.installedMenu != menuRevision else { return }
        context.coordinator.installedMenu = menuRevision
        let attributes: UIMenuElement.Attributes = menuRevision.busy ? .disabled : []
        var settings: [UIMenuElement] = []
        if let current = menuRevision.quality {
            settings.append(UIMenu(title: "Quality", image: UIImage(systemName: "slider.horizontal.3"),
                                   children: PlaybackQuality.allCases.map { quality in
                UIAction(title: quality.rawValue, attributes: attributes, state: current == quality ? .on : .off) { _ in
                    session.setQuality(quality)
                }
            }))
        }
        settings.append(UIMenu(title: "Speed", image: UIImage(systemName: "gauge"),
                               children: PlaybackSpeed.allCases.map { speed in
            UIAction(title: speed.title, state: speed == menuRevision.speed ? .on : .off) { _ in
                session.setSpeed(speed)
            }
        }))
        for (title, icon, kind, options) in [
            ("Audio", "waveform", PlaybackTrack.Kind.audio, menuRevision.audio),
            ("Subtitles", "captions.bubble", PlaybackTrack.Kind.subtitles, menuRevision.subtitles)
        ] where !options.isEmpty {
            settings.append(UIMenu(title: title, image: UIImage(systemName: icon), children: options.map { option in
                UIAction(title: option.name, attributes: attributes, state: option.selected ? .on : .off) { _ in
                    session.select(option, kind: kind)
                }
            }))
        }
        if session.mode == .localRemux {
            settings.append(UIAction(title: "Go to Time", image: UIImage(systemName: "clock")) { [weak controller] _ in
                guard let controller else { return }
                presentTimeEntry(on: controller)
            })
        }
        var actions: [UIMenuElement] = [
            UIMenu(title: "Playback Settings", image: UIImage(systemName: "gearshape"), children: settings)
        ]
        if session.discStream != nil {
            actions.append(UIAction(title: "Disc Titles and Chapters", image: UIImage(systemName: "opticaldisc")) { _ in
                browseDisc()
            })
        }
        actions.append(UIAction(title: "Close Player", image: UIImage(systemName: "xmark")) { _ in dismiss() })
        controller.transportBarCustomMenuItems = actions
        #endif
    }

    #if os(tvOS)
    private func presentTimeEntry(on controller: AVPlayerViewController) {
        let alert = UIAlertController(title: "Go to Time", message: "Enter minutes and seconds, or hours, minutes and seconds.",
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = "MM:SS"
            field.keyboardType = .numbersAndPunctuation
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Go", style: .default) { [weak alert] _ in
            session.goToTime(alert?.textFields?.first?.text ?? "")
        })
        controller.present(alert, animated: true)
    }
    #endif

}

private struct PlaybackOptions: View {
    let session: PlaybackSession

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Playback Settings")
                .font(.headline)
                .padding(.bottom, 6)
                .accessibilityAddTraits(.isHeader)
            if session.canAdjustQuality {
                menu("Quality", value: session.qualityValue, icon: "slider.horizontal.3") {
                    ForEach(PlaybackQuality.allCases) { quality in
                        choice(quality.rawValue, selected: quality == session.preferences.quality) {
                            session.setQuality(quality)
                        }
                    }
                }
                .disabled(session.updatingPreferences)
                .accessibilityIdentifier("rift-player-quality")
            }
            if let error = session.configurationError {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
            menu("Speed", value: session.speed.title, icon: "gauge") {
                ForEach(PlaybackSpeed.allCases) { speed in
                    choice(speed.title, selected: speed == session.speed) { session.setSpeed(speed) }
                }
            }
            .accessibilityIdentifier("rift-player-speed")
            trackMenu("Audio", value: session.audio, icon: "waveform", kind: .audio, options: session.audioOptions)
            trackMenu("Subtitles", value: session.subtitles, icon: "captions.bubble",
                      kind: .subtitles, options: session.subtitleOptions)
            if session.usingSampleBuffers {
                Button("Use AirPlay", systemImage: "airplay.audio") { session.prepareAirPlay() }
            } else {
                HStack {
                    Label("AirPlay", systemImage: "airplay.audio")
                    Spacer()
                    PlaybackOutputPicker().frame(width: 44, height: 44)
                }
            }
        }
        .padding(16)
        #if os(iOS)
        .frame(width: 300)
        #endif
        .tint(.primary)
    }

    private func menu<Choices: View>(_ title: String, value: String, icon: String,
                                     @ViewBuilder choices: () -> Choices) -> some View {
        Menu(content: choices) {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(value).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Image(systemName: "chevron.up.chevron.down").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityValue(value)
    }

    @ViewBuilder private func trackMenu(_ title: String, value: String, icon: String, kind: PlaybackTrack.Kind,
                                        options: [PlaybackMenuOption]) -> some View {
        if !options.isEmpty {
            menu(title, value: value, icon: icon) {
                ForEach(options) { option in
                    choice(option.name, selected: option.selected) { session.select(option, kind: kind) }
                }
            }
            .disabled(session.updatingPreferences)
            .accessibilityIdentifier(kind == .audio ? "rift-player-audio" : "rift-player-subtitles")
        }
    }

    private func choice(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if selected { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct PlaybackOutputPicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .label
        picker.activeTintColor = .systemBlue
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private struct PlaybackDetails: View {
    let session: PlaybackSession
    var close: (() -> Void)? = nil
    var showsTitle = true
    @ScaledMetric private var thumbnailHeight: CGFloat = 104
    @State private var thumbnail: UIImage?
    private let backgroundColor = Color(red: 0.06, green: 0.14, blue: 0.24)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                if let summary = session.clip.information?.summary, !summary.isEmpty {
                    Text(summary)
                }
                #if os(tvOS)
                PlaybackOptions(session: session)
                #endif
                Divider()
                row("Source", session.playbackSource)
                row("Playback", session.mode.rawValue)
                if session.canAdjustQuality { row("Quality", session.preferences.quality.rawValue) }
                row("Audio", session.audio)
                row("Subtitles", session.subtitles)
                if let error = session.configurationError { Text(error).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(28)
        }
        .defaultScrollAnchor(.top, for: .sizeChanges)
        .background {
            if let information = session.clip.information {
                MediaBackdrop(color: backgroundColor, fillsContainer: true,
                              fallbackImage: thumbnail, load: information.backdrop)
                    .id(session.clip.id)
            }
        }
        .background(backgroundColor)
        .task(id: session.clip.id) {
            thumbnail = nil
            let image = await session.clip.information?.thumbnail()
            if !Task.isCancelled { thumbnail = image }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            if session.clip.information != nil {
                ZStack {
                    if let thumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFit()
                            .clipShape(.rect(cornerRadius: 8))
                    } else {
                        Image(systemName: "photo").font(.title2).foregroundStyle(.secondary)
                    }
                }
                .frame(width: 112, height: min(thumbnailHeight, 132))
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 6) {
                if showsTitle {
                    Text(session.clip.title).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                }
                if let information = session.clip.information {
                    MediaRatingMetadata(text: information.subtitle, contentRating: information.contentRating)
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let close { Button("Done", action: close) }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        LabeledContent(title, value: value)
            .foregroundStyle(.primary)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityValue(value)
    }
}
