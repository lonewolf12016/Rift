import Foundation

enum RiftTopShelfStore {
    static let appGroup = "group.lonewolf.rift.topshelf"
    static let limit = 8

    struct Item: Codable, Equatable {
        let id: UUID
        let title: String
        let progress: Double?
    }

    static var directory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)?
            .appending(path: "TopShelf", directoryHint: .isDirectory)
    }

    static func load(from directory: URL) -> [Item] {
        let url = directory.appending(path: "items.json")
        guard let data = try? Data(contentsOf: url),
              let items = try? JSONDecoder().decode([Item].self, from: data) else { return [] }
        return Array(items.prefix(limit))
    }

    static func write(_ items: [Item], to directory: URL) throws -> Bool {
        let url = directory.appending(path: "items.json")
        let previous = load(from: directory)
        guard previous != items else { return false }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(items).write(to: url, options: .atomic)
        for item in previous where !items.contains(where: { $0.id == item.id }) {
            try? FileManager.default.removeItem(at: poster(for: item.id, in: directory))
        }
        return true
    }

    static func poster(for id: UUID, in directory: URL) -> URL {
        directory.appending(path: "\(id.uuidString).jpg")
    }

    static func placeholder(in directory: URL) -> URL {
        directory.appending(path: "placeholder.jpg")
    }

    static func resumeURL(for id: UUID) -> URL {
        URL(string: "rift-topshelf://resume/\(id.uuidString)")!
    }

    static func bookmarkID(for url: URL) -> UUID? {
        guard url.scheme == "rift-topshelf", url.host == "resume",
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil, url.pathComponents.count == 2 else { return nil }
        return UUID(uuidString: url.lastPathComponent)
    }
}
