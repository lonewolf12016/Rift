# Hybrid playback

Rift uses Apple's player for the video and audio. In Automatic quality, Rift can copy H.264 video and AAC, AC-3, or E-AC-3 audio from eligible MKV files into fragmented MP4. The route reads the original through HTTP byte ranges and serves the resulting HLS playlist on loopback. Play Original uses the original file directly.

Rift keeps compatible video intact when decoding DTS, Dolby TrueHD, Opus, and Vorbis. The sample-buffer path sends multichannel PCM to Apple's renderer. The repackager sends multichannel FLAC in fragmented MP4. Rift rejects a decoded track with a different declared channel count. Output to a TV or receiver still depends on the device's audio route. The playback log records the decoded channel count. These routes handle channel-based audio without DTS:X or Dolby Atmos object metadata.

The hybrid player also copies FLAC from eligible MKV files and can repackage compatible tracks from recorded TS/M2TS files. Rift offers AV1 Direct Play in MP4-family files and can repackage eligible AV1 MKV files when VideoToolbox reports hardware decoding. Devices without that capability use the server fallback when available.

Rift displays external SRT and embedded SubRip, PGS, and VobSub in its playback overlay. The overlay follows the source file's timeline during pauses and seeks. Embedded tracks use the local repackager in Automatic quality. External bitmap subtitles and other unsupported subtitle formats continue through the server route when available.

AVI files with MPEG-4 Part 2 video, including DivX and XviD, and Microsoft MPEG-4 v3 video can use the same on-device route. Rift decodes the original video and uses Apple VideoToolbox to encode H.264 at the original resolution. MP3 audio is decoded locally and packaged as FLAC. Supported AAC and Dolby Digital tracks can be copied.

## Playback without a local HTTP server

With playback quality set to **Automatic**, Rift uses sample-buffer playback for eligible HEVC files in MKV or MP4-family containers with DTS or Dolby TrueHD and subtitles off. It passes the original compressed video and decoded multichannel PCM to Apple renderers on a shared clock. Seeking reopens the original file before the target keyframe. These seeks keep the same server session. Look for **Sample-buffer playback** in **Settings → Diagnostics → Playback Log**.

Rift falls back to the existing repackager if sample-buffer playback stalls or fails. Streams outside this route, such as embedded subtitles and legacy AVI, can still use the loopback repackager. Selecting **Use AirPlay** hands playback back to AVPlayer at the current position. On Apple TV, the sample-buffer player supplies the video's format and frame rate to Match Content when enabled.

## Build

Debug and Release builds include hybrid playback by default. Open `Rift.xcodeproj` and select the `Rift` scheme for iPhone, iPad, or Mac Catalyst, or `RiftTV` for Apple TV. From the project root, the equivalent simulator builds are

```sh
xcodebuild -scheme Rift -destination 'generic/platform=iOS Simulator' build
xcodebuild -scheme RiftTV -destination 'generic/platform=tvOS Simulator' build
```

### Blu-ray ISO playback

Open **Settings → Servers → Set Up NAS or Storage**. Select a device advertising WebDAV over Bonjour, or choose **Add Manually** to enter a WebDAV folder or a direct HTTP(S) video link. NAS sign-in uses HTTPS and HTTP Basic authentication. Authenticated video playback and ISO streaming require byte-range support.

Choose **Use This Folder** to save a WebDAV folder. On iPhone, iPad, and Mac Catalyst, **Choose Folder from Files** can also save a local or File Provider folder, and **Open from Files** can open a single video. Rift lists MP4, M4V, MOV, and supported Blu-ray ISO files from the saved folder and its subfolders in **Personal Files** at the bottom of Home.

Open an ISO in **Personal Files** to see **Play Main Feature** and **Disc Explorer**. Rift reads the disc’s own title and artwork when included. **Find Match** uses a TMDB API read access token to find artwork, descriptions, and cast for the movie or show. Rift remembers the match and any playlist names you edit in Disc Explorer.

Rift selects the main playlist and sends its H.264 or HEVC video to the on-device player without re-encoding it. Multi-clip playlists play on a continuous timeline when the video and selected audio stay compatible across the clips. Rift prefers the configured audio language when the disc supplies it.

Open **Disc Titles and Chapters** from the player to choose another playlist or jump to a chapter. Compatible HDMV discs also offer **Open Original Disc Menu** to navigate their Top Menu. HDMV playback returns to Rift after you select a title. In-film pop-up menus, Java menus, encrypted images, and disc subtitle selection remain outside this route.

The build pins libbluray and its bundled UDF reader in `Scripts/BluRay`. Rift builds them without Java menu execution, optical-drive mounting, or external plugin loading. Both app bundles include the libbluray licence. Review the LGPL corresponding source and relinking obligations alongside FFmpeg before public distribution.

Xcode builds FFmpeg from the pinned source archive in `Scripts/FFmpeg` for the selected SDK and architectures. It reuses the derived libraries on subsequent builds until the source, build scripts, or target settings change. The dependency builds offline. Mac Catalyst grants the sandboxed app incoming network access for the HLS listener, which binds to `127.0.0.1`.

The hybrid player keeps a rolling window of temporary segments and removes expired files during playback. A seek outside that window or a later resume reopens the original file at a preceding keyframe. Playback and server progress are reported in the original file’s timeline. If the server cannot supply the necessary byte ranges or the original cannot be repackaged, Rift uses its existing fallback when available. The cache is removed when the player closes.

On the test device, open **Settings → Diagnostics → Playback Log** after playback. On iPhone and iPad, **Share Log** exports the text. On Apple TV, use the in-app log or filter the connected device’s console for the **Playback** category. Each attempt records the source formats, selected audio, route, output dimensions, seeks and fallbacks. The log also shows output codecs when AVPlayer exposes them. For server routes, confirm copy or encode decisions in the server’s own session details.

`build-remux-library.sh` records the exact FFmpeg build configuration. It uses the system VideoToolbox H.264 encoder for AVI and includes no external codec libraries. The Mac Catalyst build applies `FFmpeg/maccatalyst-videotoolbox.patch` to skip a pixel-buffer option unavailable on that target. Both apps include the FFmpeg LGPL 2.1 licence text. Before public distribution, review the codec distribution rights and complete the FFmpeg notices, corresponding source distribution, and relinking arrangements for the chosen distribution. [FFmpeg licence and compliance notes](https://www.ffmpeg.org/legal.html)
