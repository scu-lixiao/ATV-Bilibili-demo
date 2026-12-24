# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

An unofficial, non-commercial tvOS-only Bilibili client. It is a fork of `yichengchen/ATV-Bilibili-demo` with an Apple TV+ style redesign. It is built with UIKit and AVKit as one app target, `BilibiliLive`. The only SwiftUI is the banner at the top of the 关注 page (`Component/Banner/BannerView.swift`), which `FeedCollectionViewController` hosts in a `UIHostingController`. The deployment target is **tvOS 26.0**, and the code calls tvOS 26 APIs such as `UIGlassEffect`. The project uses Swift 5 language mode. UI strings, code comments and commit messages are mostly in Chinese. Commits use a conventional prefix with a Chinese summary, for example `fix: 杜比视界 ...`.

A local, gitignored `.github/copilot-instructions.md` may exist with a longer overview, but some of it is out of date. It claims tvOS 15, format-on-build, and a `WebRequest.req` signing helper. Where it disagrees with this file, trust the code.

## Build

There is **no test target**. To verify a change, build it, then check it by hand in the simulator or on a device. Real HDR and Dolby Vision output needs a physical Apple TV.

```bash
# Debug build for the simulator (fastest compile check)
xcodebuild -project BilibiliLive.xcodeproj -scheme BilibiliLive -configuration Debug \
  -destination 'generic/platform=tvOS Simulator' build -quiet

# Fastlane lanes (run `bundle install` first)
bundle exec fastlane build_simulator     # destination "Apple TV" simulator
bundle exec fastlane build_unsign_ipa    # Release, unsigned → ./BilbiliAtvDemo.ipa
```

- If `xcodebuild` says the active developer directory is CommandLineTools, prefix the command with `DEVELOPER_DIR=<path to Xcode>.app/Contents/Developer`. Xcode may not be in `/Applications`; find it with `mdfind "kMDItemCFBundleIdentifier == 'com.apple.dt.Xcode'"`.
- With `-quiet`, xcodebuild prints spurious `error: the following command failed with exit code 0` lines. Go by the exit status instead.
- The project uses an Xcode file-system synchronized root group. New files under `BilibiliLive/` are picked up automatically, so don't edit `project.pbxproj` to add sources.
- CI (`.github/workflows/build.yml`) runs `fastlane build_unsign_ipa` on pushes to `main` and on every PR. It uses the `macos-26` runner with the newest Xcode 26.x, and it must stay on Xcode 26 or later for the tvOS 26 SDK. Each run uploads the unsigned `BilbiliAtvDemo.ipa` as a workflow artifact. The workflow's `nightly` release step is skipped because this repo is a fork. Everything else in `.github/` is gitignored.
- **Formatting:** the "Swift formate" build phase is commented out, so nothing formats on build, and much of the existing code is unformatted. To format by hand, run from `BuildTools/`: `swift run -c release swiftformat --disable unusedArguments,numberFormatting,redundantReturn,andOperator,anyObjectProtocol,trailingClosures,redundantFileprivate --ranges nospace --swiftversion 5 <paths>`. Pass only the files you touched, or you will reformat the whole repo.

## Architecture

### Startup and navigation
The app uses the UIScene life cycle, which the tvOS 27 SDK requires (without it the app crashes at launch).

- **`AppDelegate`** sets up `Logger`, caps the Kingfisher disk cache, restores cookies (`CookieHandler`) and starts the cast receiver (`BiliBiliUpnpDMR.shared.start()`). Its `window` forwards to the scene's window, and `showLogin`/`showTabBar` forward to `SceneDelegate`.
- **`SceneDelegate`** creates the window, refreshes the TV login token if it expires within 30 hours, and sets the root view controller to `MenusViewController` (from the storyboard) or to `LoginViewController`.

`MenusViewController` is the Apple TV+ style side menu. Its `cellModels` list defines the top-level pages, and `setViewController` swaps the content. Remote buttons are handled centrally in its `pressesEnded`:
- **Menu, with the side menu hidden:** forwarded to the current page.
- **Menu, with the side menu shown:** passed to the system, which exits the app.
- **Play/Pause:** calls `reloadData()` on the topmost view controller that conforms to `BLTabBarContentVCProtocol`.

Handle the Menu button with `pressesBegan`/`pressesEnded`, not with a `UITapGestureRecognizer`. Gesture recognizers were unreliable here and have been removed.

Most list pages subclass `StandardVideoCollectionViewController<T: PlayableData>` and override `request(page:) async throws -> [T]`. The grid is `FeedCollectionViewController`, which works on any `DisplayData`.

### Networking (`BilibiliLive/Request/`)
There are two separate stacks:

- **`WebRequest`** calls web APIs and authenticates with cookies. `request<T>` calls `requestJSON`, which calls `requestData`. Most calls also have an `async` wrapper.
  - `requestData` adds `csrf`/`biliCSRF` to non-GET requests and sets a default `User-Agent`/`Referer` from `Keys`.
  - `requestData` **WBI-signs every GET automatically** (`WebRequest+WbiSign.swift`, via `addWbiSign`). Never pre-sign a URL. Double signing produced broken URLs and the `-352` errors seen on live endpoints.
  - A non-zero `code` in the response envelope becomes `RequestError.statusFail(code:message:)`. The payload is read from the `data` key; override that with `dataObj:`.
  - Codable response models are defined next to their request functions.
- **`ApiRequest`** calls TV-app APIs. It signs with appkey/appsec via `sign(for:)` and uses an `access_key` token. It covers QR login, token refresh and the recommendation feed.

`dm.pb.swift` and `dmView.pb.swift` are generated SwiftProtobuf code for danmaku (bullet comments). Don't edit them by hand.

`String` conforms to `Error` (see `String+Error.swift`), so `throw "message"` is an accepted idiom.

### Player: plugin architecture
`CommonPlayerViewController` wraps `AVPlayerViewController`. It forwards lifecycle events (load, player/item change, start, pause, end, fail, dismiss) to every attached `CommonPlayerPlugin`, and each plugin can add overlay views and menu items. Every protocol method has a default no-op, so plugins implement only the hooks they need. Player features should be written as plugins added with `addPlugin`/`removePlugin`, not written into the view controller.

Plugin cleanup rules:
- Removing a plugin calls `playerWillCleanUp(playerVC:)` and then `playerDidCleanUp(player:)`. Use the first to cancel pending loads and remove the plugin's own overlay views; use the second to remove time observers.
- A time observer can only be removed from the `AVPlayer` it was added to. Clear stored observers after removing them, or the next player change throws.
- Dismissing the player (unless Picture in Picture is running) pauses and releases the `AVPlayer` and removes every plugin.

- **On-demand video:** `VideoPlayerViewController(playInfo:)` owns a `VideoPlayerViewModel`, which is defined in `NewVideoPlayerViewModel.swift`.
  - The view model resolves the `cid` if it is missing, then fetches playurl, and only after that succeeds the player info. Don't make these two requests concurrent again: upstream #229 suspects that it triggers Bilibili's risk control, which returns a `v_voucher` instead of streams. When playback starts from the detail page, the player info that page already loaded (`InitialPlayerInfo`) is reused once if both `aid` and `cid` match. It also reuses the video detail the detail page already loaded (`useInitialVideoDetail`) when the `aid` matches, and otherwise fetches it alongside playurl; the `aid` check keeps play-next from carrying over the previous video's title, SponsorBlock `bvid` and cast duration. Bangumi (anime and other licensed shows) goes through the PGC endpoints, with an optional HK/TW area-unlock retry.
  - `generatePlayerPlugin` then builds the plugin set. It always includes play, danmaku, speed, UPnP, debug and playlist. It adds clips, SponsorBlock and the danmaku mask based on settings and data.
  - "Play next" reloads the data and rebuilds the whole plugin set; `VideoPlayerViewController` calls `removeAllPlugins()` before adding the new set. Clips, SponsorBlock, the mask and the info plugin all depend on the video.
  - When a video ends, `VideoPlayListPlugin` moves to the next item only if 连续播放 (`Settings.continouslyPlay`) is on. When there is no next item, or 连续播放 is off, 循环播放 (`Settings.loopPlay`) starts over; otherwise the player closes.
- **Live streams:** `LivePlayerViewModel` uses `URLPlayPlugin` and `LiveDanMuProvider`. The provider reads live danmaku from a WebSocket feed with a custom binary header and brotli compression.

### DASH to HLS (how video plays)
Bilibili serves DASH, but AVPlayer only plays HLS. `BVideoPlayPlugin` bridges the two. It creates an `AVURLAsset` for `atv://list/play` and sets `BilibiliVideoResourceLoaderDelegate` as its resource loader. The delegate builds the HLS playlists on the fly:

- **Master playlist:** one `EXT-X-STREAM-INF` per video stream per CDN URL, the audio renditions (including Dolby and FLAC when lossless audio is on), the subtitles and an I-frame stream.
- **Media playlists** (`atv://dash/<n>`): byte-range segments built from each stream's `sidx` box. `SidxDownloader` in `BilibiliVideoResourceLoaderDelegate.swift` fetches the box, and `SidxParseUtil` parses it. The playlist uses whichever CDN URL successfully served the sidx, so an unreachable PCDN node falls back to a backup URL.
- **Subtitles** (`atv://subtitle/`): converted to WebVTT and served from a local Swifter HTTP server through a 302 redirect.
- **Multi-CDN acceleration** (`Settings.multiCDNEnabled`, 多 CDN 并发加速, off by default, ported from upstream #222): media playlists point at `http://127.0.0.1:<port>/media/<id>` on the same Swifter server instead of the CDN URL. `MediaRangeDownloader` (an actor, one per DASH stream) splits each byte range across the stream's CDN URLs, hedges slow requests, checks every new CDN against the sidx bytes before splicing its data in, and streams the bytes back in order (`MediaRangeTransport.swift` has the Range parsing). The server listens on loopback only.
  - `BVideoPlayPlugin` snapshots the setting when it creates the player. If an accelerated item fails, or waits for buffer for 20s (a broken proxy makes AVPlayer buffer forever instead of failing), it rebuilds the player once in direct mode at the current position.
  - The Debug overlay shows the downloader stats as a `[cdn] accel …` line. Debug builds also log one `[cdn] proxy range` line per AVPlayer request, with its first-byte delay and Mbps.
  - Response bodies are read in chunks by `MediaRangeFetcher` (a `URLSessionDataDelegate`). Don't iterate `URLSession.AsyncBytes` byte by byte, as upstream does: on an M-series Mac that capped a 3-CDN download at about 30 Mbps, and with it 4K HDR buffered and stalled on the Apple TV. Caller cancellations (AVPlayer dropping a connection) leave the downloader's adaptive concurrency unchanged.

### HDR and Dolby Vision
The `codecs` field in Bilibili's API is too coarse. It cannot tell PQ from HLG, and it omits the Dolby Vision base-layer compatibility ID.

`VideoFormatParser.swift` solves this by parsing the stream's DASH init segment: `hvcC`, the SPS colour info, and `dvcC`/`dvvC`. `HLSVideoFormat.resolve` turns the result into exact `CODECS`, `SUPPLEMENTAL-CODECS` and `VIDEO-RANGE` values.

- Only HDR/DV candidates are probed (`needsProbe`), with a deadline. If probing fails, the format is inferred from the quality number (`qn`) and the codecs.
- The probe downloads are cached, and the media playlists reuse them.
- HDR variants above 30fps are declared as `FRAME-RATE=30`, and their DV level as the 30fps level (`declaredAt30fps`). The Apple TV 4K (1st gen) skips HDR variants declared above 30fps, even after the TV has switched to HDR. Only the playlist declaration changes; the video still plays at its real frame rate.

Switching the TV to HDR (`HDRDisplaySwitcher`):
- **Why it exists.** Bilibili offers only one HDR quality, so every other variant in the playlist is SDR. AVPlayer chooses the dynamic range once, when the `AVPlayerItem` starts, based on the TV's current mode. With the Apple TV set to SDR and Match Dynamic Range on, it starts on an SDR variant. It never moves up to the HDR variant later, even after AVKit switches the TV to HDR.
- **What it does.** `BVideoPlayPlugin` sets `AVDisplayManager.preferredDisplayCriteria` for the first HDR stream, waits for the mode switch to finish (about 3s), and only then creates the item. The criteria's format description is built from the stream's own `hvcC`/`dvcC`/`dvvC` boxes.
- **AVKit's automatic matching.** HDR videos therefore turn off `appliesPreferredDisplayCriteriaAutomatically`. The criteria is reset when the player is dismissed, and when play-next moves on to a video that isn't HDR. SDR videos still use AVKit's automatic matching.
- **Refresh rate.** The criteria's refresh rate is snapped to a standard rate such as 23.976, 59.94 or 60. Bilibili's `frame_rate` is an average (59.995, 62.5, …), and with a non-standard rate tvOS ignores the whole criteria, including the dynamic range.
- **Keep both SDR and HDR variants.** Do not filter streams by `eligibleForHDRPlayback`. It doesn't predict which variant AVPlayer picks: it was already true on the test Apple TV while the TV was still in SDR.

Debugging:
- `DebugPlugin` shows the resolved format on screen.
- These log lines show each step: `playurl accept quality` (what Bilibili offers), `[display]` (whether the TV switched, and how long it took), and `[player] playing variant` / `last variant` (which variant actually played, with dropped frames).
- If no 125/126 stream comes back even with the quality setting at HDR/Dolby Vision and a 大会员 (VIP) login, check `accept quality`. If 125/126 are missing there too, Bilibili has no HDR version of that video, whatever its title says.

### Danmaku (bullet comments)
Providers conform to `DanmuProviderProtocol` and publish `DanmakuTextCellModel`s through Combine. `VideoDanmuProvider` loads protobuf segments lazily, 6 minutes at a time, and handles filtering and duplicate removal. Its state lives on a private serial queue, because playback-time callbacks arrive on a global queue and segment downloads finish in background tasks. Read and write that state only on the queue. Play-next reuses the provider, so results whose `cid` no longer matches are dropped. `DanmuViewPlugin` renders them with a **vendored and modified DanmakuKit** in `BilibiliLive/Vendor/`, not the SPM package.

The anti-occlusion mask keeps danmaku from covering people on screen:
- `BMaskProvider` uses Bilibili's server-side mask data.
- `VMaskProvider` falls back to on-device Vision segmentation.

### Casting (`Module/DLNA/`)
`BiliBiliUpnpDMR` implements Bilibili's "云视听小电视" cast target (TV casting from the phone app). It combines SSDP discovery, DLNA description XMLs served over HTTP, and the proprietary NVA socket protocol. The player reports video switches to it (`sendVideoSwitch`), and `BUpnpPlugin` reports playback state.

Its HTTP server on port 9958 is open to the whole LAN with no authentication, because the phone app has to reach it. Don't add routes that expose user data there. The `/debug/log` route, which serves the app log, is registered only in Debug builds.

### Settings
Settings are static properties on the `Settings` enum in `Component/Settings.swift`, declared with `@UserDefault` or `@UserDefaultCodable("Settings.xxx", defaultValue:)`. Settings that other code must observe live on `Defaults.shared` and use the `@Published(key:)` extension, which also saves to UserDefaults.

Existing keys are persisted on users' devices, so keep them unchanged, typos included (for example, `Settings.direatlyEnterVideo`).

### Other conventions
- Log with `Logger.debug`, `.info` or `.warn`. These wrap CocoaLumberjack and also write to a file. There is no `Logger.error`.
- Use SnapKit for layout and Kingfisher for images. Glass styling helpers are in `Extensions/UIView+LiquidGlass.swift` and `GlassNavigationHelper.swift`.
- `doc/` is gitignored and holds local write-ups of past fixes: Dolby Vision, the Menu button, the WBI signature and the UHD debug overlay. Read them if they exist, but don't expect them in a fresh clone.
