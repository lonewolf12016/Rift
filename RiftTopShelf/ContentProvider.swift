import TVServices

final class ContentProvider: TVTopShelfContentProvider {
    override func loadTopShelfContent() async -> (any TVTopShelfContent)? {
        guard let directory = RiftTopShelfStore.directory else { return nil }
        let items = RiftTopShelfStore.load(from: directory).map { saved in
            let item = TVTopShelfSectionedItem(identifier: saved.id.uuidString)
            item.title = saved.title
            item.imageShape = .poster
            if let progress = saved.progress, progress.isFinite {
                item.playbackProgress = min(max(progress, 0), 1)
            }
            let poster = RiftTopShelfStore.poster(for: saved.id, in: directory)
            let artwork = FileManager.default.fileExists(atPath: poster.path())
                ? poster : RiftTopShelfStore.placeholder(in: directory)
            if FileManager.default.fileExists(atPath: artwork.path()) {
                item.setImageURL(artwork, for: .screenScale1x)
            }
            let action = TVTopShelfAction(url: RiftTopShelfStore.resumeURL(for: saved.id))
            item.displayAction = action
            item.playAction = action
            return item
        }
        guard !items.isEmpty else { return nil }
        let section = TVTopShelfItemCollection(items: items)
        section.title = "Continue Watching"
        return TVTopShelfSectionedContent(sections: [section])
    }
}
