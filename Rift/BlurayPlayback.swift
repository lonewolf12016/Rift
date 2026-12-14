import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

enum BlurayPlayback {
    struct Source: Sendable {
        let authorization: String?
        let audioLanguages: [String]
        var playlist: Int32? = nil
        var menuBackground = false
    }

    static func clip(url: URL, authorization: String? = nil, access: PersonalFolderAccess? = nil,
                     playlist: Int32? = nil, start: Double = 0, displayTitle: String? = nil) -> Clip {
        let source = Source(authorization: authorization,
                            audioLanguages: PlaybackLanguages.discLanguageCodes(for: PlaybackLanguages().audio),
                            playlist: playlist)
        let stream = Clip.Stream(url: url, mode: .localRemux, route: "Blu-ray ISO", bluray: source, fileAccess: access)
        return Clip(title: displayTitle ?? url.deletingPathExtension().lastPathComponent,
                    source: url.isFileURL ? "Files" : "NAS or Storage",
                    streams: [stream], codec: nil, resumeAt: start)
    }

    #if RIFT_MKV_REMUX
    static func failure(_ code: Int32?) -> String {
        switch code {
        case RiftBlurayUnreadable.rawValue:
            "Rift couldn’t read this Blu-ray image. For a NAS link, check that the server serves the original ISO and supports byte-range requests."
        case RiftBlurayProtected.rawValue:
            "This Blu-ray image is encrypted. Rift opens unencrypted Blu-ray rips."
        case RiftBlurayNoMainTitle.rawValue:
            "Rift couldn’t find a main feature in this Blu-ray image."
        case RiftBlurayChangingTracks.rawValue:
            "The video or selected audio format changes between clips in this Blu-ray title."
        case RiftBlurayUnsupportedTracks.rawValue:
            "Rift couldn’t find a supported video and audio track in this title."
        case RiftBlurayMenuUnavailable.rawValue:
            "Rift couldn’t load an interactive HDMV menu. You can play the disc from Titles and Chapters."
        default:
            "Rift couldn’t play the main feature from this Blu-ray image."
        }
    }
    #endif
}

#if RIFT_MKV_REMUX
private struct BlurayTitle: Identifiable, Sendable {
    struct Chapter: Identifiable, Sendable {
        let id: UInt32
        let start: Double
    }

    let id: Int32
    let duration: Double
    let clipCount: UInt32
    let mainFeature: Bool
    let hasMenu: Bool
    var chapters: [Chapter] = []

    var label: String { mainFeature ? "Main Feature" : String(format: "Playlist %05d", id) }
}

private struct BlurayDiscScan: Sendable {
    var name: String?
    var volume: String?
    var identifier: String?
    var artwork: Data?
    var usesJava = false
    var titles: [BlurayTitle] = []
}

private final class BlurayDiscReader: @unchecked Sendable {
    struct Unreadable: LocalizedError {
        let code: Int32
        var errorDescription: String? { BlurayPlayback.failure(code) }
    }

    private let source: Clip.Stream
    private let reader: RangedMediaReader
    // Only the detached disc worker reads or mutates this list.
    private var disc = BlurayDiscScan()

    init(stream: Clip.Stream) {
        source = stream
        reader = RangedMediaReader(source: stream.url, authorization: stream.bluray?.authorization)
    }

    func scan() async throws -> BlurayDiscScan {
        let worker = Task.detached(priority: .userInitiated) { [self] in
            let result = withExtendedLifetime(source.fileAccess) {
                riftInspectBluray(Unmanaged.passUnretained(self).toOpaque(), Self.read, Self.seek,
                                  Self.addTitle, Self.addChapter, Self.readMetadata)
            }
            guard result >= 0 else { throw Unreadable(code: result) }
            disc.titles.sort {
                if $0.mainFeature != $1.mainFeature { return $0.mainFeature }
                return $0.id < $1.id
            }
            if disc.identifier == nil, disc.name != nil || disc.volume != nil {
                let layout = disc.titles.map { title in
                    "\(title.id):\(title.duration):\(title.clipCount):" + title.chapters.map { String($0.start) }.joined(separator: ",")
                }
                disc.identifier = DiscSavedDetails.fingerprint([disc.name ?? "", disc.volume ?? ""] + layout)
            }
            return disc
        }
        return try await withTaskCancellationHandler {
            let titles = try await worker.value
            try Task.checkCancellation()
            return titles
        } onCancel: {
            reader.cancel()
            worker.cancel()
        }
    }

    private static func worker(_ context: UnsafeMutableRawPointer?) -> BlurayDiscReader? {
        context.map { Unmanaged<BlurayDiscReader>.fromOpaque($0).takeUnretainedValue() }
    }

    private static let read: RiftRemuxRead = { context, buffer, count in
        guard let worker = worker(context), let buffer else { return -5 }
        return worker.reader.read(buffer, count: Int(count))
    }

    private static let seek: RiftRemuxSeek = { context, offset, whence in
        worker(context)?.reader.seek(offset, whence: whence) ?? -5
    }

    private static let addTitle: RiftBlurayTitleInfo = { context, playlist, duration, clips, main, hasMenu in
        guard let worker = worker(context), !Task.isCancelled, let id = Int32(exactly: playlist) else { return 0 }
        worker.disc.titles.append(.init(id: id, duration: duration, clipCount: clips,
                                       mainFeature: main != 0, hasMenu: hasMenu != 0))
        return 1
    }

    private static let addChapter: RiftBlurayChapterInfo = { context, playlist, number, start in
        guard let worker = worker(context), let index = worker.disc.titles.indices.last,
              worker.disc.titles[index].id == playlist else { return }
        worker.disc.titles[index].chapters.append(.init(id: number, start: start))
    }

    private static let readMetadata: RiftBlurayDiscMetadata = { context, disc, volume, id, bdj, xml, size in
        guard let worker = worker(context) else { return }
        worker.disc.volume = volume.flatMap { String(validatingUTF8: $0) }
        if let id {
            let bytes = UnsafeBufferPointer(start: id, count: 20)
            if bytes.contains(where: { $0 != 0 }) {
                worker.disc.identifier = bytes.map { String(format: "%02x", $0) }.joined()
            }
        }
        worker.disc.usesJava = bdj != 0
        if let xml, size > 0, let manifest = DiscMetadataManifest.parse(Data(bytes: xml, count: Int(size))) {
            worker.disc.name = manifest.title
            if let disc, let thumbnail = manifest.thumbnail {
                var image: UnsafeMutablePointer<UInt8>?
                let length = riftReadBlurayMetadataImage(disc, thumbnail, &image)
                if let image, length > 0 {
                    worker.disc.artwork = Data(bytesNoCopy: image, count: Int(length), deallocator: .free)
                }
            }
        }
    }
}

struct BlurayDiscBrowser: View {
    let name: String
    let stream: Clip.Stream
    let play: (Int32, Double) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var disc: BlurayDiscScan?
    @State private var partNames: [Int32: String] = [:]
    @State private var showingHDMV = false
    @State private var error: String?

    init(name: String, stream: Clip.Stream, play: @escaping (Int32, Double) -> Void) {
        self.init(name: name, stream: stream, initialScan: nil, play: play)
    }

    fileprivate init(name: String, stream: Clip.Stream, initialScan: BlurayDiscScan?,
                     play: @escaping (Int32, Double) -> Void) {
        self.name = name
        self.stream = stream
        self.play = play
        _disc = State(initialValue: initialScan)
        _partNames = State(initialValue: DiscSavedDetails.load(for: stream.url, discID: initialScan?.identifier).partNames)
    }

    var body: some View {
        NavigationStack {
            List {
                if let error {
                    ContentUnavailableView("Couldn’t Read Disc", systemImage: "opticaldisc",
                                           description: Text(error))
                } else if let disc {
                    if disc.titles.contains(where: \.hasMenu) {
                        Button("Open Original Disc Menu", systemImage: "opticaldisc") { showingHDMV = true }
                    }
                    if disc.usesJava {
                        Text("This disc uses BD-J. Choose a playable title or chapter below.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(disc.titles) { title in
                        NavigationLink {
                            titlePage(title)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(partNames[title.id] ?? title.label)
                                Text("\(String(format: "%05d", title.id)) · \(Duration.seconds(title.duration).formatted(.time(pattern: .hourMinuteSecond))) · \(title.chapters.count) chapters")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } else {
                    ProgressView("Reading Blu-ray disc…")
                }
            }
            .navigationTitle(name)
            .toolbar { Button("Done") { dismiss() } }
        }
        .fullScreenCover(isPresented: $showingHDMV) {
            BlurayHDMVMenu(stream: stream) { playlist, time in play(playlist, time) }
        }
        .task {
            guard disc == nil else { return }
            do {
                let scanned = try await BlurayDiscReader(stream: stream).scan()
                disc = scanned
                DiscSavedDetails.bind(stream.url, to: scanned.identifier)
                partNames = DiscSavedDetails.load(for: stream.url, discID: scanned.identifier).partNames
            }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func titlePage(_ title: BlurayTitle) -> some View {
        List {
            Button("Play \(partNames[title.id] ?? title.label)", systemImage: "play.fill") { play(title.id, 0) }
            Text("\(title.clipCount) clips")
                .foregroundStyle(.secondary)
            TextField("Playlist name", text: Binding(
                get: { partNames[title.id] ?? "" },
                set: { name in
                    partNames[title.id] = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : name
                    DiscSavedDetails.update(for: stream.url, discID: disc?.identifier) { $0.partNames = partNames }
                }
            ))
            if !title.chapters.isEmpty {
                Section("Chapters") {
                    ForEach(title.chapters) { chapter in
                        Button {
                            play(title.id, chapter.start)
                        } label: {
                            HStack {
                                Text("Chapter \(chapter.id)")
                                Spacer()
                                Text(Duration.seconds(chapter.start).formatted(.time(pattern: .hourMinuteSecond)))
                                    .monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(partNames[title.id] ?? title.label)
    }
}

private struct BlurayDiscDetails: View {
    let clip: Clip
    let stream: Clip.Stream
    let play: (Clip) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.riftTheme) private var theme
    @State private var disc: BlurayDiscScan?
    @State private var online: DiscOnlineDetails?
    @State private var embeddedImage: UIImage?
    @State private var discError: String?
    @State private var showingExplorer = false
    @State private var showingMatch = false
    @State private var pendingPlayback: Clip?

    private var hint: DiscSearchHint {
        let filename = DiscSearchHint(clip.title)
        return DiscSearchHint(disc?.name.flatMap(cleanName) ?? clip.title, fallbackYear: filename.year)
    }

    private var title: String { online?.title ?? disc?.name.flatMap(cleanName) ?? clip.title }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(alignment: .top, spacing: 20) {
                        DiscArtwork(url: online?.poster, embedded: embeddedImage)
                            .frame(width: 115, height: 172)
                        VStack(alignment: .leading, spacing: 8) {
                            Text(title).font(.largeTitle.bold()).accessibilityAddTraits(.isHeader)
                            let facts = [online?.year, online?.genres.prefix(3).joined(separator: " · ")]
                                .compactMap { $0 }.filter { !$0.isEmpty }
                            if !facts.isEmpty {
                                Text(facts.joined(separator: " · ")).foregroundStyle(theme.secondary)
                            }
                            if let disc {
                                Text("\(disc.titles.count) disc playlists").foregroundStyle(theme.secondary)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    actions
                    if let overview = online?.overview, !overview.isEmpty { Text(overview) }
                    if let cast = online?.cast, !cast.isEmpty {
                        Text(cast.joined(separator: ", ")).foregroundStyle(theme.secondary)
                    }
                    if disc?.usesJava == true {
                        Text("This disc uses BD-J. Disc Explorer lets you play titles and chapters directly.")
                            .foregroundStyle(theme.secondary)
                    }
                    if let discError {
                        Text(discError).foregroundStyle(theme.secondary)
                    } else if disc == nil {
                        ProgressView("Reading disc…")
                    }
                    Button(online == nil ? "Find Match" : "Fix Match", systemImage: "magnifyingglass") { showingMatch = true }
                        .disabled(disc == nil && discError == nil)
                    if online != nil {
                        HStack(spacing: 8) {
                            Image("TMDBLogo").resizable().scaledToFit().frame(width: 48)
                                .accessibilityLabel("The Movie Database")
                            Text("This product uses the TMDB API but is not endorsed or certified by TMDB.")
                                .font(.footnote)
                        }
                        .foregroundStyle(theme.secondary)
                    }
                }
                .padding(24)
                .frame(maxWidth: 780, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .background(alignment: .top) {
                if let backdrop = online?.backdrop {
                    GeometryReader { geometry in
                        AsyncImage(url: backdrop) { image in
                            image.resizable().scaledToFill()
                                .frame(width: geometry.size.width, height: 330).clipped()
                                .mask { LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom) }
                                .opacity(0.25)
                        } placeholder: { Color.clear }
                    }
                    .accessibilityHidden(true)
                }
            }
            .toolbar { Button("Done") { dismiss() } }
        }
        .sheet(isPresented: $showingExplorer, onDismiss: {
            if let pendingPlayback { play(pendingPlayback); self.pendingPlayback = nil }
        }) {
            BlurayDiscBrowser(name: title, stream: stream, initialScan: disc) { playlist, start in
                pendingPlayback = playback(playlist: playlist, start: start)
                showingExplorer = false
            }
        }
        .sheet(isPresented: $showingMatch) {
            DiscMatchPicker(query: hint.title) { details in
                save(details)
                showingMatch = false
            }
        }
        .task { await identify() }
    }

    private var actions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { buttons }
            VStack(alignment: .leading, spacing: 12) { buttons }
        }
    }

    @ViewBuilder private var buttons: some View {
        Button("Play Main Feature", systemImage: "play.fill") {
            play(playback(playlist: disc?.titles.first(where: \.mainFeature)?.id, start: 0))
        }
        .buttonStyle(.borderedProminent)
        .tint(theme.primaryButton)
        .accessibilityIdentifier("rift-disc-play-main")
        Button("Disc Explorer", systemImage: "opticaldisc") { showingExplorer = true }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("rift-disc-explorer")
    }

    private func identify() async {
        online = DiscSavedDetails.load(for: stream.url).online
        do {
            let scanned = try await BlurayDiscReader(stream: stream).scan()
            try Task.checkCancellation()
            disc = scanned
            DiscSavedDetails.bind(stream.url, to: scanned.identifier)
            online = DiscSavedDetails.load(for: stream.url, discID: scanned.identifier).online
            if let artwork = scanned.artwork {
                embeddedImage = await ArtworkDecoder.shared.decode(artwork, maxPixelSize: 500)
            }
            guard online == nil, !hint.title.isEmpty,
                  let token = MediaServerAccountStore.trailerToken.loadValue(String.self) else { return }
            let client = DiscMetadataClient(api: TMDBAPI(token: token))
            let filename = DiscSearchHint(clip.title)
            let volume = scanned.volume.flatMap(cleanName).map { DiscSearchHint($0, fallbackYear: filename.year) }
            let hints = [hint, filename, volume].compactMap { $0 }
            var tried = Set<String>()
            for candidate in hints where !candidate.title.isEmpty && tried.insert(DiscSearchHint.matchKey(candidate.title)).inserted {
                guard let match = try? await client.automaticMatch(for: candidate) else { continue }
                if let details = try? await client.details(for: match), !Task.isCancelled, online == nil { save(details) }
                break
            }
        } catch {
            if !Task.isCancelled { discError = error.localizedDescription }
        }
    }

    private func cleanName(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let generic = ["bluray", "bluraydisc", "bdrom", "bdvideo", "unknown", "disc", "volume"]
        let key = DiscSearchHint.matchKey(trimmed)
        return key.isEmpty || generic.contains(key) ? nil : trimmed
    }

    private func save(_ details: DiscOnlineDetails) {
        DiscSavedDetails.update(for: stream.url, discID: disc?.identifier) { $0.online = details }
        online = details
    }

    private func playback(playlist: Int32?, start: Double) -> Clip {
        let prepared = BlurayPlayback.clip(url: stream.url, authorization: stream.bluray?.authorization,
                                           access: stream.fileAccess, playlist: playlist, start: start, displayTitle: title)
        let selected = disc?.titles.first { $0.id == playlist }
        let names = DiscSavedDetails.load(for: stream.url, discID: disc?.identifier).partNames
        var result = prepared
        let poster = online?.poster
        let backdrop = online?.backdrop
        let embedded = disc?.artwork
        let subtitle = selected.map { names[$0.id] ?? $0.label } ?? "Main Feature"
        result.information = PlaybackInformation(subtitle: subtitle, summary: online?.overview,
                                                 duration: selected?.duration, thumbnail: {
            let remote = await Self.loadImage(poster)
            if let remote { return remote }
            if let embedded { return await ArtworkDecoder.shared.decode(embedded, maxPixelSize: 500) }
            return nil
        }, backdrop: { await Self.loadImage(backdrop) })
        return result
    }

    private static func loadImage(_ url: URL?) async -> UIImage? {
        guard let url, let (data, _) = try? await MediaServerSession().data(for: URLRequest(url: url, timeoutInterval: 8)) else {
            return nil
        }
        return await ArtworkDecoder.shared.decode(data, maxPixelSize: 1280)
    }
}

private struct DiscArtwork: View {
    let url: URL?
    var embedded: UIImage?

    var body: some View {
        GeometryReader { geometry in
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().scaledToFill()
                } else if let embedded {
                    Image(uiImage: embedded).resizable().scaledToFill()
                } else {
                    RoundedRectangle(cornerRadius: 10).fill(.quaternary)
                        .overlay { Image(systemName: "opticaldisc").font(.largeTitle) }
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipShape(.rect(cornerRadius: 10))
        }
        .accessibilityHidden(true)
    }
}

private struct DiscMatchPicker: View {
    @State var query: String
    let select: (DiscOnlineDetails) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var token = MediaServerAccountStore.trailerToken.loadValue(String.self)
    @State private var tokenEntry = ""
    @State private var matches: [DiscMetadataClient.Match] = []
    @State private var request: UUID?
    @State private var chosen: DiscMetadataClient.Match?
    @State private var error: String?
    @FocusState private var focusedField: Field?

    private enum Field { case token, query }

    var body: some View {
        NavigationStack {
            List {
                if token == nil || error == TMDBAPIError.unauthorized.errorDescription {
                    Section("TMDB") {
                        SecureField("TMDB API Read Access Token", text: $tokenEntry)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($focusedField, equals: .token)
                            .submitLabel(.done)
                            .onSubmit { focusedField = nil }
                        Button("Save Token", action: saveToken)
                            .disabled(tokenEntry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
                TextField("Movie or show title", text: $query)
                    .focused($focusedField, equals: .query)
                    .submitLabel(.search)
                    .onSubmit(search)
                Button("Search", systemImage: "magnifyingglass", action: search)
                    .disabled(token == nil || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || request != nil)
                if request != nil { ProgressView(chosen == nil ? "Searching…" : "Loading details…") }
                if let error { Text(error).foregroundStyle(.secondary) }
                ForEach(matches) { match in
                    Button {
                        focusedField = nil
                        chosen = match
                        request = UUID()
                    } label: {
                        HStack(spacing: 12) {
                            DiscArtwork(url: match.poster).frame(width: 34, height: 51)
                            VStack(alignment: .leading) {
                                Text(match.title)
                                Text([match.year, match.kind == "tv" ? "TV Show" : "Movie"].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(request != nil)
                }
            }
            .navigationTitle("Match Disc")
            .toolbar { Button("Close") { dismiss() } }
        }
        .task(id: request) {
            guard request != nil, let token else { return }
            error = nil
            let client = DiscMetadataClient(api: TMDBAPI(token: token))
            do {
                if let chosen {
                    let details = try await client.details(for: chosen)
                    try Task.checkCancellation()
                    select(details)
                } else {
                    let found = try await client.matches(for: query.trimmingCharacters(in: .whitespacesAndNewlines))
                    try Task.checkCancellation()
                    matches = found
                    if found.isEmpty { error = "No matching movies or shows." }
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            request = nil
        }
    }

    private func search() {
        focusedField = nil
        guard token != nil, request == nil, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        chosen = nil
        matches = []
        request = UUID()
    }

    private func saveToken() {
        let value = tokenEntry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.unicodeScalars.allSatisfy({ (33...126).contains($0.value) }) else {
            error = "Enter a TMDB API read access token."
            return
        }
        do {
            try MediaServerAccountStore.trailerToken.storeValue(value)
            token = value
            tokenEntry = ""
            search()
        } catch { self.error = error.localizedDescription }
    }
}
private final class BlurayMenuReader: @unchecked Sendable {
    enum Event: Sendable {
        case overlay(CGImage?, backdrop: Int32?)
        case backdrop(Int32)
        case selected(Int32, Double)
        case failure(Int32)
    }

    enum Key: Int32 {
        case up = 12, down, left, right, enter
    }

    let events: AsyncStream<Event>
    private let send: AsyncStream<Event>.Continuation
    private let condition = NSCondition()
    private let stream: Clip.Stream
    private let reader: RangedMediaReader
    private var stopped = false
    private var commands: [(key: Key, x: Int32, y: Int32)] = []
    private var backdropSince: ContinuousClock.Instant?
    private var activeBackdrop: Int32?
    private var stillSince: ContinuousClock.Instant?
    private var lastOverlay: ContinuousClock.Instant?
    private var menuDeadline: ContinuousClock.Instant?
    private var showedOverlay = false
    private var timedOut = false

    init(stream: Clip.Stream) {
        self.stream = stream
        reader = RangedMediaReader(source: stream.url, authorization: stream.bluray?.authorization)
        (events, send) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(6))
    }

    func start() {
        menuDeadline = .now + .seconds(20)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let result = withExtendedLifetime(stream.fileAccess) {
                riftRunBlurayMenu(Unmanaged.passUnretained(self).toOpaque(), Self.read, Self.seek,
                                  Self.image, Self.playlist, Self.input)
            }
            if !condition.withLock({ stopped }), result < 0 {
                send.yield(.failure(timedOut ? RiftBlurayMenuUnavailable.rawValue : result))
            }
            send.finish()
        }
    }

    func stop() {
        condition.withLock { stopped = true; condition.broadcast() }
        reader.cancel()
    }

    func press(_ key: Key, x: Int32 = -1, y: Int32 = -1) {
        condition.withLock {
            guard !stopped, commands.count < 24 else { return }
            commands.append((key, x, y))
            condition.signal()
        }
    }

    private func nextInput(position: Double, still: Int32, x: UnsafeMutablePointer<Int32>?,
                           y: UnsafeMutablePointer<Int32>?) -> Int32 {
        condition.lock()
        defer { condition.unlock() }
        let now = ContinuousClock.now
        if !showedOverlay, let menuDeadline, now >= menuDeadline {
            timedOut = true
            return -2
        }
        if still > 0 {
            if stillSince == nil { stillSince = now }
            if still > 1, let stillSince, stillSince.duration(to: now) >= .seconds(Int(still - 1)) {
                self.stillSince = nil
                return -3
            }
        } else {
            stillSince = nil
        }
        if let backdropSince, position > 0 {
            guard position.isFinite else { return -2 }
            if backdropSince.duration(to: now) < .seconds(max(0, position - 1)) && commands.isEmpty {
                _ = condition.wait(until: Date(timeIntervalSinceNow: 0.025))
                if stopped { return -2 }
                if commands.isEmpty { return -4 }
            }
        }
        if still != 0 && commands.isEmpty {
            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.025))
        }
        if stopped { return -2 }
        if !commands.isEmpty {
            let command = commands.removeFirst()
            x?.pointee = command.x
            y?.pointee = command.y
            return command.key.rawValue
        }
        // libbluray must stay on the still until the disc runs a button command.
        return still > 0 ? -4 : -1
    }

    private static func worker(_ context: UnsafeMutableRawPointer?) -> BlurayMenuReader? {
        context.map { Unmanaged<BlurayMenuReader>.fromOpaque($0).takeUnretainedValue() }
    }

    private static let read: RiftRemuxRead = { context, bytes, count in
        guard let worker = worker(context), let bytes else { return -5 }
        return worker.reader.read(bytes, count: Int(count))
    }

    private static let seek: RiftRemuxSeek = { context, offset, whence in
        worker(context)?.reader.seek(offset, whence: whence) ?? -5
    }

    private static let image: RiftBlurayMenuImage = { context, pixels, width, height in
        guard let worker = worker(context) else { return }
        guard let pixels, width > 0, height > 0 else {
            worker.send.yield(.overlay(nil, backdrop: worker.activeBackdrop))
            return
        }
        worker.showedOverlay = true
        let now = ContinuousClock.now
        guard worker.lastOverlay?.duration(to: now) ?? .seconds(1) >= .milliseconds(25) else { return }
        worker.lastOverlay = now
        let stride = Int(width) * 4
        let bytes = Data(bytes: pixels, count: stride * Int(height))
        let provider = CGDataProvider(data: bytes as CFData)
        let image = provider.flatMap {
            CGImage(width: Int(width), height: Int(height), bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: $0,
                    decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
        worker.send.yield(.overlay(image, backdrop: worker.activeBackdrop))
    }

    private static let playlist: RiftBlurayMenuPlaylist = { context, playlist, start, selected in
        guard let worker = worker(context) else { return }
        if selected != 0 {
            worker.send.yield(.selected(playlist, start))
        } else {
            worker.backdropSince = .now
            worker.activeBackdrop = playlist
            worker.send.yield(.backdrop(playlist))
        }
    }

    private static let input: RiftBlurayMenuInput = { context, position, still, x, y in
        worker(context)?.nextInput(position: position, still: still, x: x, y: y) ?? -2
    }
}

private struct BlurayHDMVMenu: View {
    let stream: Clip.Stream
    let play: (Int32, Double) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var navigator: BlurayMenuReader?
    @State private var overlay: CGImage?
    @State private var backdrop: Int32?
    @State private var error: String?
    @State private var backdropError = false
    @State private var player = AVPlayer()
    #if os(tvOS)
    @FocusState private var menuFocused: Bool
    #endif

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let error {
                ContentUnavailableView("Couldn’t Open the Disc Menu", systemImage: "opticaldisc", description: Text(error))
            } else {
                menuInteraction
                if overlay == nil {
                    ProgressView("Opening disc menu…").allowsHitTesting(false)
                }
            }
            VStack {
                HStack {
                    Spacer()
                    Button("Close Disc Menu", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                }
                Spacer()
                if backdropError { Text("The menu background couldn’t be played.").font(.caption) }
            }
            .padding(24)
        }
        .task { await navigate() }
        .task(id: backdrop) {
            if let backdrop { await playBackdrop(backdrop) }
        }
        #if os(tvOS)
        .onExitCommand { dismiss() }
        #endif
    }

    @ViewBuilder private var menuInteraction: some View {
        #if os(tvOS)
        Button { navigator?.press(.enter) } label: { menuCanvas }
            .buttonStyle(.plain)
            .accessibilityLabel("Select Disc Menu Item")
            .focused($menuFocused)
            .onChange(of: overlay != nil) { _, visible in if visible { menuFocused = true } }
            .onMoveCommand { direction in
                switch direction {
                case .up: navigator?.press(.up)
                case .down: navigator?.press(.down)
                case .left: navigator?.press(.left)
                case .right: navigator?.press(.right)
                @unknown default: break
                }
            }
        #else
        menuCanvas
        #endif
    }

    private var menuCanvas: some View {
        GeometryReader { geometry in
            let width = overlay.map { Double($0.width) } ?? 1920
            let height = overlay.map { Double($0.height) } ?? 1080
            let scale = min(geometry.size.width / width, geometry.size.height / height)
            ZStack {
                DiscMenuVideo(player: player)
                if let overlay, scale > 0 {
                    Image(decorative: overlay, scale: 1)
                        .resizable().frame(width: width * scale, height: height * scale)
                        #if os(iOS)
                        .contentShape(Rectangle())
                        .gesture(SpatialTapGesture().onEnded { tap in
                            let x = Int32(max(0, min(width - 1, tap.location.x / scale)))
                            let y = Int32(max(0, min(height - 1, tap.location.y / scale)))
                            navigator?.press(.enter, x: x, y: y)
                        })
                        #endif
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func navigate() async {
        let navigator = BlurayMenuReader(stream: stream)
        self.navigator = navigator
        navigator.start()
        defer { navigator.stop() }
        for await event in navigator.events {
            guard !Task.isCancelled else { return }
            switch event {
            case .overlay(let image, let background):
                if let background, backdrop != background { backdrop = background }
                overlay = image
            case .backdrop(let list):
                if backdrop != list { backdrop = list }
                else if player.currentTime().seconds > 1 {
                    _ = await player.seek(to: .zero)
                    player.play()
                }
            case .selected(let playlist, let start):
                player.pause()
                dismiss()
                play(playlist, start)
                return
            case .failure(let code):
                player.pause()
                backdrop = nil
                error = BlurayPlayback.failure(code)
            }
        }
    }

    private func playBackdrop(_ playlist: Int32) async {
        guard var source = stream.bluray else { return }
        source.playlist = playlist
        source.menuBackground = true
        backdropError = false
        let session = LocalMKVSession(source: stream.url, audio: nil, start: 0, disc: source)
        defer { session.stop() }
        do {
            let url = try await session.start()
            guard !Task.isCancelled else { return }
            let item = AVPlayerItem(url: url)
            player.replaceCurrentItem(with: item)
            defer {
                if player.currentItem === item { player.replaceCurrentItem(with: nil) }
            }
            let start = ContinuousClock.now
            while item.status == .unknown, start.duration(to: .now) < .seconds(12) {
                try await Task.sleep(for: .milliseconds(80))
            }
            guard item.status == .readyToPlay else { throw URLError(.cannotDecodeContentData) }
            _ = await player.seek(to: .zero)
            try Task.checkCancellation()
            player.play()
            while !Task.isCancelled {
                if let duration = session.sourceDuration, player.currentTime().seconds >= duration - 0.12 {
                    _ = await player.seek(to: .zero)
                    player.play()
                }
                session.advance(to: player.currentTime().seconds)
                try await Task.sleep(for: .milliseconds(200))
            }
        } catch {
            if !Task.isCancelled { backdropError = true }
        }
    }
}

private struct DiscMenuVideo: UIViewRepresentable {
    let player: AVPlayer

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var video: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.isUserInteractionEnabled = false
        view.video.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.video.player = player
    }
}

#endif

struct PersonalMediaFile: Identifiable, Sendable {
    let url: URL
    var id: URL { url }
    var title: String { url.deletingPathExtension().lastPathComponent }
    var isDisc: Bool { url.pathExtension.lowercased() == "iso" }

    static func supports(_ url: URL) -> Bool {
        switch url.pathExtension.lowercased() {
        case "mp4", "m4v", "mov": true
        case "iso": LocalMKVPlayback.available
        default: false
        }
    }

    func clip(authorization: String? = nil, access: PersonalFolderAccess? = nil) -> Clip {
        if isDisc {
            return BlurayPlayback.clip(url: url, authorization: authorization, access: access)
        }
        let stream = Clip.Stream(url: url, mode: url.isFileURL ? .offline : .original,
                                 authorization: authorization, fileAccess: access)
        return Clip(title: title, source: "Personal Files", streams: [stream], codec: nil, resumeAt: 0)
    }
}

final class PersonalFolderAccess: Sendable {
    let url: URL
    private let accessing: Bool

    init(_ url: URL) {
        self.url = url
        accessing = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if accessing { url.stopAccessingSecurityScopedResource() }
    }

    convenience init(bookmark: Data) throws {
        var stale = false
        #if targetEnvironment(macCatalyst)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        let url = try URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
        self.init(url)
    }
}

@MainActor @Observable
final class PersonalFilesLibrary {
    private enum Folder: Codable, Sendable {
        case webDAV(NASConnection)
        case local(name: String, bookmark: Data)
    }

    private var folder = MediaServerAccountStore.personalFiles.loadValue(Folder.self)
    private(set) var files: [PersonalMediaFile] = []
    private(set) var revision = UUID()
    private(set) var scanning = false
    private(set) var error: String?
    @ObservationIgnored private var scanRequest = UUID()

    var folderName: String? {
        switch folder {
        case .webDAV(let connection):
            let name = connection.root.lastPathComponent
            return name.isEmpty || name == "/" ? connection.root.host : name
        case .local(let name, _): return name
        case nil: return nil
        }
    }

    var webDAVAddress: String? {
        guard case .webDAV(let connection) = folder else { return nil }
        return connection.root.absoluteString
    }

    fileprivate func save(_ url: URL, using connection: NASConnection) throws {
        try save(.webDAV(connection.scoped(to: url)))
    }

    func saveLocal(_ url: URL) throws {
        let access = PersonalFolderAccess(url)
        #if targetEnvironment(macCatalyst)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
        #else
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        let bookmark = try withExtendedLifetime(access) {
            try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        try save(.local(name: url.lastPathComponent, bookmark: bookmark))
    }

    private func save(_ folder: Folder) throws {
        try MediaServerAccountStore.personalFiles.storeValue(folder)
        changeFolder(folder)
    }

    func remove() throws {
        try MediaServerAccountStore.personalFiles.remove()
        changeFolder(nil)
    }

    private func changeFolder(_ folder: Folder?) {
        self.folder = folder
        files = []
        error = nil
        scanning = false
        rescan()
    }

    func rescan() {
        scanRequest = UUID()
        scanning = false
        revision = UUID()
    }

    func scan() async {
        guard let folder, !Task.isCancelled else { return }
        let request = UUID()
        scanRequest = request
        scanning = true
        error = nil
        defer {
            if scanRequest == request { scanning = false }
        }
        do {
            let folderData = try JSONEncoder().encode(folder)
            let cacheKey = ["personal-files", HomeDiskCache.namespace([folderData.base64EncodedString()])]
            if files.isEmpty, let saved = await HomeDiskCache.shared.read([URL].self, key: cacheKey) {
                guard !Task.isCancelled, scanRequest == request else { return }
                files = saved.filter(PersonalMediaFile.supports).map(PersonalMediaFile.init)
            }
            let result: [PersonalMediaFile]
            var skippedFolders = false
            switch folder {
            case .webDAV(let connection):
                (result, skippedFolders) = try await connection.scan()
            case .local(_, let bookmark):
                let worker = Task.detached(priority: .utility) {
                    try Self.scanLocal(bookmark)
                }
                result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            }
            guard !Task.isCancelled, scanRequest == request else { return }
            let scanned = Set(result.map(\.id))
            let withFallback = skippedFolders ? result + files.filter { !scanned.contains($0.id) } : result
            let incoming = retainingHomeOrder(withFallback, from: files, by: \.id)
            if incoming.map(\.id) != files.map(\.id) { files = incoming }
            if skippedFolders { error = "Some subfolders couldn’t be scanned." }
            let cacheable: [URL] = files.compactMap { file in
                guard let parts = URLComponents(url: file.url, resolvingAgainstBaseURL: false),
                      parts.query == nil, parts.user == nil, parts.password == nil else { return nil }
                return file.url
            }
            await HomeDiskCache.shared.write(cacheable, key: cacheKey)
        } catch {
            guard !Task.isCancelled, scanRequest == request else { return }
            self.error = error.localizedDescription
        }
    }

    private nonisolated static func scanLocal(_ bookmark: Data) throws -> [PersonalMediaFile] {
        let access = try PersonalFolderAccess(bookmark: bookmark)
        return try withExtendedLifetime(access) {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
            let coordinator = NSFileCoordinator()
            var coordinationError: NSError?
            var result: Result<[PersonalMediaFile], Error> = .failure(CocoaError(.fileReadNoPermission))
            coordinator.coordinate(readingItemAt: access.url, options: [.withoutChanges], error: &coordinationError) { root in
                result = Result {
                    guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
                                                                     options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
                        throw CocoaError(.fileReadNoPermission)
                    }
                    var files: [PersonalMediaFile] = []
                    for case let url as URL in walker {
                        try Task.checkCancellation()
                        guard let info = try? url.resourceValues(forKeys: keys),
                              info.isSymbolicLink != true, info.isRegularFile == true,
                              PersonalMediaFile.supports(url) else { continue }
                        files.append(PersonalMediaFile(url: url))
                    }
                    return files.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                }
            }
            if let coordinationError { throw coordinationError }
            return try result.get()
        }
    }

    func clip(for file: PersonalMediaFile) throws -> Clip {
        switch folder {
        case .webDAV(let connection) where connection.contains(file.url):
            return file.clip(authorization: connection.authorization)
        case .local(_, let bookmark):
            let access = try PersonalFolderAccess(bookmark: bookmark)
            guard file.url.standardizedFileURL.pathComponents.starts(with: access.url.standardizedFileURL.pathComponents),
                  FileManager.default.isReadableFile(atPath: file.url.path) else {
                throw CocoaError(.fileReadNoPermission)
            }
            return file.clip(access: access)
        default: throw CocoaError(.fileReadNoSuchFile)
        }
    }
}

struct NASPlaybackSettings: View {
    let library: PersonalFilesLibrary
    let play: (Clip) -> Void
    @State private var showingSetup = false
    @State private var confirmingRemoval = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Personal Files").font(.title3.bold()).accessibilityAddTraits(.isHeader)
            if let name = library.folderName {
                Label(name, systemImage: "folder")
                Button("Scan Folder", systemImage: "arrow.clockwise") { library.rescan() }
                Button("Remove Saved Folder", role: .destructive) { confirmingRemoval = true }
            }
            Button(library.folderName == nil ? "Set Up NAS or Storage" : "Change Storage Folder",
                   systemImage: "externaldrive.connected.to.line.below") { showingSetup = true }
                .accessibilityIdentifier("rift-personal-files-setup")
            if let error { Text(error).foregroundStyle(.secondary) }
        }
        .sheet(isPresented: $showingSetup) {
            NASSetupSheet(library: library) { clip in
                showingSetup = false
                play(clip)
            }
        }
        .confirmationDialog("Remove the saved folder?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("Remove Folder", role: .destructive) {
                do { try library.remove(); error = nil }
                catch { self.error = error.localizedDescription }
            }
        } message: {
            Text("Your files will stay in the original folder.")
        }
    }
}

private struct NASSetupSheet: View {
    let library: PersonalFilesLibrary
    let play: (Clip) -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("riftNASWebDAVAddress") private var savedAddress = ""
    @State private var discovery = NASDiscovery()
    @State private var showingAddress = false
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var connection: NASConnection?
    @State private var folder: URL?
    @State private var entries: [NASConnection.Entry] = []
    @State private var error: String?
    @State private var request: Task<Void, Never>?
    @FocusState private var focusedField: Field?

    private enum Field { case address, username, password }
    #if os(iOS)
    @State private var choosingImport = false
    @State private var importingFolder = false
    #endif

    var body: some View {
        NavigationStack {
            ScrollView {
                setupContent
                    .padding(24)
                    .frame(maxWidth: 720, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .navigationTitle("Set Up NAS or Storage")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .onAppear { discovery.start() }
        .onDisappear {
            discovery.stop()
            request?.cancel()
            request = nil
        }
        #if os(iOS)
        .fileImporter(isPresented: $choosingImport, allowedContentTypes: importingFolder ? [.folder] : [
            .mpeg4Movie, .quickTimeMovie, UTType(filenameExtension: "m4v") ?? .movie,
            UTType(filenameExtension: "iso") ?? .diskImage
        ]) { result in
            do {
                let url = try result.get()
                if importingFolder {
                    try library.saveLocal(url)
                    dismiss()
                } else if PersonalMediaFile.supports(url) {
                    play(PersonalMediaFile(url: url).clip(access: PersonalFolderAccess(url)))
                } else {
                    error = "Choose a supported video or Blu-ray ISO."
                }
            } catch { self.error = error.localizedDescription }
        }
        #endif
    }

    private var setupContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Choose a WebDAV device or enter a folder address manually.")
                .foregroundStyle(.secondary)
            if discovery.devices.isEmpty {
                Text(discovery.message).foregroundStyle(.secondary)
            }
            ForEach(discovery.devices) { device in
                Button(device.name, systemImage: "externaldrive.connected.to.line.below") {
                    showAddress(device.url.absoluteString)
                }
                .disabled(request != nil)
            }
            Button("Add Manually", systemImage: "plus") { showAddress(library.webDAVAddress ?? savedAddress) }
                .disabled(request != nil)
            #if os(iOS)
            Button("Choose Folder from Files", systemImage: "folder.badge.plus") {
                importingFolder = true
                choosingImport = true
            }
            Button("Open from Files", systemImage: "folder") {
                importingFolder = false
                choosingImport = true
            }
            #endif
            if showingAddress { addressForm }
            if request != nil { ProgressView("Loading folder…") }
            if let error { Text(error).foregroundStyle(.secondary) }
            if let connection, let folder {
                Text(folder.lastPathComponent.isEmpty ? folder.host ?? "Folder" : folder.lastPathComponent)
                    .font(.headline)
                Button("Use This Folder", systemImage: "checkmark") {
                    do {
                        try library.save(folder, using: connection)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("rift-personal-files-save-folder")
                .disabled(request != nil)
                if folder != connection.root {
                    Button("Parent Folder", systemImage: "arrow.up") {
                        if let parent = connection.parent(of: folder) { browse(parent, using: connection) }
                    }
                    .disabled(request != nil)
                }
                if entries.isEmpty && request == nil && error == nil {
                    Text("No folders or supported videos here.").foregroundStyle(.secondary)
                }
                ForEach(entries) { entry in
                    Button(entry.url.lastPathComponent, systemImage: entry.isFolder ? "folder" : "play.rectangle") {
                        if entry.isFolder { browse(entry.url, using: connection) }
                        else { play(PersonalMediaFile(url: entry.url).clip(authorization: connection.authorization)) }
                    }
                    .disabled(request != nil)
                }
            }
        }
        #if os(iOS)
        .textFieldStyle(.roundedBorder)
        #endif
    }

    private var addressForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("WebDAV folder or video URL", text: $address)
                .textContentType(.URL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedField, equals: .address)
                .submitLabel(.next)
                .onSubmit { focusedField = .username }
            TextField("Username (optional)", text: $username)
                .textContentType(.username)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focusedField, equals: .username)
                .submitLabel(.next)
                .onSubmit { focusedField = .password }
            SecureField("Password (optional)", text: $password)
                .textContentType(.password)
                .focused($focusedField, equals: .password)
                .submitLabel(.go)
                .onSubmit(openAddress)
            Button("Open URL", systemImage: "network", action: openAddress)
                .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || request != nil)
        }
    }

    private func showAddress(_ value: String) {
        address = value
        username = ""
        password = ""
        connection = nil
        folder = nil
        entries = []
        error = nil
        showingAddress = true
    }

    private func openAddress() {
        focusedField = nil
        guard request == nil, !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        error = nil
        do {
            let connection = try NASConnection(address: address, username: username, password: password)
            if PersonalMediaFile.supports(connection.root) {
                play(PersonalMediaFile(url: connection.root).clip(authorization: connection.authorization))
            } else {
                browse(connection.root, using: connection)
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func browse(_ url: URL, using connection: NASConnection) {
        error = nil
        request = Task {
            defer { if !Task.isCancelled { request = nil } }
            do {
                let entries = try await connection.contents(of: url)
                try Task.checkCancellation()
                self.connection = connection
                folder = url
                self.entries = entries
                if connection.root.query == nil { savedAddress = connection.root.absoluteString }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }
}

struct PersonalFilesShelf: View {
    let library: PersonalFilesLibrary
    let compact: Bool
    let play: (Clip) -> Void
    @State private var playbackError: String?
    #if RIFT_MKV_REMUX
    @State private var discSelection: Clip?
    @State private var pendingDiscPlayback: Clip?
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                HomeSectionHeading(title: "Personal Files", icon: .movies,
                                   identifier: "rift-home-personal-files")
                Spacer()
                Button("Scan Folder", systemImage: "arrow.clockwise") { library.rescan() }
                    .labelStyle(.iconOnly)
                    .disabled(library.scanning)
            }
            if library.files.isEmpty && !library.scanning && library.error == nil {
                Text("No supported videos found.").foregroundStyle(.secondary)
            }
            if !library.files.isEmpty || library.scanning {
                DashboardPosterShelf(compact: compact, itemIDs: library.files.map { $0.id.absoluteString },
                                     loadingCard: library.files.isEmpty ? .poster : nil) { width in
                    ForEach(library.files) { file in
                        Button {
                            do {
                                let clip = try library.clip(for: file)
                                #if RIFT_MKV_REMUX
                                if file.isDisc { discSelection = clip }
                                else { play(clip) }
                                #else
                                play(clip)
                                #endif
                                playbackError = nil
                            }
                            catch { playbackError = error.localizedDescription }
                        } label: {
                            fileCard(file, width: width)
                        }
                        .buttonStyle(DashboardButtonStyle())
                        .transition(.opacity)
                    }
                }
            }
            if let message = playbackError ?? library.error {
                Text(message).foregroundStyle(.secondary)
            }
        }
        .onChange(of: library.revision) { playbackError = nil }
        #if RIFT_MKV_REMUX
        .sheet(item: $discSelection, onDismiss: {
            if let pendingDiscPlayback { play(pendingDiscPlayback); self.pendingDiscPlayback = nil }
        }) { clip in
            if let stream = clip.streams.first {
                BlurayDiscDetails(clip: clip, stream: stream) { selection in
                    pendingDiscPlayback = selection
                    discSelection = nil
                }
            }
        }
        #endif
    }

    private func fileCard(_ file: PersonalMediaFile, width: CGFloat) -> some View {
        let matched = file.isDisc ? DiscSavedDetails.load(for: file.url).online : nil
        return VStack(alignment: .leading, spacing: MediaTileLayout.captionSpacing) {
            #if RIFT_MKV_REMUX
            if let poster = matched?.poster {
                DiscArtwork(url: poster)
                    .aspectRatio(MediaTileLayout.posterAspectRatio, contentMode: .fit)
            } else {
                filePlaceholder(file)
            }
            #else
            filePlaceholder(file)
            #endif
            MediaTileCaption(name: matched?.title ?? file.title)
        }
        .frame(width: width)
    }

    private func filePlaceholder(_ file: PersonalMediaFile) -> some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(.quaternary)
            .aspectRatio(MediaTileLayout.posterAspectRatio, contentMode: .fit)
            .overlay {
                Image(systemName: file.isDisc ? "opticaldisc" : "film")
                    .font(.largeTitle)
                    .accessibilityHidden(true)
            }
    }
}

@Observable private final class NASDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    struct Device: Identifiable {
        let name: String
        let url: URL
        var id: URL { url }
    }

    private(set) var devices: [Device] = []
    private(set) var message = "Looking for WebDAV devices…"
    @ObservationIgnored private var browsers: [NetServiceBrowser] = []
    @ObservationIgnored private var services: [NetService] = []
    @ObservationIgnored private var timeout: Task<Void, Never>?

    func start() {
        guard browsers.isEmpty else { return }
        message = "Looking for WebDAV devices…"
        for type in ["_webdav._tcp.", "_webdavs._tcp."] {
            let browser = NetServiceBrowser()
            browsers.append(browser)
            browser.delegate = self
            browser.searchForServices(ofType: type, inDomain: "local.")
        }
        timeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(5)) }
            catch { return }
            self?.message = "No WebDAV devices found. You can add a device manually."
        }
    }

    func stop() {
        timeout?.cancel()
        timeout = nil
        for browser in browsers { browser.delegate = nil; browser.stop() }
        for service in services { service.delegate = nil; service.stop() }
        browsers = []
        services = []
        devices = []
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        if let found = services.first(where: { $0.name == service.name && $0.type == service.type && $0.domain == service.domain }) {
            if let url = address(for: found) { devices.removeAll { $0.id == url } }
            found.delegate = nil
            found.stop()
            services.removeAll { $0 === found }
        }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard let url = address(for: sender), !devices.contains(where: { $0.id == url }) else { return }
        devices.append(Device(name: sender.name, url: url))
        devices.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func address(for service: NetService) -> URL? {
        guard let hostname = service.hostName, service.port > 0 else { return nil }
        var components = URLComponents()
        components.scheme = service.type.hasPrefix("_webdavs.") ? "https" : "http"
        components.host = hostname.hasSuffix(".") ? String(hostname.dropLast()) : hostname
        components.port = service.port
        let path = service.txtRecordData().flatMap { NetService.dictionary(fromTXTRecord: $0)["path"] }
            .flatMap { String(data: $0, encoding: .utf8) }
        components.path = path.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/"
        return components.url
    }
}

private struct NASConnection: Codable, Sendable {
    struct Entry: Identifiable, Sendable {
        let url: URL
        let isFolder: Bool
        var id: URL { url }
    }

    let root: URL
    let authorization: String?

    private init(root: URL, authorization: String?) {
        self.root = root
        self.authorization = authorization
    }

    func scoped(to url: URL) -> Self {
        Self(root: url, authorization: authorization)
    }

    init(address: String, username: String, password: String) throws {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.fragment == nil else {
            throw AccessError.invalidAddress
        }
        if !username.isEmpty || !password.isEmpty {
            guard scheme == "https" else { throw AccessError.insecurePassword }
            guard !username.contains(":") else { throw AccessError.invalidUsername }
            let credentials = Data("\(username):\(password)".utf8).base64EncodedString()
            authorization = "Basic \(credentials)"
        } else {
            authorization = nil
        }
        if parts.url.map(PersonalMediaFile.supports) != true, !parts.percentEncodedPath.hasSuffix("/") {
            parts.percentEncodedPath += "/"
        }
        guard let url = parts.url else { throw AccessError.invalidAddress }
        root = url
    }

    func parent(of url: URL) -> URL? {
        var parent = url.deletingLastPathComponent()
        if !parent.absoluteString.hasSuffix("/") { parent.append(path: "", directoryHint: .isDirectory) }
        return contains(parent) ? parent : nil
    }

    func contains(_ url: URL) -> Bool {
        guard MediaServerAPI.sameOrigin(root, url) else { return false }
        let base = root.standardized.pathComponents
        return url.standardized.pathComponents.starts(with: base)
    }

    func scan() async throws -> (files: [PersonalMediaFile], skippedFolders: Bool) {
        var pending = [root]
        var visited = Set<URL>()
        var files = Set<URL>()
        var skippedFolders = false
        while let folder = pending.popLast() {
            try Task.checkCancellation()
            guard visited.insert(folder).inserted else { continue }
            do {
                for entry in try await contents(of: folder) {
                    if entry.isFolder { pending.append(entry.url) }
                    else { files.insert(entry.url) }
                }
            } catch {
                try Task.checkCancellation()
                if folder == root { throw error }
                skippedFolders = true
            }
        }
        let sorted = files.map(PersonalMediaFile.init).sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.url.absoluteString < $1.url.absoluteString : order == .orderedAscending
        }
        return (sorted, skippedFolders)
    }

    func contents(of folder: URL) async throws -> [Entry] {
        var request = URLRequest(url: folder, timeoutInterval: 10)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.httpBody = Data(#"<propfind xmlns="DAV:"><prop><resourcetype/></prop></propfind>"#.utf8)
        let (data, response) = try await MediaServerSession().data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, status == 207 else {
            throw AccessError.webDAV
        }
        let results = try DAVFolderListing.parse(data)
        var seen: Set<URL> = []
        let entries = results.compactMap { entry -> Entry? in
            guard var url = URL(string: entry.path, relativeTo: folder)?.absoluteURL.standardized,
                  url.user == nil, url.password == nil, url.fragment == nil, contains(url),
                  Array(url.pathComponents.dropLast()) == folder.pathComponents,
                  (entry.isFolder || PersonalMediaFile.supports(url)) else { return nil }
            if entry.isFolder, !url.hasDirectoryPath { url.append(path: "", directoryHint: .isDirectory) }
            guard seen.insert(url).inserted else { return nil }
            return Entry(url: url, isFolder: entry.isFolder)
        }
        return entries.sorted {
            if $0.isFolder != $1.isFolder { return $0.isFolder }
            return $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending
        }
    }

    enum AccessError: LocalizedError {
        case invalidAddress, insecurePassword, invalidUsername, webDAV, unreadableListing

        var errorDescription: String? {
            switch self {
            case .invalidAddress: "Enter an HTTP or HTTPS link to a supported video or WebDAV folder."
            case .insecurePassword: "Use HTTPS when signing in to your NAS."
            case .invalidUsername: "The WebDAV username can’t contain a colon."
            case .webDAV: "The server didn’t return a WebDAV folder. Check the address and sign-in details."
            case .unreadableListing: "Rift couldn’t read the WebDAV folder listing."
            }
        }
    }
}

private final class DAVFolderListing: NSObject, XMLParserDelegate {
    private var entries: [(path: String, isFolder: Bool)] = []
    private var path: String?
    private var isFolder = false
    private var readingPath = false

    static func parse(_ data: Data) throws -> [(path: String, isFolder: Bool)] {
        let listing = DAVFolderListing()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = listing
        guard parser.parse() else { throw NASConnection.AccessError.unreadableListing }
        return listing.entries
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        guard namespaceURI == "DAV:" else { return }
        switch elementName {
        case "response": path = nil; isFolder = false
        case "href": path = ""; readingPath = true
        case "collection": isFolder = true
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if readingPath { path?.append(string) }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        guard namespaceURI == "DAV:" else { return }
        switch elementName {
        case "href": readingPath = false
        case "response":
            if let path { entries.append((path.trimmingCharacters(in: .whitespacesAndNewlines), isFolder)) }
        default: break
        }
    }
}
