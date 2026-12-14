# Rift

Rift is a SwiftUI media player for iPhone, iPad, Mac Catalyst and Apple TV. Connect Plex, Jellyfin or Emby, browse several libraries together and play a title from the server you choose. To explore without connecting an account, try the [bundled demo](Rift/DemoServer.swift).

[Set up Rift and troubleshoot errors](Setup_Guide.md) · [Explore playback and codec support](Scripts/HybridPlayback.md)

## Follow a title through Rift

1. The [setup wizard](Rift/SetupWizard.swift) connects to [Plex](Rift/Plex.swift), [Jellyfin](Rift/Jellyfin.swift) or [Emby](Rift/Emby.swift). The [shared server code](Rift/MediaServerAPI.swift) stores connection credentials in Apple Keychain.
2. [Linked libraries](Rift/LinkedLibraries.swift) group libraries by name and media type. The [dashboard](Rift/Dashboard.swift) and [browser](Rift/LibraryBrowser.swift) let you find titles and choose a source.
3. The [player](Rift/Playback.swift) can play directly, [repackage compatible streams locally](Rift/LocalMKVPlayback.swift), use [sample buffers](Rift/SampleBufferPlayback.swift) or request conversion from a server. The playback log in Settings → Diagnostics shows which route was used.
4. Continue Watching tracks progress. Rift can write playback progress and watched status to matching copies on other connected servers. Bear this in mind when testing with real accounts.

## Data and integrations

- Browsing and playback send requests to connected servers. Plex linking and discovery use Plex services. [Device Sync](Rift/DeviceSync.swift) lets you transfer setup to Apple TV.
- [Online trailers](Rift/OnlineTrailers.swift) and [disc metadata](Rift/DiscMetadata.swift) include integrations with TMDB and YouTube. This product uses the TMDB API but is not endorsed or certified by TMDB.
- [Offline downloads](Rift/OfflineDownloads.swift) store media locally. [Diagnostics](Rift/Diagnostics.swift) can include server addresses and media titles. Review logs before sharing and remove credentials, personal details and private URLs.

## Build and try it

Open [Rift.xcodeproj](Rift.xcodeproj) in Xcode with the appropriate platform SDK installed. Choose **Rift** for iOS 18+, iPadOS 18+ or Mac Catalyst, or **RiftTV** for tvOS 18+. For a physical device, configure your own signing team and bundle identifiers for the app and its extensions.

For a simulator build, run either command from the repository root.

```sh
xcodebuild -project Rift.xcodeproj -scheme Rift -destination 'generic/platform=iOS Simulator' build
xcodebuild -project Rift.xcodeproj -scheme RiftTV -destination 'generic/platform=tvOS Simulator' build
```

The first build compiles bundled dependencies. Run the app in Xcode, open the demo library, play a sample and check the playback log. The [widget](RiftWidget) and [Apple TV Top Shelf extension](RiftTopShelf) have separate source directories.

## Third-party components

The build includes pinned sources, patches and licence texts for [FFmpeg](Scripts/FFmpeg) and [libbluray](Scripts/BluRay). See the [build notes](Scripts/HybridPlayback.md) and [provider logo credits](Rift/Media/ProviderLogoCredits.txt). No separate reuse licence has been specified for Rift’s own code or artwork.
