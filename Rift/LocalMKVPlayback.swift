import Foundation
import VideoToolbox

enum NativeVideoPlayback {
    static let supportsAV1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)

    static func supports(_ codec: String?) -> Bool {
        switch codec?.lowercased() {
        case "h264", "hevc", "h265": return true
        case "av1", "av01": return supportsAV1
        default: return false
        }
    }
}

enum LocalMKVPlayback {
    enum AudioDecoder: String, Sendable {
        case dts = "DTS"
        case trueHD = "Dolby TrueHD"
        case opus = "Opus"
        case vorbis = "Vorbis"
        case mp3 = "MP3"

        init?(_ track: PlaybackTrack, legacyAVI: Bool) {
            if track.audioFormat == .trueHD {
                self = .trueHD
            } else if track.codec?.lowercased() == "opus" {
                self = .opus
            } else if track.codec?.lowercased() == "vorbis" {
                self = .vorbis
            } else if legacyAVI && track.codec?.lowercased() == "mp3" {
                self = .mp3
            } else if track.audioFormat == .unsupported &&
                        (track.codec?.lowercased() == "dca" ||
                         track.codec?.lowercased().hasPrefix("dts") == true ||
                         track.name.localizedCaseInsensitiveContains("DTS")) {
                self = .dts
            } else {
                return nil
            }
        }
    }

    enum LegacyVideo: String, Sendable {
        case mpeg4 = "MPEG-4 Part 2"
        case microsoftMPEG4V3 = "Microsoft MPEG-4 v3"

        init?(container: String?, codec: String?) {
            guard container?.lowercased() == "avi" else { return nil }
            switch codec?.lowercased() {
            case "mpeg4", "mpeg4visual", "divx", "xvid": self = .mpeg4
            case "msmpeg4", "msmpeg4v3", "mp43", "mpg3", "div3", "div4", "div5", "div6", "dvx3", "ap41", "col0", "col1":
                self = .microsoftMPEG4V3
            default: return nil
            }
        }
    }

    struct Plan: Sendable {
        let index: Int32
        let channels: Int32
        let decoder: AudioDecoder?
        let copiesFLAC: Bool
        let legacyVideo: LegacyVideo?
    }

    enum Eligibility: String, Sendable {
        case ready = "Eligible"
        case disabled = "Unavailable in this build"
        case quality = "Quality or subtitle selection requires another route"
        case container = "Container is outside the on-device path"
        case video = "Video codec is outside the on-device path"
        case audioCount = "On-device repackaging could not identify the requested audio track"
        case audio = "Audio codec is outside the on-device path"
        case subtitles = "Selected subtitles need another route"
    }

    static var available: Bool {
        #if RIFT_MKV_REMUX
        true
        #else
        false
        #endif
    }

    static func plan(container: String?, video: String?, tracks: [PlaybackTrack],
                     preferences: PlaybackPreferences) -> Plan? {
        guard eligibility(container: container, video: video, tracks: tracks, preferences: preferences) == .ready else {
            return nil
        }
        let tracks = tracks.filter { $0.kind == .audio }
        guard let track = selectedAudio(tracks, requested: preferences.audio) else { return nil }
        let legacyVideo = LegacyVideo(container: container, codec: video)
        return Plan(index: track.streamIndex.flatMap(Int32.init(exactly:)) ?? -1,
                    channels: track.channels.flatMap(Int32.init(exactly:)) ?? 0,
                    decoder: AudioDecoder(track, legacyAVI: legacyVideo != nil), copiesFLAC: track.codec?.lowercased() == "flac",
                    legacyVideo: legacyVideo)
    }

    static func eligibility(container: String?, video: String?, tracks: [PlaybackTrack],
                            preferences: PlaybackPreferences) -> Eligibility {
        guard available else { return .disabled }
        let subtitle = LocalSubtitle.selected(in: tracks, preferences: preferences)
        guard preferences.quality == .automatic, preferences.allowsVideoCopy || subtitle != nil else { return .quality }
        let audio = tracks.filter { $0.kind == .audio }
        guard let selected = selectedAudio(audio, requested: preferences.audio) else { return .audioCount }
        let legacyAVI = LegacyVideo(container: container, codec: video) != nil
        let decodesAudio = AudioDecoder(selected, legacyAVI: legacyAVI) != nil
        let copiesFLAC = selected.codec?.lowercased() == "flac"
        let handlesSelectedTrack = decodesAudio || copiesFLAC
        let transportStream = ["mpegts", "ts", "m2ts", "mts"].contains(container?.lowercased() ?? "")
        let av1 = ["av1", "av01"].contains(video?.lowercased() ?? "")
        let handlesVideoCopy = handlesSelectedTrack || subtitle != nil || transportStream || av1
        if !legacyAVI {
            let containers = decodesAudio || subtitle?.requiresRemux == true ? ["mkv", "mp4", "m4v", "mov"] : ["mkv"]
            guard transportStream || containers.contains(container?.lowercased() ?? "") else { return .container }
            guard handlesVideoCopy ? NativeVideoPlayback.supports(video) : video?.lowercased() == "h264" else { return .video }
        }
        if audio.count != 1 && (!(handlesVideoCopy || legacyAVI) || selected.streamIndex.flatMap(Int32.init(exactly:)).map({ $0 >= 0 }) != true) {
            return .audioCount
        }
        guard handlesSelectedTrack || [.aac, .ac3, .eac3].contains(selected.audioFormat) else { return .audio }
        if preferences.subtitles == .automatic &&
            tracks.contains(where: { $0.kind == .subtitles && ($0.isDefault || $0.isForced) }) { return .subtitles }
        return .ready
    }

    private static func selectedAudio(_ tracks: [PlaybackTrack], requested: Int?) -> PlaybackTrack? {
        if let requested { return tracks.first { $0.id == requested } }
        return tracks.first(where: \.isDefault) ?? tracks.first
    }

}

#if RIFT_MKV_REMUX
import Network

// A single worker owns FFmpeg and the original-file cursor for the lifetime of the player item.
final class LocalMKVSession: @unchecked Sendable {
    private let reader: RangedMediaReader
    private let audio: LocalMKVPlayback.Plan?
    private let subtitle: LocalSubtitle?
    private let requestedStart: Double
    private let disc: BlurayPlayback.Source?
    private let directory = FileManager.default.temporaryDirectory.appending(path: "RiftMKV-\(UUID())", directoryHint: .isDirectory)
    private let path = UUID().uuidString
    private let queue = DispatchQueue(label: "Rift MKV HTTP")
    private let condition = NSCondition()
    private var stopped = false
    private var remuxErrorCode: Int32?
    private var completed = false
    private var outputAudioChannels: Int32?
    private var playhead = 0.0
    private var pendingSeekTime: Double?
    private var readAhead = 24.0
    private var cacheCheckedAt = -3.0
    private var windowStart = 0.0
    private var firstVisibleSegment = 0
    private var firstStoredSegment = 0
    private var timelineStart = 0.0
    private var timelineDuration: Double?
    private var hasPlaybackPosition = false
    private var subtitleCues: [(cue: SubtitleCue, bytes: Int)] = []
    private var subtitleBytes = 0
    @MainActor private var listener: NWListener?
    @MainActor private var workerStarted = false
    private var workerDone = false

    init(source: URL, audio: LocalMKVPlayback.Plan?, subtitle: LocalSubtitle? = nil, start: Double,
         disc: BlurayPlayback.Source? = nil, largerSequentialReads: Bool = false) {
        self.reader = RangedMediaReader(source: source, authorization: disc?.authorization,
                                        largerSequentialReads: largerSequentialReads)
        self.disc = disc
        self.audio = audio
        self.subtitle = subtitle
        self.requestedStart = start
    }

    @MainActor func start() async throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: queue)
            receive(connection, header: Data())
        }
        listener.start(queue: queue)

        workerStarted = true
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let subtitleIndex: Int32
            let subtitleFormat: Int32
            if case let .embedded(index, format) = subtitle {
                subtitleIndex = index
                subtitleFormat = format.rawValue
            } else {
                subtitleIndex = -1
                subtitleFormat = 0
            }
            let result = directory.appending(path: "play.m3u8").path.withCString { playlist in
                let context = Unmanaged.passUnretained(self).toOpaque()
                if let disc {
                    let preferred = disc.audioLanguages.first ?? ""
                    let alternate = disc.audioLanguages.dropFirst().first ?? preferred
                    return riftRemuxBluray(playlist, context, disc.playlist ?? -1, disc.menuBackground ? 1 : 0,
                                          preferred, alternate, requestedStart,
                                          Self.read, Self.seek, Self.keepGoing, Self.audioInfo, Self.timeline)
                }
                return riftRemuxMKV(playlist, context, audio?.index ?? -1, audio?.channels ?? 0,
                             audio?.decoder != nil ? 1 : 0, audio?.copiesFLAC == true ? 1 : 0,
                             audio?.legacyVideo != nil ? 1 : 0, subtitleIndex, subtitleFormat, requestedStart,
                             Self.read, Self.seek, Self.keepGoing, Self.audioInfo, Self.timeline, Self.receiveSubtitle)
            }
            let remove = condition.withLock {
                workerDone = true
                remuxErrorCode = result < 0 ? result : nil
                completed = result >= 0
                return stopped
            }
            if remove { removeCache() }
        }
        let deadline = ContinuousClock.now + .seconds(20)
        let playlist = "play.m3u8"
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            guard failureCode == nil else { throw BufferedPlaybackError.unsupported }
            let prepareToEnd = requestedStart > 0 && sourceDuration.map { $0 - requestedStart <= 24 } == true
            if (!prepareToEnd || isComplete), let port = listener.port,
               FileManager.default.fileExists(atPath: directory.appending(path: playlist).path),
               let url = URL(string: "http://127.0.0.1:\(port.rawValue)/\(path)/\(playlist)") {
                return url
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw URLError(.timedOut)
    }

    var failureCode: Int32? { condition.withLock { remuxErrorCode } }
    var readFailure: String? { reader.failureDescription }
    func takeReadRecovery() -> RangedMediaReader.Recovery? { reader.takeRecovery() }
    var isComplete: Bool { condition.withLock { completed } }
    var sourceStart: Double { condition.withLock { timelineStart } }
    var sourceDuration: Double? { condition.withLock { timelineDuration } }

    func subtitles(at seconds: Double) -> [SubtitleCue] {
        condition.withLock { SubtitleCue.visible(in: subtitleCues.map(\.cue), at: seconds) }
    }

    private static let receiveSubtitle: RiftRemuxSubtitle = { context, start, end, bytes, count, x, y, width, height, canvasWidth, canvasHeight in
        guard let context, start.isFinite, end > start else { return }
        let session = Unmanaged<LocalMKVSession>.fromOpaque(context).takeUnretainedValue()
        let content: SubtitleCue.Content
        if let bytes, count > 0 {
            let data = Data(bytes: bytes, count: Int(count))
            if width > 0, height > 0, canvasWidth > 0, canvasHeight > 0 {
                guard let provider = CGDataProvider(data: data as CFData),
                      let image = CGImage(width: Int(width), height: Int(height), bitsPerComponent: 8,
                                          bitsPerPixel: 32, bytesPerRow: Int(width) * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                                          provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return }
                let frame = CGRect(x: Double(x) / Double(canvasWidth), y: Double(y) / Double(canvasHeight),
                                   width: Double(width) / Double(canvasWidth), height: Double(height) / Double(canvasHeight))
                content = .bitmap(.init(image: image, frame: frame))
            } else {
                content = .text(SubtitleCue.plainText(String(decoding: data, as: UTF8.self)))
            }
        } else {
            content = .clear
        }
        session.condition.withLock {
            guard !session.stopped else { return }
            let cue = SubtitleCue(start: start, end: end, content: content)
            let index = session.subtitleCues.firstIndex { $0.cue.start > start } ?? session.subtitleCues.endIndex
            session.subtitleCues.insert((cue, Int(count)), at: index)
            session.subtitleBytes += Int(count)
            while session.subtitleBytes > 64 * 1024 * 1024 || session.subtitleCues.count > 1024 {
                session.subtitleBytes -= session.subtitleCues.removeFirst().bytes
            }
        }
    }

    func keeps(_ time: Double) -> Bool {
        condition.withLock { time >= windowStart }
    }
    var copiedFLACChannels: Int32? {
        guard audio?.copiesFLAC == true else { return nil }
        return condition.withLock { outputAudioChannels }
    }

    var decodedAudio: (decoder: LocalMKVPlayback.AudioDecoder, channels: Int32)? {
        guard let decoder = audio?.decoder, let channels = condition.withLock({ outputAudioChannels }) else { return nil }
        return (decoder, channels)
    }

    func prepareNearbySeek(to time: Double) -> Bool {
        condition.withLock {
            guard !stopped, !completed, time > playhead, time <= playhead + readAhead else { return false }
            pendingSeekTime = time
            condition.broadcast()
            return true
        }
    }

    func cancelPreparedSeek() {
        condition.withLock {
            pendingSeekTime = nil
            condition.broadcast()
        }
    }

    func advance(to time: Double) {
        guard time.isFinite else { return }
        condition.withLock {
            playhead = time
            hasPlaybackPosition = true
            condition.broadcast()
        }
    }

    @MainActor func stop() {
        listener?.cancel()
        listener = nil
        let cleanup = condition.withLock {
            stopped = true
            condition.broadcast()
            return !workerStarted || workerDone
        }
        reader.cancel()
        if cleanup { removeCache() }
    }

    private func removeCache() { try? FileManager.default.removeItem(at: directory) }

    private static let read: RiftRemuxRead = { context, bytes, count in
        guard let context, let bytes else { return -5 }
        return Unmanaged<LocalMKVSession>.fromOpaque(context).takeUnretainedValue()
            .reader.read(bytes, count: Int(count))
    }

    private static let seek: RiftRemuxSeek = { context, offset, whence in
        guard let context else { return -5 }
        return Unmanaged<LocalMKVSession>.fromOpaque(context).takeUnretainedValue()
            .reader.seek(offset, whence: whence)
    }

    private static let keepGoing: RiftRemuxContinue = { context, seconds in
        guard let context else { return 0 }
        return Unmanaged<LocalMKVSession>.fromOpaque(context).takeUnretainedValue()
            .permitWriting(at: seconds) ? 1 : 0
    }

    private static let audioInfo: RiftRemuxAudioInfo = { context, channels in
        guard let context else { return }
        let session = Unmanaged<LocalMKVSession>.fromOpaque(context).takeUnretainedValue()
        session.condition.withLock { session.outputAudioChannels = channels }
    }

    private static let timeline: RiftRemuxTimeline = { context, start, duration in
        guard let context else { return }
        let session = Unmanaged<LocalMKVSession>.fromOpaque(context).takeUnretainedValue()
        session.condition.withLock {
            session.timelineStart = start
            session.timelineDuration = duration > 0 ? duration : nil
            session.playhead = max(0, session.requestedStart - start)
        }
    }

    private func permitWriting(at seconds: Double) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        guard !stopped else { return false }
        if seconds - cacheCheckedAt >= 3 || seconds > max(playhead, pendingSeekTime ?? playhead) + readAhead {
            if let playlist = readPlaylist() {
                // Leave room for AVPlayer's live buffer when keyframes make segments longer.
                readAhead = max(readAhead, min(playlist.targetDuration * 4, 120))
                if hasPlaybackPosition { trimCache(playlist) }
            }
            cacheCheckedAt = seconds
        }
        while !stopped && seconds > max(playhead, pendingSeekTime ?? playhead) + readAhead { condition.wait() }
        return !stopped
    }

    private func readPlaylist() -> LocalPlaylist? {
        guard let text = try? String(contentsOf: directory.appending(path: "play.m3u8"), encoding: .utf8) else { return nil }
        return LocalPlaylist(text)
    }

    // Keep a rewind window and let recently removed playlist entries expire before deleting their files.
    private func trimCache(_ playlist: LocalPlaylist) {
        let retainedBehind = max(24, playlist.targetDuration * 2)
        let grace = max(12, playlist.targetDuration * 2)
        while firstVisibleSegment < playlist.segments.count - 4,
              playlist.segments[firstVisibleSegment].end <= playhead - retainedBehind {
            windowStart = playlist.segments[firstVisibleSegment].end
            firstVisibleSegment += 1
        }
        while firstStoredSegment < firstVisibleSegment,
              playlist.segments[firstStoredSegment].end <= playhead - retainedBehind - grace {
            try? FileManager.default.removeItem(at: directory.appending(path: playlist.segments[firstStoredSegment].name))
            firstStoredSegment += 1
        }
    }

    private func receive(_ connection: NWConnection, header: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] content, _, complete, error in
            guard let self, let content, error == nil else { connection.cancel(); return }
            let bytes = header + content
            let end = Data("\r\n\r\n".utf8)
            if bytes.range(of: end) != nil, let request = String(data: bytes, encoding: .utf8) {
                respond(connection, request: request)
            } else if !complete && bytes.count < 8192 {
                receive(connection, header: bytes)
            } else {
                connection.cancel()
            }
        }
    }

    private func respond(_ connection: NWConnection, request: String) {
        let fields = request.split(separator: "\n").first?.split(separator: " ") ?? []
        let method = fields.first
        let components = fields.count > 1 ? fields[1].split(separator: "/") : []
        let name = components.last.map(String.init) ?? ""
        let segment = name.hasPrefix("play") && name.hasSuffix(".m4s") &&
            Int(name.dropFirst(4).dropLast(4)) != nil
        guard (method == "HEAD" || method == "GET"), components.count == 2, components.first == Substring(path),
              (name == "init.mp4" || name == "play.m3u8" || segment),
              let data = try? Data(contentsOf: directory.appending(path: name), options: .mappedIfSafe),
              data.count <= 64 * 1024 * 1024 else {
            send(connection, status: "404 Not Found", body: Data(), type: "text/plain", head: false)
            return
        }
        let type = name.hasSuffix(".m3u8") ? "application/vnd.apple.mpegurl" : "video/mp4"
        let body: Data
        if name == "play.m3u8", let playlist = LocalPlaylist(String(decoding: data, as: UTF8.self)) {
            body = playlist.window(from: condition.withLock { firstVisibleSegment })
        } else {
            body = data
        }
        send(connection, status: "200 OK", body: body, type: type, head: method == "HEAD")
    }

    private func send(_ connection: NWConnection, status: String, body: Data, type: String, head: Bool) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(header.utf8) + (head ? Data() : body), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}


private struct LocalPlaylist {
    struct Segment {
        let durationLine: Substring
        let name: String
        let end: Double
    }

    let header: [Substring]
    let segments: [Segment]
    let targetDuration: Double
    let ended: Bool

    init?(_ text: String) {
        let lines = text.split(separator: "\n")
        let targetPrefix = "#EXT-X-TARGETDURATION:"
        guard let target = lines.first(where: { $0.hasPrefix(targetPrefix) }),
              let duration = Double(target.dropFirst(targetPrefix.count)), duration > 0,
              let first = lines.firstIndex(where: { $0.hasPrefix("#EXTINF:") }) else { return nil }
        targetDuration = duration
        ended = lines.last == "#EXT-X-ENDLIST"
        header = lines[..<first].filter {
            !$0.hasPrefix("#EXT-X-PLAYLIST-TYPE:") && !$0.hasPrefix("#EXT-X-MEDIA-SEQUENCE:")
        }
        let tail = lines[first...]
        var list: [Segment] = []
        var end = 0.0
        for index in stride(from: tail.startIndex, to: tail.endIndex - 1, by: 2) {
            let tag = tail[index]
            let name = tail[index + 1]
            guard tag.hasPrefix("#EXTINF:"), name.hasPrefix("play"), name.hasSuffix(".m4s"),
                  Int(name.dropFirst(4).dropLast(4)) != nil,
                  let duration = Double(tag.dropFirst(8).prefix(while: { $0 != "," })) else { return nil }
            end += duration
            list.append(Segment(durationLine: tag, name: String(name), end: end))
        }
        segments = list
    }

    func window(from first: Int) -> Data {
        let start = min(first, max(0, segments.count - 1))
        var lines = header.map(String.init)
        lines.append("#EXT-X-MEDIA-SEQUENCE:\(start)")
        for segment in segments.dropFirst(start) {
            lines.append(String(segment.durationLine))
            lines.append(segment.name)
        }
        if ended { lines.append("#EXT-X-ENDLIST") }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }
}

// A demux worker owns the cursor; cancellation can arrive from the player thread.
final class RangedMediaReader: @unchecked Sendable {
    struct Recovery {
        var count: Int
        var lastCause: String
    }

    private let source: URL
    private let authorization: String?
    private let largerSequentialReads: Bool
    private var localFile: FileHandle?
    private var accessingFile = false
    private let lock = NSLock()
    private var stopped = false
    private var pendingRead: PendingRange?
    private var readFailure: String?
    private var recoveredReads: Recovery?
    private var cursor: Int64 = 0
    private var length: Int64?
    private var etag: String?
    private var digest: String?
    private var range = Data()
    private var rangeStart: Int64 = 0

    init(source: URL, authorization: String? = nil, largerSequentialReads: Bool = false) {
        self.source = source
        self.authorization = authorization
        self.largerSequentialReads = largerSequentialReads
    }

    var failureDescription: String? { lock.withLock { readFailure } }

    func takeRecovery() -> Recovery? {
        lock.withLock {
            defer { recoveredReads = nil }
            return recoveredReads
        }
    }

    deinit {
        try? localFile?.close()
        if accessingFile { source.stopAccessingSecurityScopedResource() }
    }

    private func openLocalFile() throws -> FileHandle {
        if let localFile { return localFile }
        accessingFile = source.startAccessingSecurityScopedResource()
        do {
            let handle = try FileHandle(forReadingFrom: source)
            length = Int64(exactly: try handle.seekToEnd())
            localFile = handle
            return handle
        } catch {
            if accessingFile { source.stopAccessingSecurityScopedResource() }
            accessingFile = false
            throw error
        }
    }

    func cancel() {
        lock.withLock {
            stopped = true
            pendingRead?.task.cancel()
        }
    }

    func read(_ destination: UnsafeMutablePointer<UInt8>, count: Int) -> Int32 {
        guard !lock.withLock({ stopped }) else { return -5 }
        if let length, cursor >= length { return -541478725 } // AVERROR_EOF
        if source.isFileURL {
            do {
                let file = try openLocalFile()
                try file.seek(toOffset: UInt64(cursor))
                guard let bytes = try file.read(upToCount: count), !bytes.isEmpty else { return -541478725 }
                bytes.copyBytes(to: destination, count: bytes.count)
                cursor += Int64(bytes.count)
                return Int32(bytes.count)
            } catch { return -5 }
        }
        if cursor < rangeStart || cursor - rangeStart >= range.count {
            guard loadRange() else { return -5 }
        }
        let start = Int(cursor - rangeStart)
        let size = min(count, range.count - start)
        guard size > 0 else { return -541478725 }
        range.copyBytes(to: UnsafeMutableBufferPointer(start: destination, count: size), from: start..<(start + size))
        cursor += Int64(size)
        return Int32(size)
    }

    private func loadRange() -> Bool {
        let sequential = !range.isEmpty && cursor - rangeStart == Int64(range.count)
        let request = lock.withLock { pendingRead }.flatMap { $0.bytes.contains(cursor) ? $0 : nil }
            ?? startRange(at: cursor, sequential: sequential)
        guard let request else { return false }
        // Only the demux worker waits. A sequential read can finish while the current range is consumed.
        let finished = request.completion.wait(timeout: .now() + 18) == .success
        let cancelled = lock.withLock {
            pendingRead = nil
            return stopped
        }
        guard !cancelled else { return false }
        guard finished else {
            request.task.cancel()
            lock.withLock { readFailure = "Range read timed out" }
            return false
        }
        guard let response = request.reply.value else {
            lock.withLock { readFailure = request.reply.failure }
            return false
        }
        guard length == nil || length == response.length,
              etag == nil || etag == response.etag,
              digest == nil || digest == response.digest else {
            lock.withLock { readFailure = Self.describe(BufferedPlaybackError.changedFile) }
            return false
        }
        lock.withLock {
            readFailure = nil
            if let cause = request.reply.retriedAfter {
                recoveredReads = Recovery(count: (recoveredReads?.count ?? 0) + 1, lastCause: cause)
            }
        }
        length = response.length
        etag = response.etag
        digest = response.digest
        range = response.data
        rangeStart = request.bytes.lowerBound
        let end = rangeStart + Int64(range.count)
        if sequential, end < response.length {
            _ = startRange(at: end, sequential: true)
        }
        return true
    }

    private func startRange(at position: Int64, sequential: Bool) -> PendingRange? {
        let size: Int64 = largerSequentialReads && sequential ? 4 * 1024 * 1024 : 1024 * 1024
        let (end, overflow) = position.addingReportingOverflow(size)
        guard !overflow else { return nil }
        let bytes = position..<(length.map { min($0, end) } ?? end)
        let reply = RemuxReply()
        let completion = DispatchSemaphore(value: 0)
        let task = Task.detached(priority: .userInitiated) { [source, authorization] in
            defer { completion.signal() }
            do {
                reply.value = try await Self.fetch(bytes, source: source, authorization: authorization, result: reply)
            } catch {
                reply.failure = Self.describe(error)
            }
        }
        let request = PendingRange(bytes: bytes, reply: reply, completion: completion, task: task)
        lock.withLock {
            pendingRead?.task.cancel()
            pendingRead = request
            if stopped { task.cancel() }
        }
        return request
    }

    private static func fetch(_ bytes: Range<Int64>, source: URL, authorization: String?,
                              result: RemuxReply) async throws -> MediaRangeTransport.Reply {
        var prefix: MediaRangeTransport.Reply?
        var failure: Error = BufferedPlaybackError.invalidRange
        for attempt in 0..<3 {
            try Task.checkCancellation()
            let retained = prefix?.data.count ?? 0
            // Verify a small overlap when the server provides no strong representation validator.
            let hasStrongETag = prefix?.etag.map { !$0.hasPrefix("W/") } ?? false
            let needsOverlap = prefix?.digest == nil && !hasStrongETag
            let overlap = needsOverlap && retained > 0 ? min(64 * 1024, max(1, retained / 2)) : 0
            let start = bytes.lowerBound + Int64(retained - overlap)
            let end = min(prefix?.length ?? bytes.upperBound, bytes.upperBound)
            do {
                let response = try await MediaRangeTransport.shared.fetch(start..<end, at: source, authorization: authorization,
                                                                          retainPartial: true)
                let combined = try merge(prefix, response, overlap: overlap)
                if let cause = result.retriedAfter, retained > overlap {
                    result.retriedAfter = "\(cause) · Reused \(retained - overlap) bytes"
                }
                return combined
            } catch let interruption as MediaRangeTransport.InterruptedReply {
                prefix = try merge(prefix, interruption.reply, overlap: overlap)
                failure = interruption.error
            } catch where shouldRetry(error) {
                failure = error
            }
            if result.retriedAfter == nil { result.retriedAfter = describe(failure) }
            if let prefix, bytes.lowerBound + Int64(prefix.data.count) == min(prefix.length, bytes.upperBound) {
                return prefix
            }
            if attempt < 2 { try await Task.sleep(for: .milliseconds(attempt == 0 ? 200 : 600)) }
        }
        throw failure
    }

    private static func merge(_ prefix: MediaRangeTransport.Reply?, _ response: MediaRangeTransport.Reply,
                              overlap: Int) throws -> MediaRangeTransport.Reply {
        guard var prefix else { return response }
        guard prefix.length == response.length, prefix.etag == response.etag, prefix.digest == response.digest,
              prefix.data.suffix(overlap).prefix(response.data.count).elementsEqual(response.data.prefix(overlap)) else {
            throw BufferedPlaybackError.changedFile
        }
        prefix.data.append(response.data.dropFirst(overlap))
        return prefix
    }

    private static func shouldRetry(_ error: Error) -> Bool {
        if let network = error as? URLError {
            return MediaRangeTransport.isTransient(network)
        }
        if case BufferedPlaybackError.http(let status) = error {
            return [502, 503, 504].contains(status)
        }
        return false
    }

    private static func describe(_ error: Error) -> String {
        if case BufferedPlaybackError.http(let status) = error { return "Range request returned HTTP \(status)" }
        if case BufferedPlaybackError.changedFile = error { return "The server returned a different file during playback" }
        if let network = error as? URLError { return "Range request failed (network code \(network.code.rawValue))" }
        return "The server did not return a valid byte range"
    }

    func seek(_ offset: Int64, whence: Int32) -> Int64 {
        guard !lock.withLock({ stopped }) else { return -5 }
        if source.isFileURL, localFile == nil, (try? openLocalFile()) == nil { return -5 }
        if whence & 0x10000 != 0 { return length ?? -1 } // AVSEEK_SIZE
        let base: Int64
        switch whence & ~0x20000 {
        case 0: base = 0
        case 1: base = cursor
        case 2:
            guard let length else { return -1 }
            base = length
        default: return -1
        }
        let (target, overflow) = base.addingReportingOverflow(offset)
        guard !overflow, target >= 0, length.map({ target <= $0 }) ?? true else { return -1 }
        if target < rangeStart || target - rangeStart >= Int64(range.count) {
            lock.withLock {
                if let pendingRead, !pendingRead.bytes.contains(target) {
                    pendingRead.task.cancel()
                    self.pendingRead = nil
                }
            }
        }
        cursor = target
        return target
    }

}

private struct PendingRange {
    let bytes: Range<Int64>
    let reply: RemuxReply
    let completion: DispatchSemaphore
    let task: Task<Void, Never>
}
 
private final class RemuxReply: @unchecked Sendable {
    var value: MediaRangeTransport.Reply?
    var failure: String?
    var retriedAfter: String?
}
#endif
