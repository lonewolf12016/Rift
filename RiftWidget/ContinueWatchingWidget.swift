import SwiftUI
import WidgetKit

@main
struct ContinueWatchingWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: ContinueWatchingSnapshot.kind, provider: ContinueWatchingTimeline()) { entry in
            ContinueWatchingWidgetView(entry: entry)
        }
        .configurationDisplayName("Continue Watching")
        .description("Resume a movie or episode in Rift.")
        .supportedFamilies([.systemSmall, .systemMedium])
        .contentMarginsDisabled()
    }
}

private struct ContinueWatchingEntry: TimelineEntry {
    var date = Date()
    let items: [ContinueWatchingSnapshot.Item]
}

private struct ContinueWatchingTimeline: TimelineProvider {
    func placeholder(in context: Context) -> ContinueWatchingEntry {
        ContinueWatchingEntry(items: [
            .init(id: UUID(), title: "Episode title", inProgress: true, progress: 0.35)
        ])
    }

    func getSnapshot(in context: Context, completion: @escaping (ContinueWatchingEntry) -> Void) {
        completion(context.isPreview ? placeholder(in: context) : currentEntry())
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ContinueWatchingEntry>) -> Void) {
        completion(Timeline(entries: [currentEntry()], policy: .never))
    }

    private func currentEntry() -> ContinueWatchingEntry {
        ContinueWatchingEntry(items: ContinueWatchingSnapshot.load())
    }
}

private struct ContinueWatchingWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ContinueWatchingEntry

    var body: some View {
        Group {
            if let first = entry.items.first {
                if family == .systemSmall {
                    WatchTile(item: first, expanded: true)
                        .widgetURL(first.resumeURL)
                } else {
                    HStack(spacing: 8) {
                        ForEach(entry.items) { item in
                            Link(destination: item.resumeURL) {
                                WatchTile(item: item, expanded: false)
                            }
                        }
                    }
                    .padding(8)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Continue Watching", systemImage: "play.rectangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                    Spacer(minLength: 8)
                    Text("Open Rift")
                        .font(.headline)
                    Text("Start a movie or episode to see it here.")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.75))
                }
                .padding(13)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .widgetURL(ContinueWatchingSnapshot.openURL)
            }
        }
        .foregroundStyle(.white)
        .containerBackground(for: .widget) {
            LinearGradient(colors: [Color(red: 0.20, green: 0.15, blue: 0.32), .black],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }
}

private struct WatchTile: View {
    let item: ContinueWatchingSnapshot.Item
    let expanded: Bool

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottomLeading) {
                poster
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .clipped()
                LinearGradient(stops: [.init(color: .clear, location: 0.28),
                                       .init(color: .black.opacity(0.96), location: 1)],
                               startPoint: .top, endPoint: .bottom)
                VStack(alignment: .leading, spacing: 4) {
                    if expanded {
                        Label("Continue Watching", systemImage: "play.rectangle.fill")
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                    }
                    Text(item.title)
                        .font(expanded ? .subheadline.weight(.semibold) : .caption.weight(.semibold))
                        .lineLimit(2)
                    if item.inProgress, let progress = item.progress {
                        ProgressView(value: progress)
                            .tint(Color(red: 0.82, green: 0.70, blue: 1))
                    } else {
                        if item.inProgress {
                            Text("Resume").font(.caption2)
                        } else {
                            Text("Up Next").font(.caption2)
                        }
                    }
                }
                .padding(expanded ? 12 : 8)
            }
            .clipShape(.rect(cornerRadius: expanded ? 0 : 12))
        }
        .accessibilityElement(children: .combine)
        .privacySensitive()
    }

    @ViewBuilder private var poster: some View {
        if let data = item.poster, let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .accessibilityHidden(true)
        } else {
            LinearGradient(colors: [Color(red: 0.34, green: 0.24, blue: 0.55), .black],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .overlay(alignment: .top) {
                    Image(systemName: "play.rectangle")
                        .font(.system(size: expanded ? 39 : 26, weight: .light))
                        .padding(.top, 21)
                        .foregroundStyle(.white.opacity(0.7))
                        .accessibilityHidden(true)
                }
        }
    }
}
