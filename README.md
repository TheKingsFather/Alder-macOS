# Alder 1.4.1 for macOS

An unofficial native macOS port of Alder 1.4. It uses SwiftUI, AppKit, and the upstream House Lights artwork, fonts, and colors. The universal build supports Intel and Apple silicon on macOS 13 or later.

## Open Alder

Download the universal app from [GitHub Releases](https://github.com/TheKingsFather/Alder-macOS/releases), or build it locally with the instructions below. The app starts with a local Guest profile and browses Cinemeta movies and shows. To get your usual sources and library, open the profile menu in the upper-left, select **Connect Stremio**, and approve the link in your browser or on your phone. You can also install a Stremio-compatible manifest under **Settings → Add-ons**.

Select **Live** beside Movies to browse and play channels from compatible Stremio add-ons. Sports catalogs appear here too. Choose **See All** to browse an entire catalog and **Load More** for its next page when the add-on supports pagination.

Use HTTPS URLs for remote add-ons and streams. HTTP URLs are supported for services running on the same Mac, including Stremio’s local streaming service.

Hover over a movie, show, or live channel card or select it with the arrow keys to open a wide preview. Click the card or press Return to open its title page. **Play** selects a source, and the Sources button opens the full list. Use **⌘O** to open a local video, **⌘,** for Settings, and **⌘R** to refresh catalogs. In the player, Space toggles playback, and the left and right arrows seek ten seconds.

## Playback

- Use the built-in player for direct streams, compatible debrid links, HLS, and local files. Installing VLC 3 adds its embedded engine for MKV and other formats, external subtitles, and subtitle timing controls. Without VLC, the player uses AVFoundation.
- Select IINA or VLC under **Settings → Streams → Video player** to open streams in a separate player. Alder can pass a starting position and an add-on subtitle URL. Alder tracks playback progress with its built-in player.
- Enable **P2P sources** in Streams and run the Stremio desktop app on the same Mac. Alder uses its local streaming service on port 11470 for torrent playback.
- Watch progress and list changes are saved locally first. A linked account sends pending changes to Stremio when it can connect. Account credentials and profile PINs are stored in macOS Keychain.

## Discover and localized metadata

Discover uses your installed add-on catalogs by default. Enter a TMDB API read access token in **Settings → Language** to enable regional streaming-service filters and localized title details. Streaming availability data comes from JustWatch through TMDB.

## Build

Run **./scripts/build-app.sh** from this directory with Apple’s Command Line Tools installed. The script builds both architectures and signs **dist/Alder.app** for local use with the hardened runtime. Alder verifies the publisher and bundle signatures of installed VLC and IINA before using them. The build has a library validation exception for embedded VLC. Distribution through Gatekeeper requires Developer ID signing and notarization.

## Upstream and platform differences

The supplied APK matches the official Alder 1.4 release at commit 112e1fa9f9d282b1ba62939dcda9c4c51fade58c. The native port covers the primary browsing, profile, library, source selection, and playback workflows. Android TV launcher integration, remote voice search, APK updates, Android crash reporting, TV audio passthrough, and frame rate switching are outside the Mac implementation. Playback behavior can vary by add-on, codec, and TV setting.

Alder and the upstream artwork are distributed under GNU GPL v3. See [LICENSE](LICENSE) and the font notices in [Resources](Resources). The project is unaffiliated with Stremio. The optional VLC and Stremio components are loaded from their own installed apps.

- [Alder 1.4 upstream source](https://github.com/aradhyas8/Alder/tree/v1.4)
- [Alder 1.4 upstream release](https://github.com/aradhyas8/Alder/releases/tag/v1.4)
- [Stremio add-on protocol](https://github.com/Stremio/stremio-addon-sdk/blob/master/docs/protocol.md)
