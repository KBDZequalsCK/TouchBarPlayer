# TouchBarPlayer

**Control web video from the Touch Bar on macOS.**

TouchBarPlayer puts previous/next episode, skip back/forward 10 seconds, play/pause and playback speed on the Touch Bar, and adds a menu bar panel with artwork, title and a draggable progress bar.

[简体中文](README.zh-CN.md)

![Platform](https://img.shields.io/badge/platform-macOS%2011%2B-lightgrey)
![Language](https://img.shields.io/badge/language-Objective--C-blue)
![License](https://img.shields.io/badge/license-MIT-green)

## Why this exists

When a browser plays web video in a normal window, macOS only puts a play/pause button on the Touch Bar. The system scrubber appears only in native fullscreen (AVKit). TouchBarPlayer builds a persistent system-modal Touch Bar of its own, so windowed video gets a full transport bar.

Playback speed, episode switching and artwork fallback are done by evaluating JavaScript in the browser through Apple events. Safari, Chrome and Edge are fully supported; other Chromium browsers that expose the same AppleScript bridge use the same path. Page control follows the application that owns the system Now Playing session.

## Features

### Touch Bar

```
[ ◀◀ ]   [ −10s ]   [ ▶/❚❚ ]   [ +10s ]   [ ▶▶ ]        [ 1.0x ]
```

- Previous episode / next episode
- Skip back 10 seconds / skip forward 10 seconds
- Play / pause (the icon flips immediately, without waiting for the system)
- Speed cycle: `1 → 1.25 → 1.5 → 2 → 0.5 → 0.75 → 1`; the button shows the current rate and follows changes made inside the page within about 2 seconds
- Live streams keep the control bar even without a duration; seek buttons are disabled
- Non-browser media (Music, Podcasts, …) disables speed and episode buttons so background browsers are never controlled by accident
- Controls are centred as a group, with the speed button on the right
- Every control has a VoiceOver label
- Optional Control Strip icon: while **Show Control Bar on Touch Bar** is checked, the icon stays in the Control Strip. Tap it to bring back the full bar. The close box on the bar only minimizes it; it does not turn the main switch off. Unchecking the menu item removes both the bar and the icon. A manual minimize lasts only until the current video ends

### Menu bar panel

- Left-click the menu bar icon to toggle the media panel; click elsewhere and it closes. Left-clicking never changes the Touch Bar state
- Right-click for the menu: **Show Control Bar on Touch Bar**, **Only When Browser Is Frontmost**, **Auto-Sync Speed from Page**, **Playback Speed**, **Page Control Setup…**, **Open Log**, **About**, **Quit**
- **Show Control Bar on Touch Bar** is the master switch and is remembered across launches
- **Playback Speed** lets you jump directly to 0.5x–2.5x instead of cycling
- Panel contents: artwork, title, draggable progress bar, elapsed/total time, five transport buttons and a speed button. Media without a duration shows `LIVE`
- Click the artwork to jump to the tab that owns the Now Playing session. The app first matches the tab title, then reads each tab's `mediaSession` title, then falls back to the most likely video (playing first, then started-but-paused). If nothing matches, it only brings the browser to the front. Repeated clicks cancel queued scans, so only the latest request runs
- The panel and the Touch Bar share the same handlers, so any action is reflected in both places

### Data sources

- Playback state, duration, position and artwork come from the macOS private framework `MediaRemote`, driven by its Now Playing change notifications
- Speed, previous/next episode and artwork fallback are executed as JavaScript in the target browser through Apple events
- Same-origin iframes are searched recursively, so players embedded in iframes work too

Verified sites: Bilibili, Vidhub and Douyin. Other sites that use a standard `<video>` element generally work.

## Requirements

- macOS 11 or later. The current build has been tested on macOS 13.7.8 (Intel Mac); a MacBook Pro with a Touch Bar is required for the bar itself. The 14-inch and 16-inch MacBook Pro models do not have a Touch Bar
- Universal binary: runs natively on Intel and Apple silicon (including the 13-inch M1/M2 MacBook Pro with Touch Bar)
- Browser support:
  - **Full page control** (speed, episodes, artwork fallback): Safari, Chrome, Edge
  - **Same Chromium channel** (not individually verified): Brave, Vivaldi, Chromium, Arc
  - **System media commands only** (play/pause, skip, seek): Firefox, Opera and other browsers without an AppleScript JavaScript bridge

Page control follows the browser that owns the system Now Playing session. If the current media belongs to a non-browser app, page control stays disabled instead of touching a background browser. It only falls back to the frontmost browser when the source cannot be determined.

## Install

### Prebuilt app

1. Download the latest universal build from [Releases](https://github.com/KBDZequalsCK/TouchBarPlayer/releases/latest).
2. Move `TouchBarPlayer.app` to `/Applications` (or anywhere you like).
3. The app is ad-hoc signed and not notarized. On first launch, right-click the app and choose **Open**, or allow it in System Settings → Privacy & Security.

Then grant the two permissions below.

### Browser permission: JavaScript from Apple Events

This is required for speed, episode switching and artwork fallback. It is a per-browser setting; each browser only needs it once.

- **Safari**: Safari → Settings → Advanced → check **Show features for web developers**. Then in the menu bar choose **Develop → Allow JavaScript from Apple Events**
- **Chrome / Edge**: menu bar **View → Developer → Allow JavaScript from Apple Events**
- **Other Chromium browsers**: the path is similar under **Developer → Allow JavaScript from Apple Events**

### Automation permission

The first time you tap the speed or episode button, macOS asks whether TouchBarPlayer may control the browser. Click **Allow**. You can review it later in System Settings → Privacy & Security → Automation.

The **Page Control Setup…** item in the right-click menu shows the steps for the browser currently in use. If a permission is missing, tapping speed or episodes also shows a corresponding alert. If the browser has no AppleScript JavaScript bridge, the app keeps system media commands available and stops trying page control for that browser.

### Launch at login

System Settings → General → Login Items → add `TouchBarPlayer.app`.

> If you move the app after adding it, remove and re-add the login item; the old path is no longer valid.

## Build from source

```bash
git clone https://github.com/KBDZequalsCK/TouchBarPlayer.git
cd TouchBarPlayer
./build.sh            # compile + sign
./build.sh --restart  # compile, sign and relaunch
```

The build produces a universal binary (`x86_64` + `arm64`) with `-O2` and `-Wall -Wextra`. It builds into a staging directory first, so a failed compile never destroys the existing app bundle.

Signing defaults to a keychain certificate named `TouchBarPlayer Self-Signed`. Create it once in Keychain Access with **Certificate Assistant → Create a Certificate…**, type **Code Signing**, then open the certificate and set **Trust → Code Signing** to **Always Trust**. A stable identity keeps Automation permissions across rebuilds. You can also specify another identity:

```bash
CODESIGN_IDENTITY="Apple Development: you@example.com" ./build.sh
```

If no identity is found, the script falls back to an ad-hoc signature. macOS then treats every rebuild as a different app, so Automation prompts may come back.

## How it works

- UI updates are driven by Now Playing notifications: a change in media info, source app or play state schedules a debounced query (at least 120 ms apart, and at least 500 ms after the previous query). If the notification API is unavailable, polling takes over
- Adaptive polling: 1 s while the menu panel is open; 2 s while the bar is visible and playing; 4 s while paused; 5 s otherwise
- MediaRemote queries have a 2 s timeout and retry; late callbacks are discarded by generation. Source queries have the same protection and only clear the source after 5 consecutive misses
- Artwork is decoded in the background into a 256 px thumbnail and deduplicated by data length plus first/last bytes. The old cover is cleared immediately when the video changes. Page fallback uses `video.poster` or `og:image`, follows the page origin as Referer, accepts images only, and caps downloads at 5 MB. Fallback downloads use an ephemeral URL session, so they are not written to the app's disk cache
- The bar is mounted through the `NSTouchBar` system-modal API with flexible spaces; the Control Strip icon uses the same private `DFRFoundation` interface as Pock/TouchSwitcher-style tools
- All private `MediaRemote` / `DFRFoundation` symbols are resolved at runtime. If a future macOS removes or renames them, the app still launches and only loses the corresponding media features
- **Show Control Bar on Touch Bar** is the persistent master switch. While checked, the Control Strip icon stays present even if the bar is minimized or there is no media. Unchecking removes both
- The close box only minimizes. The icon restores the bar. Media ending or changing resets the minimized state so the next video can appear automatically
- Page control follows the Now Playing source: Safari is identified through the parent bundle of its WebKit GPU process; Chromium browsers report their client bundle directly. Music, Podcasts and other non-browser sources disable page control. When notifications are available, source lookup is a 20 s fallback instead of every poll, and a source-change notification triggers it immediately
- Speed changes target the video that is actually playing across all tabs; if none is playing, the current tab is used. The panel reads the real rate back when opened, and reuses a scan for the same title and source for 5 seconds
- Previous/next episode runs in the tab that matches the Now Playing title (the same matching order as the artwork click), not necessarily the current tab. It falls back to the current tab, then to the system previous/next command. Site-specific selectors cover Bilibili, YouTube, Netflix, Plyr, ArtPlayer, XGPlayer and others, followed by a generic `aria-label`/`title`/text search inside the player area, preferring visible, enabled buttons
- Artwork click matching: tab title first (exact, then two-way contains), then `navigator.mediaSession.metadata.title`, then video state (playing > started-but-paused). Non-http(s) pages are skipped; each page has a 2 s timeout and the whole scan has a 10 s timeout
- Some sites (for example Douyin autoplay) always report `PlaybackRate = 0`. In that case the app reads `video.paused` from the page. While paused, probes back off from 5 → 10 → 20 → 30 seconds and reset as soon as anything changes
- Live or duration-less media is kept as long as it has a title. The progress area shows `LIVE`, and seek buttons are disabled
- Non-browser media disables the speed and episode buttons; the play button only follows whether media exists

## Resource usage

- Memory: about 19 MB at idle, and about 27 MB after the menu panel has been opened once (panel views stay alive). Measured on an Intel Mac running macOS 13.7.8
- Disk: the app writes its log to `~/Library/Logs/TouchBarPlayer.log` with mode `0600`, truncated on every launch. The three menu switches are stored in `NSUserDefaults`. Fallback artwork downloads use an ephemeral session and do not enter a disk cache. The log handle stays open and flushes per line; **Open Log** in the menu opens it directly. The first line records version and build time
- Single instance: launching a second copy exits immediately, so two processes never fight over the system-modal bar and the Control Strip icon
- No media history is kept; only the current 256 px artwork thumbnail is retained
- Apple events run only when: the panel is open and cover art is missing, a video changes while the panel is open, the artwork is clicked, the panel opens, or the target browser is frontmost and playing (speed/state sync every 2 s). Sites that always report `PlaybackRate = 0` are checked every 3 s while playing; while paused the interval backs off 5 → 10 → 20 → 30 s
- Speed sync only reads the target browser's current tab when the browser is frontmost, media is playing and the feature is enabled. **Auto-Sync Speed from Page** turns the background sync off entirely; the speed button still works
- If page control is denied by the system or the browser, background retries slow down; user-initiated speed/episode taps show the relevant setup alert once

## Known limitations

- **One third-party Control Strip slot**: Control Strip space is limited. If the system Now Playing item already occupies it, the icon may not appear; uncheck and re-check **Show Control Bar on Touch Bar** to retry
- **Private APIs**: `MediaRemote`, the `NSTouchBar` system-modal interface and the `DFRFoundation` Control Strip interface are private. The app cannot be shipped on the App Store, and a future macOS release may break it
- **Speed label mismatch on some sites**: Douyin and similar sites do not listen for external `playbackRate` changes, so their own speed label may not update even though playback speed has changed
- **Firefox / Opera**: system media commands (play/pause, skip, seek) work, but speed and episodes do not because there is no AppleScript JavaScript bridge
- **Multiple browsers playing at once**: the system exposes one Now Playing source; the other browser may not be controlled
- **Artwork click depends on executable JavaScript**: tab location uses tab title → `mediaSession` title → video state. If the site provides neither a useful title nor a started video, the app can only bring the browser to the front
- **Page control needs a per-browser permission**: when you switch browsers, enable JavaScript from Apple Events and confirm Automation for that browser as well
- **Episode switching relies on buttons in the page**: built-in selectors and a generic text/aria-label search cover common players, but an icon-only player with no accessible label may need another selector in `switchEpisode:`
- **Ad-hoc builds**: when rebuilding without a stable signing identity, Automation permission may need to be granted again. Use a self-signed certificate as described above to avoid this

## Project layout

```
TouchBarPlayer/
├── main.m                  # all source code (single file)
├── Info.plist              # LSUIElement, Apple Events usage description
├── build.sh                # compile + sign + optional restart
├── TouchBarPlayer.icns     # app icon
├── AppIcon.iconset/        # icon source images
├── make_icon.swift         # icon generator
├── README.md               # English
└── README.zh-CN.md         # Chinese
```

`TouchBarPlayer.app` is build output and is not checked in; download it from Releases or build it with `./build.sh`.

## License

MIT. See [LICENSE](LICENSE).
