import Foundation

enum ContinueWatchingSnapshot {
    static let kind = "RiftContinueWatching"
    static let limit = 3

    struct Item: Codable, Equatable, Identifiable {
        let id: UUID
        let title: String
        let inProgress: Bool
        let progress: Double?
        var poster: Data?

        var resumeURL: URL {
            URL(string: "rift-widget://resume/\(id.uuidString)")!
        }
    }

    static let openURL = URL(string: "rift-widget://home")!

    static func bookmarkID(for url: URL) -> UUID? {
        guard url.scheme == openURL.scheme, url.host == "resume",
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil, url.pathComponents.count == 2 else { return nil }
        return UUID(uuidString: url.lastPathComponent)
    }

    private static var file: URL? {
        guard let group = Bundle.main.object(forInfoDictionaryKey: "RiftWidgetAppGroup") as? String else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?
            .appending(path: "RiftContinueWatching.json")
    }

    static func load() -> [Item] {
        guard let file, let data = try? Data(contentsOf: file),
              let items = try? JSONDecoder().decode([Item].self, from: data) else { return [] }
        return Array(items.prefix(limit))
    }

    @discardableResult
    static func write(_ items: [Item]) throws -> Bool {
        let items = Array(items.prefix(limit))
        guard let file, items != load() else { return false }
        if items.isEmpty {
            try FileManager.default.removeItem(at: file)
        } else {
            try JSONEncoder().encode(items).write(to: file, options: .atomic)
        }
        return true
    }
}
