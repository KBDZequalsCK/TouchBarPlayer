# TouchBarPlayer

**Control web video from the Touch Bar on macOS.**

TouchBarPlayer puts previous/next episode, skip back/forward 10 seconds, play/pause and playback speed on the Touch Bar, and adds a menu bar panel with artwork, title, a draggable progress bar and synced lyrics with karaoke highlighting.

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
[ ◀◀ ]  [ −10s ]  [ ▶/❚❚ ]  [ +10s ]  [ ▶▶ ]  [ ♪ 故事的小黄花 · karaoke line ]  [ 1.0x ]
```

- Synced lyric line on the Touch Bar (toggle with **Show Lyrics on Touch Bar**). When the toggle is on, the lyric slot stays reserved: it shows `No media playing` when there is nothing to control, `♪` while lyrics are loading (or when none match), and switches to the current line in place, without re-mounting the bar and causing a flicker. Sung characters fill in karaoke style, driven by Core Animation keyframes (per-character times come from NetEase YRC/KLYRIC, QQ QRC, Kugou KRC or enhanced-LRC `<mm:ss.xx>` tags when present; plain LRC uses a shorter estimated line duration so interludes do not stretch the fill). A thin progress line runs along the bottom of the slot; drag it to seek. While dragging, the lyrics text hides, the progress line thickens, and the elapsed/total time is centered in the slot; no seek is sent during the drag — a single seek happens about 0.15 s after release. With lyrics off, the same slot acts as a plain progress strip
- Previous episode / next episode
- Skip back 10 seconds / skip forward 10 seconds
- Play / pause (the icon flips immediately, without waiting for the system; if playback never actually starts — e.g. a subscription-only song — the next sync flips it back to paused and the lyrics stop scrolling). A double tap jumps to the page or app that owns the Now Playing session, just like clicking the artwork in the panel; any playback change caused by the double tap is restored
- Speed cycle: `1 → 1.25 → 1.5 → 2 → 0.5 → 0.75 → 1`; the button shows the current rate and follows changes made inside the page within about 2 seconds
- Live streams keep the control bar even without a duration; seek buttons are disabled
- For non-browser media (Music, Podcasts, …) the speed button is disabled; previous/next still work, routed to the system media command instead of page buttons, so background browsers are never touched by accident
- When Show Lyrics on Touch Bar is on, transport buttons sit on the left and the middle is reserved for the lyric slot (it shows `No media playing` while idle and `♪` until lyrics arrive); with lyrics off they spread out centered with wide spacing. The speed button stays at the right edge
- Every control has a VoiceOver label
- The bar is always on the Touch Bar while the app runs. With no media it stays as an idle bar: transport controls are disabled and the middle shows `No media playing`. The Control Strip icon on the right is always present; the close box on the bar (or Esc) only minimizes it, and tapping the icon brings it back even when nothing is playing. A manual minimize lasts until the next video starts

### Menu bar panel

- Left-click the menu bar icon to toggle the media panel; click elsewhere and it closes. Left-clicking never changes the Touch Bar state
- Right-click for the menu: **Only When Browser Is Frontmost**, **Auto-Sync Speed from Page**, **Lyrics ▸** (Show Lyrics on Touch Bar, Convert Lyrics to Simplified Chinese, Lyrics Sources, Lyrics Delay, Global Offset, Search Lyrics…), **Playback Speed**, **Page Control Setup…**, **Open Log**, **About**, **Quit**
- The Touch Bar bar is always enabled; there is no on/off switch. Use the close box on the bar to minimize it
- **Show Lyrics on Touch Bar** toggles the lyric line in the bar; the setting is remembered
- **Convert Lyrics to Simplified Chinese** is on by default; lyrics from LRCLIB, NetEase, QQ Music and Kugou Music are converted before display, and turning it off keeps the original traditional text
- **Lyrics Sources** is embedded in the menu as a compact list: each row has a checkbox to enable the provider and ↑/↓ buttons to change its position (all enabled sources are queried in parallel; the top one wins close matches). Clicks inside these inline controls do not close the menu, so several sources can be adjusted in one go. Changes are saved and re-run the lookup for the current song immediately
- **Lyrics Delay (This Song)** and **Global Offset (All Songs)** are inline rows right in the right-click menu: type an exact value in seconds and press Return, or click the stepper (each click ±0.05 s); range ±30 s. The value applies immediately, so you can keep the menu open and fine-tune while watching the lyrics. The per-song delay is remembered by artist and title and reapplied automatically when the track comes back
- **Global Offset (All Songs)** applies to every song at once; per-song delays are added on top, and changing the global value rebases the saved per-song values so what each song currently sounds like does not change. Use it when one player reports its position consistently ~1 s late (or early) for all tracks, for example players that publish a single now-playing anchor per track with `ElapsedTime` stuck at 0 (YesPlayMusic and some Electron/Flutter players do this). Set it once instead of fixing every song by hand
- **Playback Speed** lets you jump directly to 0.5x–2.5x instead of cycling
- **Search Lyrics…** lets you type a custom query for the current song (useful when the video title has nothing to do with the song name). The query is remembered per track; confirm with an empty field to restore the default artist + title search. A manual search skips the title-similarity gate and picks the closest result by artist and duration, then re-runs the lookup immediately
- Panel contents: artwork, title, artist, synced lyrics (previous line, current line with karaoke fill, next line; a "Searching lyrics…" placeholder holds the area while loading, so the panel does not shrink and jump), draggable progress bar, elapsed/total time with the speed button centered between them, and five transport buttons. Clicking any lyric line seeks to that line. Media without a duration shows a `LIVE` pill instead of the progress bar
- The status bar icon reflects playback (pause style while playing), and hovering shows the current title and artist, so you can tell what is playing without opening the panel
- Click the artwork to jump to the tab that owns the Now Playing session. The app first matches the tab title, then reads each tab's `mediaSession` title, then falls back to the most likely video (playing first, then started-but-paused). If nothing matches, it only brings the browser to the front. Repeated clicks cancel queued scans, so only the latest request runs
- The panel and the Touch Bar share the same handlers, so any action is reflected in both places

### Data sources

- Playback state, duration, position and artwork come from the macOS private framework `MediaRemote`, driven by its Now Playing change notifications
- YepMusicPlayer and other compatible Electron players can publish an optional local playback bridge at `~/Library/Application Support/TouchBarPlayer/project-playback.json`. TouchBarPlayer accepts an update only when its process and media identity match, then uses its play/pause and seek anchors while MediaRemote catches up. Actions distinguish `track`, `play`, `pause`, `seek`, `restore` and `state`: an uninitialized restore position cannot replace a saved non-zero position, while a real track change or seek to zero still applies immediately. A recognized player process remains an accepted anchor source after MediaRemote identifies its bundle, preventing delayed pause snapshots from moving lyrics backward. The bridge is local-only: the directory is mode `0700`, the JSON file is mode `0600`, and no playback data is sent over the network
- Speed, previous/next episode and artwork fallback are executed as JavaScript in the target browser through Apple events
- Same-origin iframes are searched recursively, so players embedded in iframes work too
- Synced lyrics come from [LRCLIB](https://lrclib.net), [NetEase Cloud Music](https://music.163.com), QQ Music and [Kugou Music](https://www.kugou.com), with every enabled source queried in parallel and the closest match winning; the order in **Lyrics Sources** only breaks near ties, and sources can be disabled. NetEase is parsed as YRC/KLYRIC first, QQ Music as QRC and Kugou as KRC, all of which carry real word-end times and per-line durations. After a 0.45 s settle window the best candidate — match score first, then word timing, then source order — is shown; a slower but clearly better result still replaces it, so a slow source never blocks the first display. Blank lines mark interludes, and credit lines (lyrics/music/producer and similar) are hidden. Lookups use the title, artist and duration from Now Playing and only run when the track changes; parsed lyrics stay in memory for the session. Traditional Chinese is converted to simplified before display by default. If no enabled source has a good match, the panel collapses its lyric area instead of leaving a placeholder behind. When a web video publishes no title through Now Playing, the panel falls back to the page's media session title, meta og:title or document title (works while playing or paused; the fallback title persists when contentItemId/artwork arrive asynchronously, and is replaced only when the media identifiers actually change or a real system title arrives). Now Playing source refresh also runs on info/playing notifications throttled to 1 s so switching from another app to a title-less browser video drops old lyrics within ~1 s instead of waiting for a delayed `appName` notification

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

The first time you tap the speed or episode button, macOS asks whether TouchBarPlayer may control the browser. Click **Allow**. You can review it later in System Settings → Privacy & Security → Automation. When Music or Spotify is the Now Playing source, the app also asks to read that player's playback position for lyric calibration; denying it only skips the calibration and leaves every other feature working.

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
- Adaptive polling on a self-rescheduling one-shot timer (no fixed 0.5 s heartbeat): 0.5 s while the menu panel is open and playing, 1.5 s while it is open and paused; 2 s while the bar is on screen and playing, 4 s while paused; 5 s / 10 s while the bar is hidden by the system (Fn keys, lock screen, another app taking over) or minimized; 30 s when there is no media at all (5 s if the notification API is unavailable). While the displays are asleep all timers stop: no polling and no queries are issued (a delivered media notification only performs a cheap check); the first of three signals (display wake, Touch Bar becoming visible again, or any user interaction) resumes immediately with a fresh poll. The timer is left alone when the interval doesn't change, and idle wakeups drop to about 0.1 per second
- The fast timer follows the Touch Bar's real visibility: it is destroyed as soon as the bar leaves the screen (not just when there is no media), and restored with a fresh refresh when the bar comes back
- Playback position is interpolated between Now Playing updates using the last known rate (the page rate when speed sync is on). Lyric highlighting is driven by a Core Animation keyframe animation installed once per line, so the render server interpolates it at display refresh instead of redrawing every frame. Line changes are scheduled precisely with a one-shot timer (the same target line is not re-queued on every tick). The fast timer exists only when needed: while the open panel is playing it adapts so the progress bar advances at most about one pixel per tick (2 Hz for long videos, up to 10 Hz for short ones), 2 Hz while Touch Bar lyrics are visible and playing (those ticks repaint only the thin progress line, not the lyric text), and it is destroyed when paused, when there are no lyrics, when the bar is off screen, or when the panel is closed; with no lyrics UI visible, per-line transition timers are not scheduled at all. The project bridge clock keeps its local interpolation within a 0.35 s tolerance so late reports do not yank lyrics; non-bridge sources that read directly from MediaRemote adopt every system snapshot's position directly and only interpolate visually between updates. The app also estimates the constant lag of the system position from the page's `currentTime` (browsers) or `player position` (Music/Spotify) and applies that offset to the lyrics only; the progress bar keeps following the system clock, and offsets above 2 s are treated as a mismatch. The open panel's progress bar and time labels use that adaptive rate (about 2 updates per second is already smooth for long videos), so the 1–5 s system reporting rate is invisible; unchanged values are not redrawn
- MediaRemote queries have a 2 s timeout and retry; late callbacks are discarded by generation. Source queries have the same protection and only clear the source after 5 consecutive misses
- Each Now Playing snapshot is paired with the system's separate playing-state query, so a stale non-zero snapshot rate cannot override a real pause. At most one paired query is in flight; each finished query is applied immediately and a fresh query follows if a notification arrived mid-pairing, so results are never discarded and high-frequency notifications cannot starve updates. Seek catch-up guards (rejecting delayed pre-seek snapshots and expiring after 8 seconds) apply only to the project bridge clock; non-bridge sources hold only a 1 s post-seek anti-flash window and otherwise take `position` straight from the system snapshot. Play/pause uses the proven toggle command and verifies real state 0.5 s later. Page seek keeps the original fast path (page `currentTime` on the active tab with a 0.5 s MediaRemote fallback), plus an execution guard (`shouldExecute` checked on `browserJSQueue` before running AppleScript) and request generation so a timed-out or superseded script never executes `currentTime=` to yank playback back. Touch Bar items are cached per identifier so button references never point at off-screen views, and page speed (`self.rate`) resets on track/source change so it never extrapolates a new track at an old track's speed
- Empty Now Playing snapshots only clear the current media after three consecutive misses 0.8 s apart while the source app is still running. The first two preserve the current media, play/pause state and lyric UI untouched; a valid project bridge restores the media state immediately. This prevents a transient system gap from flashing `No media playing` or flickering the play icon. When the source app (or the bridged player process) actually terminates — checked with `kill(pid, 0)` for bridge PIDs and a known-GUI-bundle set for app bundles — media and controls clear immediately on the next snapshot even if MediaRemote still serves the old metadata. When the source is a live player process, page sync is skipped during transient misses and pauses on `<audio>` sites still count as valid media, so `<audio>`-based web music players are not misclassified as zombie sessions. Bridge JSON is schema-validated on read (rejecting `null`/non-finite numbers) and stale pre-sleep bridge anchors are ignored after display wake
- Ended non-browser sessions are cleared when their clock runs beyond the end (browser sources are never auto-cleared by overrun alone). Page probes locate the tab that owns the Now Playing session — matching by tab title first, then by the system snapshot's original duration (or the sole playing tab) — rather than blindly reading the browser's front tab, so a background playing video's title/duration never mixes with another tab's. Page probes are read-only and never activate the browser or switch tabs. Browser zombie sessions are checked against actual session tabs after Now Playing notifications (throttled to 3 s), app/browser activation and display wake: when two consecutive probes ~1 s apart find no tab matching the session's title or duration, the stale snapshot is cleared immediately (title, artist, artwork, lyrics, duration and position all reset) and suppressed from being re-adopted until a probe finds real media tabs again (e.g. a new video opened)
- On termination the app saves a short-lived anchor for the current media. After a restart within 20 seconds, it restores the local position only for the same artist/title/media identifiers and an unchanged system snapshot; the anchor is then discarded
- Artwork is decoded in the background into a 160 px thumbnail (the panel only shows 64 pt, enough for 2x screens) and deduplicated by data length plus first/last bytes. The old cover is cleared immediately when the video changes. Page fallback uses `video.poster` or `og:image`, follows the page origin as Referer, accepts images only, and caps downloads at 5 MB. Fallback downloads use an ephemeral URL session, so they are not written to the app's disk cache
- The bar is mounted through the `NSTouchBar` system-modal API with flexible spaces; the Control Strip icon uses the same private `DFRFoundation` interface as Pock/TouchSwitcher-style tools
- All private `MediaRemote` / `DFRFoundation` symbols are resolved at runtime. If a future macOS removes or renames them, the app still launches and only loses the corresponding media features
- The bar is mounted at launch and stays mounted. With no media it shows the idle state (disabled transport controls, `No media playing`), and the next video fills the same bar in without re-mounting or flicker
- The close box only minimizes. The Control Strip icon restores the bar, with or without media. A minimized bar reopens automatically when a new video starts
- Page control follows the Now Playing source: Safari is identified through the parent bundle of its WebKit GPU process; Chromium browsers report their client bundle directly. Music, Podcasts and other non-browser sources disable page control. When notifications are available, source lookup is a 5 min fallback instead of every poll, and a source-change notification triggers it immediately
- Speed changes target the video that is actually playing across all tabs; if none is playing, the current tab is used. The panel reads the real rate back when opened, and reuses a scan for the same title and source for 5 seconds
- Previous/next episode runs in the tab that matches the Now Playing title (the same matching order as the artwork click), not necessarily the current tab. It falls back to the current tab, then to the system previous/next command. Site-specific selectors cover Bilibili, YouTube, Netflix, Plyr, ArtPlayer, XGPlayer and others, followed by a generic `aria-label`/`title`/text search inside the player area, preferring visible, enabled buttons
- Artwork click matching: tab title first (exact, then two-way contains), then `navigator.mediaSession.metadata.title`, then video state (playing > started-but-paused). Non-http(s) pages are skipped; each page has a 2 s timeout and the whole scan has a 10 s timeout
- Some sites (for example Douyin autoplay) report `PlaybackRate = 0` and `isPlaying = NO` for long stretches even while playing, and flip briefly during episode changes. In that case playback state follows a fresh page `video.paused` reading (confirmed after the system's pause report, within the last 8 s) instead of the noisy system state; when the system and page states disagree, the page is re-checked at most every 2 s. A single `paused` reading from the page is confirmed again 0.8 s later before flipping to pause, so brief gaps between autoplay episodes do not flip the button. Position and duration default to direct system media values (`MediaRemote` `Duration` / `ElapsedTime`): when the system reports pause, the frozen snapshot timestamp is never extrapolated; when it reports playing with rate > 0, position advances by timestamp, with no local-interpolation substitute or long hold windows. Episode switches clear leftover seek guards and timestamp baselines immediately, progress UI refreshes on every system update rather than waiting for the 0.5 s tick, and finished system queries are applied immediately rather than discarded on concurrent notifications. On multi-`<video>` pages such as Douyin, Safari's Now Playing session can stay bound to a preloaded/previous `<video>` after an episode change (so `elapsed` and `duration` belong to a different video until a manual pause/play forces Safari to rebind): a cross-check against the page's visible main `<video>` (`pick()` weights viewport visibility highest so offscreen preloads never win) compares `duration` and `currentTime` with the system snapshot. When they match, system values are used directly; when duration differs by ≥1.5 s or progress diverges by >4 s (wrong element or frozen snapshot), position and duration immediately follow the main `<video>`'s real clock, page probes speed up to 0.7 s for 6 s after an episode switch, and the app automatically returns to direct system reads once they match again — no manual pause needed. While paused, probes back off from 5 → 10 → 20 → 30 seconds and reset as soon as anything changes
- Live or duration-less media is kept as long as it has a title. The progress area shows `LIVE`, and seek buttons are disabled
- Non-browser media disables the speed button only; previous/next track fall back to the system media command, so Music, Podcasts and similar apps can be switched without touching any background browser
- Lyrics pipeline: each track change queries all enabled sources in parallel, collects results for a 0.45 s settle window and picks the best by match score, word timing and source order; a slower but clearly better result can still replace it. Each source first searches with "artist + cleaned title", then title only, then the raw title; a source is only skipped after all queries miss. Candidates are scored by title similarity (full title, cleaned title and bracketed aliases all participate), artist and duration proximity, and accepted only above a high threshold. A partial title match is rejected unless the artist backs it up (reported by the system or named in the video title), so ordinary videos that happen to contain a short song name no longer show unrelated lyrics; lyric entries that only add a version suffix such as Live or instrumental are still accepted. Automatic lookups only run for media that looks like music: a music app, media with a system-reported artist, or a title with music cues (book-title / corner-bracket song names, short "artist - song" splits, and markers such as MV, dynamic lyrics, lossless / hi-res, remaster, Live, concert, cover, music visualiser; YouTube's "Artist – Song (Official Video / Lyrics Video / Official Audio)" is covered too). Title cleaning strips 【technical tags】, 「lyric snippets」, “quotes”, 1:1 ratios and noise such as 歌词/字幕/复刻/重制/母带, so real music-video titles resolve to the bare song name. For Bilibili multi-part videos and collections, the title of the currently playing part is read from the page's episode list (for example `001.周杰伦-晴天`), so lyrics follow the current song even when the system title is only the collection name. Collection/playlist titles are not looked up until the part title is known, avoiding a guaranteed wasted round; when the part changes (duration change), stale lyrics are cleared immediately and the part title is re-read. Word-timed upgrades try Kugou KRC first, so a first-pass LRC from a differently timed version is replaced with aligned word timing as soon as possible. Ordinary videos normally do not trigger a lookup; use **Lyrics ▸ Search Lyrics…** to force one. LRC supports `[offset:]` and enhanced per-word `<mm:ss.xx>` tags. NetEase YRC/KLYRIC, QQ QRC and Kugou KRC are parsed for real word-end times and per-line durations; plain LRC without word tags gets a shorter estimated line duration based on character/word count instead of stretching to the next line. Blank lines mark interludes, and credit lines are hidden. Fill widths are measured from prefix text layout so proportional fonts stay aligned. Parsed lyrics are cached by artist, title and rounded duration in memory (up to 8 recordings, evicted automatically under memory pressure), and misses are not retried for 10 minutes; changing the source settings clears the current track's records and re-looks it up immediately. The current line is found by binary search on the interpolated position plus the per-song delay; the panel shows previous/current/next lines and the Touch Bar shows the current line only. Karaoke fill uses a highlighted text overlay clipped by a width mask: a `CAKeyframeAnimation` drives the mask width from the per-character times and widths, so the highlight reaches each character exactly on time. Pausing removes the animation and freezes at the current progress; resuming or seeking installs a fresh animation from the new position. The next line switch is scheduled precisely from the remaining time, stale schedules are invalidated by a token, and the fast timer runs only when needed, re-anchoring when the position drifts more than 0.5 s from the animation anchor
- Titles are cleaned before matching (bracketed tags, `【】`, `4K`/`MV`/`official`-style noise), with fallbacks that try split forms such as `artist - title`; a 0.6 s debounce and a generation counter drop stale results when tracks change quickly

## Resource usage

- Memory: about 19 MB at idle, about 27 MB while the panel is open; closing the panel releases its whole view tree instead of keeping it resident. Idle CPU is about 0% and no 10 Hz timer runs when idle (measured on an Intel Mac running macOS 13.7.8)
- Disk: the app writes its log to `~/Library/Logs/TouchBarPlayer.log` with mode `0600`, truncated on every launch. Menu switches, lyric-source settings, per-song delays/manual queries and the global offset are stored in `NSUserDefaults`. A current-media position anchor is saved only to bridge an app restart and expires after 20 seconds. Fallback artwork downloads use an ephemeral session and do not enter a disk cache. The log handle stays open and flushes per line; **Open Log** in the menu opens it directly. The first line records version and build time
- Network: lyrics lookups run only on track changes (0.6 s debounce) with all enabled sources queried in parallel and word-timed formats preferred on close scores. Requests use dedicated ephemeral sessions with a concurrent 6-wide delegate queue (so 3DES/KRC/regex parsing of one source never blocks faster sources), a 12 s request timeout and 30 s resource timeout; downloads are capped at 2 MB *while streaming* (cancelling the task as soon as it exceeds 2 MB) and QRC/KRC raw-deflate decompression is capped at 16 MB. In-flight requests are cancelled immediately on track change, manual search or source-settings change, and background callbacks never read main-thread mutable lookup state (manual query and generation are captured/atomic). Only clean "no match" outcomes write a 10-minute failure cooldown — network errors, HTTP 429/5xx and the 15 s UI fallback never blacklist a track, and duration is still part of the cache key so duration refinement keeps matching the right recording. Parsed lyrics are kept in memory only (8-entry `NSCache` with a 16 MB cost budget) and are not written to disk
- Single instance: launching a second copy exits immediately, so two processes never fight over the system-modal bar and the Control Strip icon
- No media history is kept; only the current 160 px artwork thumbnail is retained
- Apple events run only when: the panel is open and cover art is missing, a video changes while the panel is open, the artwork is clicked, the panel opens, or the target browser is truly frontmost and playing (an open panel does not count as the browser being frontmost). Exception: a background browser with `PlaybackRate = 0` or system-reported pause (for example background Douyin autoplay) gets a low-frequency read-only `video.paused` check every 4 s while playing / 12 s while paused to keep the play/pause icon honest; it never activates the browser or clicks the page. Speed/state sync stays at 2 s after user actions, track changes and playback start, then backs off to 10 s while nothing changes. Sites that report `PlaybackRate = 0` are checked every 3 s while playing; while paused the interval backs off 5 → 10 → 20 → 30 s, except that a mismatch between system play state and the page state triggers a check at least every 2 s (up to 8 s without a page confirmation). While lyrics are visible and media is playing, the app also reads the playback position from Music or Spotify for lyric calibration: a few dense 2 s samples, then once every 15 s once the offset is stable, and dense again after a track change or seek (only those two AppleScript-capable players; after Automation is denied it stops retrying)
- Speed sync only reads the target browser's current tab when the browser is frontmost, media is playing and the feature is enabled. **Auto-Sync Speed from Page** turns the background sync off entirely; the speed button still works
- If page control is denied by the system or the browser, background retries slow down; user-initiated speed/episode taps show the relevant setup alert once

## Known limitations

- **One third-party Control Strip slot**: Control Strip space is limited. If the system Now Playing item already occupies it, the icon may be hidden; quit and relaunch TouchBarPlayer to register it again
- **Private APIs**: `MediaRemote`, the `NSTouchBar` system-modal interface and the `DFRFoundation` Control Strip interface are private. The app cannot be shipped on the App Store, and a future macOS release may break it
- **Speed label mismatch on some sites**: Douyin and similar sites do not listen for external `playbackRate` changes, so their own speed label may not update even though playback speed has changed
- **Firefox / Opera**: system media commands (play/pause, skip, seek) work, but speed and episodes do not because there is no AppleScript JavaScript bridge
- **Multiple browsers playing at once**: the system exposes one Now Playing source; the other browser may not be controlled
- **Artwork click depends on executable JavaScript**: tab location uses tab title → `mediaSession` title → video state. If the site provides neither a useful title nor a started video, the app can only bring the browser to the front
- **Page control needs a per-browser permission**: when you switch browsers, enable JavaScript from Apple Events and confirm Automation for that browser as well
- **Episode switching relies on buttons in the page**: built-in selectors and a generic text/aria-label search cover common players, but an icon-only player with no accessible label may need another selector in `switchEpisode:`
- **Ad-hoc builds**: when rebuilding without a stable signing identity, Automation permission may need to be granted again. Use a self-signed certificate as described above to avoid this
- **Lyrics coverage**: lyrics rely on the public LRCLIB, NetEase, QQ Music and Kugou Music APIs; very new, live, instrumental or niche tracks may not be found. Community-submitted lyrics can also contain typos. Videos whose media title does not resemble the song (or matches a different recording) can show wrong or missing lyrics. When a track is not found or matches the wrong song, use **Lyrics ▸ Search Lyrics…** to provide a custom query (remembered per track); you can also reorder or enable more sources in **Lyrics Sources**. Timing offsets can be corrected per song with **Lyrics Delay (This Song)**, or once for every song with **Global Offset (All Songs)**, and traditional text can be kept with **Convert Lyrics to Simplified Chinese** unchecked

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

## Acknowledgements

The lyrics lookup approach (multi-source search, candidate scoring, per-line timing) and the karaoke highlight design were inspired by [LyricsX](https://github.com/MxIris-LyricsX-Project/LyricsX) and its [LyricsKit](https://github.com/MxIris-LyricsX-Project/LyricsKit) parsing library. TouchBarPlayer is an independent Objective-C implementation and does not include LyricsX source code.

## License

MIT. See [LICENSE](LICENSE).
