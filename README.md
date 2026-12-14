<p align="center">
  <img src="Rift/Assets.xcassets/AppIcon.appiconset/Rift.png" width="104" height="104" alt="Rift app icon">
</p>
<h1 align="center">Rift</h1>
<p align="center">
  <strong>Browse Plex, Jellyfin and Emby together on iPhone, iPad, Mac and Apple TV.</strong>
</p>
<p align="center">
  <strong><a href="https://testflight.apple.com/join/vV9sNyu9">Join the Rift beta on TestFlight</a></strong> ·
  <a href="#try-the-demo">Try the demo</a> ·
  <a href="Setup_Guide.md">Setup and diagnostics</a> ·
  <a href="#how-playback-works">Playback</a> ·
  <a href="#build-and-try-it">Build from source</a>
</p>

![Rift Home on Apple TV with Night Transit featured above the Continue Watching shelf](docs/screenshots/apple-tv-home.png)

Rift is a native SwiftUI media player. Search your connected libraries once, see which servers have a film or episode, then choose a copy to play. Your media stays on the servers you already use unless you choose to download a copy.

## Try the demo

You can explore Rift without a media server or a personal account. The screenshots on this page use the [bundled demo library](Rift/DemoServer.swift).

1. In **Connect Your Servers**, choose **Jellyfin** or **Emby**. Keep the demo address and use the sign-in details shown in Rift.
2. Open **Continue Watching** and resume *The Signal Run*, or search for *The Last Latitude* and open its details.
3. To see how two servers work together, connect both demo providers. In **Settings → Joined Libraries**, join **Rift Demo Series** and **Rift Demo Shows**.

| Search across libraries | Check availability and resume | Play on iPhone |
| :---: | :---: | :---: |
| ![Search results in Rift Demo Movies](docs/screenshots/iphone-search.png) | ![The Last Latitude with resume, watchlist and download controls](docs/screenshots/iphone-details.png) | ![The Last Latitude playing with the timeline and skip controls visible](docs/screenshots/iphone-playback.png) |

To connect your own library, choose **Use My Server** for Jellyfin or Emby, or **Link Plex** to pair with a code. The [setup guide](Setup_Guide.md) covers custom server paths, choosing libraries and copying a setup to Apple TV.

## One library, several servers

**Joined libraries** bring together libraries with the same name and media type. For example, a Plex library called *Movies* and a Jellyfin library called *Movies* appear together. *Movies 4K* stays separate unless you join it manually.

**Matching titles** is a separate step. Rift compares catalogue IDs, titles and years. For episodes it also checks the series, season and episode number. Conflicting IDs from the same catalogue rule out a match. For films, different edition labels or a runtime difference of more than two minutes can keep copies separate. See the [matching rules](Rift/LinkedLibraries.swift).

**Continue Watching** brings in progress from connected accounts. If you pause a film on one server, Rift can write the position and watched status to matching copies on other servers. Use **Choose Server** to resume from another available copy. This can change watch history on those accounts.

**Watchlist** saves a film or series for later. Use **Refresh Availability** to check which connected libraries currently have it. If you need to watch without a connection, use **Download** on a supported title and wait for it to finish before going offline.

## How playback works

With quality set to **Automatic**, Rift considers the file, selected tracks and device capabilities. Two files with the same extension can take different routes.

| Playback route | What happens |
| --- | --- |
| Direct Play | Apple's player reads a compatible stream from the server. |
| Local repackaging | Rift can copy compatible video from a container such as MKV into a format Apple's player can read. A temporary stream is served on the device’s loopback interface. |
| Sample buffers | For eligible HEVC video with DTS or Dolby TrueHD audio and subtitles off, Rift can keep the compressed video and decode the audio locally. |
| Server conversion | If the device cannot play the selected combination, Rift can ask the server to convert it. A fixed quality setting requests conversion at the selected limit. |

To see which route a title used, open **Settings → Diagnostics → Playback Log** after playing it. For example, if enabling subtitles changes playback, compare the two attempts in the log. The [playback guide](Scripts/HybridPlayback.md) covers subtitle formats, audio channels, AirPlay and fallback behaviour.

### Personal files and discs

In **Personal Files**, open a supported, unencrypted Blu-ray ISO to play the main feature or explore titles and chapters. Compatible HDMV discs can also expose their original top menu. Encrypted images and Java menus are unsupported. [Disc Explorer source](Rift/BlurayPlayback.swift)

## What data goes where

- **Sign-in and browsing.** Rift stores connection credentials in Apple Keychain. Plex linking and server discovery contact Plex services. Library searches, artwork requests, playback and progress updates communicate with the relevant providers and servers.
- **Apple TV setup.** When you approve a [Device Sync](Rift/DeviceSync.swift) transfer, the receiving Apple TV gets connection credentials as well as library choices and server preferences. Only approve a device you trust.
- **On the device.** Downloads use local storage. Diagnostic entries can contain server addresses and media titles. Before sharing a log or screenshot, remove personal details, private URLs, tokens and link codes.
- **Optional online features.** Trailer and disc lookups can contact TMDB. Online trailer playback can load YouTube. This product uses the TMDB API but is not endorsed or certified by TMDB.

## Explore the source

| To understand… | Start here |
| --- | --- |
| How Rift signs in and requests media | [Setup wizard](Rift/SetupWizard.swift), [shared server API](Rift/MediaServerAPI.swift), [Plex](Rift/Plex.swift), [Jellyfin](Rift/Jellyfin.swift), [Emby](Rift/Emby.swift) |
| How libraries become shelves and search results | [App and catalogue](Rift/RiftApp.swift), [dashboard](Rift/Dashboard.swift), [browser](Rift/LibraryBrowser.swift), [watchlist](Rift/Watchlist.swift) |
| How the player handles files and tracks | [Player](Rift/Playback.swift), [repackaging](Rift/LocalMKVPlayback.swift), [sample buffers](Rift/SampleBufferPlayback.swift), [subtitles](Rift/PlaybackSubtitles.swift) |
| How Rift handles downloads and troubleshooting | [Offline downloads](Rift/OfflineDownloads.swift), [diagnostics](Rift/Diagnostics.swift), [server errors](Rift/MediaServerDiagnostics.swift) |
| How optional lookups work | [Online trailers](Rift/OnlineTrailers.swift), [disc metadata](Rift/DiscMetadata.swift) |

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
