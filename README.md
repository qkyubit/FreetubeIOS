# FreeTube for iOS

A private YouTube client for iPhone and iPad, inspired by [FreeTube](https://freetubeapp.io). No account, no ads, no analytics.

## How it gets content

- **Metadata (Local API, default):** the app talks to YouTube's internal InnerTube API directly, the way FreeTube's local backend does. The `WEB` client fetches search, video details, related videos, comments, channels and playlists.
- **Playback (web player):** videos play in a FreeTube-style web player inside a `WKWebView`. It is built from `Web/` into `App/Player/`.
  - [YouTube.js](https://github.com/LuanRT/YouTube.js) makes the `/player` request.
  - [BgUtils](https://github.com/LuanRT/BgUtils) runs Google's BotGuard to mint PO tokens. Each mint uses a fresh challenge from a fresh youtube.com page.
  - [googlevideo](https://github.com/LuanRT/googlevideo) streams the media over SABR, and [Shaka Player](https://github.com/shaka-project/shaka-player) plays it with its own controls.
  - The page loads with base URL `https://www.youtube.com`, so its requests are the same-origin ones YouTube's own site makes.
- **Invidious fallback:** playback switches to your Invidious instance when YouTube refuses a video, withholds media, or the stream fails. It resumes at the same position. With `local=true` the instance proxies the video bytes, so YouTube's video servers never see your IP. Invidious can also be the preferred or fallback API for metadata, as in FreeTube.
- **Subscriptions:** come from per-channel RSS, as in FreeTube. You can also fetch them through Invidious.

### PO tokens

YouTube wants a PO token on the `/player` request and on every SABR streaming request. The player sends one token, bound to the video ID, for both, as YouTube's site and Materialious do.

- Each video gets a fresh mint. The player fetches the youtube.com page, installs that page's `ytcfg` as `window.yt.config_`, and runs the page's BotGuard challenge in a new VM.
- BotGuard reads `yt.config_`. Without it the token still mints and `/player` accepts it, but SABR answers "attestation pending" (status 2) and stops sending media about a minute in.
- The playback log names the stream protection status SABR reports (1 = token accepted, 2 = pending, 3 = rejected).

The PC and Node only ever get BotGuard's fallback token, which ignores binding, so token problems only show up on the phone. Test playback changes on a device.

## Player features

- **Double-tap:** tap the left or right 40% of the video twice to go back or forward 10 s. Each further quick tap adds 10 s.
- **Fullscreen:** the app controls fullscreen, not iOS's video view.
  - Wide videos go landscape even with portrait orientation lock on. Tall videos stay portrait.
  - Shaka's controls and double-tap keep working.
  - Leaving fullscreen returns to portrait.
- **IP block notice:** when YouTube answers with its bot check ("Sign in to confirm you're not a bot"), a notice on the player says your IP is blocked. It also says whether playback moved to Invidious.
- **Playback log:** the ladybug button shows every step the player took, and the log opens by itself when playback fails.
- **SponsorBlock:** skips sponsor, self-promo and interaction-reminder segments.

## Subscriptions feed

- **Filter menu:** Videos (the default, which hides Shorts), Shorts, or All. Shorts are detected from the RSS `/shorts/` link. Through the Invidious feed, everything counts as a video.
- **Fresh on refresh:** a refresh skips both the local cache and YouTube's 15-minute CDN copy. Coming back to the tab after 10 minutes refreshes it automatically.
- **Order:**
  - the 3 newest uploads stay on top;
  - the rest of the last 7 days is shuffled on each refresh;
  - older videos follow, newest first;
  - no channel appears more than twice in a row.

## What it does not send

- No cookies:
  - the API session is ephemeral;
  - the web player blocks cookies on every request;
  - the web player's data store is in-memory only, so nothing persists between launches.
- No account and no `clickTrackingParams`. There are no playback stats or watch-time pings. The web player gets a fresh visitor ID from YouTube at each launch, with no cookies, so it is not linked to you. It identifies as Mobile Safari, which it is.
- No ads: the app never shows ad and promo renderers, because the parser only accepts video, channel and playlist renderers.
- SponsorBlock: only a 4-character SHA-256 prefix of the video ID leaves the device.
- Optional settings: load images through Invidious, and turn off search suggestions.

Your subscriptions, playlists and history live in `library.json` on the device. You can import subscriptions from FreeTube (`.db`), NewPipe (`.json`) or YouTube Takeout (`.csv`).

## Layout

- `Core/Sources/YTCore`: the InnerTube, Invidious, RSS, feed ordering and import code. It uses Foundation only, so it builds on Linux.
- `Core/Sources/selfcheck`: a live smoke test of the API layer, plus offline checks for the feed and import code.
- `App/`: the SwiftUI app.
  - `WebPlayer.swift`: hosts the web player; one player is shared app-wide.
  - `Watch.swift`: the watch page.
- `Web/`: source of the web player.
  - `src/main.ts`: playback, PO tokens, Invidious fallback, fullscreen and double-tap.
  - `src/BotguardService.ts`, `src/ShakaPlayerAdapter.ts`: BotGuard and SABR glue.
  - `npm run build` writes the bundle to `App/Player/player.js`. The bundle is checked in, so the Swift build needs no Node.
- `Web/dev-server.mjs`: a desktop test page for the player. It relays YouTube requests through a local proxy. SABR media does not decode through that relay (Shaka error 3004), so it is mainly useful for testing the Invidious path and the UI.
- `Package.swift`, `xtool.yml`, `FreeTube-Info.plist`: the build setup for [xtool](https://github.com/xtool-org/xtool). The app uses the patched build in `../hyprwhspr-diction/xtool-patched`.
- `Tools/refresh.py` and `Tools/systemd/`: an hourly reinstall before the 7-day expiry of a free Apple account. It works over USB, or over Wi-Fi through `netmuxd.service`.

## Build and install (Linux)

After changing anything in `Web/`, rebuild the player bundle:

```bash
cd Web && npm install && npm run build
```

To run the API and feed checks:

```bash
swift run selfcheck https://yt.chocolatemoo53.com
```

To build and install over Wi-Fi now (this forces a reinstall):

```bash
REFRESH_DAYS=8 Tools/refresh.py
```

To only report when the install expires:

```bash
Tools/refresh.py --check
```

`freetube-refresh.timer` is linked into `~/.config/systemd/user`. It runs at :30 each hour, so it does not overlap with `dictate-refresh.timer`.

To try the player on the desktop:

```bash
cd Web && npm run dev
```

Then open `http://127.0.0.1:8099/?v=<videoId>`. Add `&inv=<instance URL>` to choose the Invidious fallback; it defaults to `https://yt.chocolatemoo53.com`.

To read the phone's player log over Wi-Fi:

```bash
USBMUXD_SOCKET_ADDRESS=UNIX:$XDG_RUNTIME_DIR/netmuxd.sock idevicesyslog -n -u <udid> -p FreeTube | grep 'FreeTube\[.*<Notice>'
```

## Known gaps

- No Trending page: YouTube removed it, and `FEtrending` now returns HTTP 400.
- No comment replies, and no Shorts, Live or Playlists tabs on channel pages.
- Captions are in the player's menu but have not been tested.
- Background audio has not been tested with the web player.
- The Invidious fallback depends on one public instance. Its proxy is slow and often answers 502, so the player retries a lot and startup can take 30 s or more.
- Leaving fullscreen briefly hides and re-shows the video element. Without that, WebKit leaves the picture black at the old size while audio plays.

## License

MIT; see [LICENSE](LICENSE). The bundled `App/Player/player.js` also contains YouTube.js, BgUtils and googlevideo (MIT) and Shaka Player (Apache-2.0), each under its own license.
