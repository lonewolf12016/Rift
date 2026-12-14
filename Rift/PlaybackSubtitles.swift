import CoreGraphics
import Foundation
import SwiftUI

enum LocalSubtitle: Sendable, Equatable {
    enum Format: Int32, Sendable {
        case srt = 1, pgs, vobSub

        init?(_ codec: String?) {
            switch codec?.lowercased() {
            case "srt", "subrip": self = .srt
            case "pgs", "hdmv_pgs_subtitle": self = .pgs
            case "dvdsub", "dvd_subtitle", "vobsub": self = .vobSub
            default: return nil
            }
        }
    }

    case embedded(index: Int32, format: Format)
    case externalSRT(URL)

    static func selected(in tracks: [PlaybackTrack], preferences: PlaybackPreferences) -> Self? {
        guard case .track(let id) = preferences.subtitles, preferences.quality.limits == nil,
              let track = tracks.first(where: { $0.kind == .subtitles && $0.id == id }),
              let format = Format(track.codec) else { return nil }
        if track.isExternal {
            guard format == .srt, let url = track.externalSubtitleURL else { return nil }
            return .externalSRT(url)
        }
        guard LocalMKVPlayback.available, preferences.quality == .automatic,
              let index = track.streamIndex.flatMap(Int32.init(exactly:)), index >= 0 else { return nil }
        return .embedded(index: index, format: format)
    }

    var requiresRemux: Bool {
        if case .embedded = self { return true }
        return false
    }

    static func download(_ url: URL) async throws -> [SubtitleCue] {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config, delegate: SameOriginRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (bytes, response) = try await session.bytes(from: url)
        let limit = 4 * 1024 * 1024
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              response.expectedContentLength <= limit else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        guard let text = String(data: data, encoding: .utf8) ??
                (data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff])
                 ? String(data: data, encoding: .utf16) : String(data: data, encoding: .windowsCP1252)) else {
            throw URLError(.cannotDecodeContentData)
        }
        let cues = SubtitleCue.parseSRT(text)
        guard !cues.isEmpty else { throw URLError(.cannotDecodeContentData) }
        return cues
    }
}

struct SubtitleCue: Identifiable, Sendable {
    struct Bitmap: Sendable {
        let image: CGImage
        let frame: CGRect
    }

    enum Content: Sendable {
        case text(String), bitmap(Bitmap), clear
    }

    let id = UUID()
    let start: Double
    let end: Double
    let content: Content

    static func plainText(_ value: String) -> String {
        value.replacingOccurrences(of: #"(?i)<\/?(?:b|i|u|s|font)(?:\s+[^>]+)?>|\{\\an[1-9]\}"#,
                                   with: "", options: .regularExpression)
    }

    static func parseSRT(_ value: String) -> [Self] {
        let lines = value.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        var cues: [Self] = []
        var line = 0
        while line < lines.count {
            let times = lines[line].components(separatedBy: "-->")
            line += 1
            guard times.count == 2, let start = timestamp(times[0]), let end = timestamp(times[1]), end > start else { continue }
            var text: [String] = []
            while line < lines.count, !lines[line].trimmingCharacters(in: .whitespaces).isEmpty {
                text.append(lines[line])
                line += 1
            }
            if !text.isEmpty {
                cues.append(Self(start: start, end: end, content: .text(plainText(text.joined(separator: "\n")))))
            }
        }
        return cues.sorted { $0.start < $1.start }
    }

    private static func timestamp(_ value: String) -> Double? {
        guard let time = value.split(whereSeparator: \.isWhitespace).first else { return nil }
        let parts = time.split(separator: ":")
        guard parts.count == 3, let hours = Int(parts[0]), hours >= 0,
              let minutes = Int(parts[1]), (0..<60).contains(minutes),
              let seconds = Double(parts[2].replacingOccurrences(of: ",", with: ".")), (0..<60).contains(seconds) else { return nil }
        return Double(hours) * 3600 + Double(minutes) * 60 + seconds
    }

    static func visible(in cues: [Self], at seconds: Double) -> [Self] {
        guard let last = cues.last(where: { $0.start <= seconds }) else { return [] }
        switch last.content {
        case .clear: return []
        case .bitmap: return seconds < last.end ? [last] : []
        case .text: return cues.filter { $0.start <= seconds && seconds < $0.end }
        }
    }
}

struct LocalSubtitleOverlay: View {
    let cues: [SubtitleCue]
    let videoSize: CGSize

    var body: some View {
        if !cues.isEmpty {
            GeometryReader { geometry in
                let scale = videoSize.width > 0 && videoSize.height > 0
                    ? min(geometry.size.width / videoSize.width, geometry.size.height / videoSize.height) : 0
                let size = scale > 0 ? CGSize(width: videoSize.width * scale, height: videoSize.height * scale) : geometry.size
                ZStack(alignment: .topLeading) {
                    VStack(spacing: 4) {
                        ForEach(cues) { cue in
                            if case .text(let text) = cue.content {
                                Text(text).font(.system(size: max(15, min(46, size.height * 0.045)), weight: .semibold))
                                    .multilineTextAlignment(.center).foregroundStyle(.white)
                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                    .background(.black.opacity(0.78), in: .rect(cornerRadius: 4))
                            }
                        }
                    }
                    .padding(.horizontal, size.width * 0.08)
                    .padding(.bottom, size.height * 0.11)
                    .frame(width: size.width, height: size.height, alignment: .bottom)
                    ForEach(cues) { cue in
                        if case .bitmap(let bitmap) = cue.content {
                            Image(decorative: bitmap.image, scale: 1).resizable()
                                .frame(width: bitmap.frame.width * size.width, height: bitmap.frame.height * size.height)
                                .offset(x: bitmap.frame.minX * size.width, y: bitmap.frame.minY * size.height)
                        }
                    }
                }
                .frame(width: size.width, height: size.height)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .allowsHitTesting(false)
        }
    }
}
