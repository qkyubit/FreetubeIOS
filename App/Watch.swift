import SwiftUI
import CryptoKit
import os
import YTCore

/// Where the page wants the player drawn.
private struct PlayerSlot: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

struct WatchView: View {
    let video: Video
    @Environment(Library.self) private var library
    @AppStorage("sponsorBlock") private var sponsorBlock = true

    @State private var detail: VideoDetail?
    @State private var error: String?
    private var player: WebPlayer { .shared }
    @State private var attachTick = 0
    @State private var position: Double = 0
    @State private var duration: Double = 0
    @State private var showDescription = false
    @State private var skipped: String?
    @State private var comments: Pager<Comment>?
    @State private var log: [String] = []
    @State private var showLog = false
    @State private var seekFlash: Double?
    @State private var blocked: String?

    var body: some View {
        // The player is one view drawn over the page, placed on the page's 16:9 slot or over the whole screen.
        // It is never moved between views: WebKit drops the video picture (audio keeps playing) when it is.
        ZStack {
            // Rebuilt after a rotation settles; SwiftUI kept it landscape-wide after leaving fullscreen.
            page.id(player.layoutTick).opacity(player.isFullscreen ? 0 : 1)
            if player.isFullscreen { Color.black.ignoresSafeArea() }
        }
        .overlayPreferenceValue(PlayerSlot.self) { slot in
            GeometryReader { g in
                let r = player.isFullscreen ? CGRect(origin: .zero, size: g.size) : slot.map { g[$0] } ?? .zero
                playerView.frame(width: r.width, height: r.height).position(x: r.midX, y: r.midY)
            }
            .ignoresSafeArea()
        }
        .navigationTitle(detail?.video.title ?? video.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button { showLog.toggle() } label: { Label("Playback log", systemImage: "ladybug") }
        }
        .statusBarHidden(player.isFullscreen)
        .persistentSystemOverlays(player.isFullscreen ? .hidden : .automatic)
        .toolbar(player.isFullscreen ? .hidden : .automatic, for: .navigationBar, .tabBar)
        .task { await load() }
        .onAppear { player.holders += 1; attachTick += 1 }
        .onDisappear {
            if position > 0 { library.setProgress(video.id, position) }
            player.holders -= 1
            // A rebuilt WatchView (same video) appears right after the old one goes; only stop if none did.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard player.holders == 0 else { return }
                player.pause()
                if player.isFullscreen { player.exitFullscreen() }
                WebPlayer.setLandscape(false)
            }
        }
    }

    var playerView: some View {
        WebPlayerView(player: player, attachTick: attachTick)
            .background(.black)
            .overlay(alignment: .bottomLeading) {
                if let skipped {
                    Text("Skipped \(skipped)").font(.caption.bold()).padding(6)
                        .background(.black.opacity(0.75), in: Capsule()).foregroundStyle(.white).padding(8)
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .top) {
                if let blocked {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.shield.fill").foregroundStyle(.yellow)
                        Text(blocked).font(.caption).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button { self.blocked = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                    }
                    .padding(10).foregroundStyle(.white)
                    .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 10))
                    .padding(8)
                }
            }
            .overlay { if showLog { LogOverlay(lines: log) { showLog = false } } }
            .overlay(alignment: (seekFlash ?? 0) < 0 ? .leading : .trailing) {
                if let s = seekFlash {
                    Label(s < 0 ? "\(Int(-s))s" : "\(Int(s))s", systemImage: s < 0 ? "gobackward" : "goforward")
                        .font(.headline).padding(10).background(.black.opacity(0.6), in: Capsule())
                        .foregroundStyle(.white).padding(24).allowsHitTesting(false)
                }
            }
    }

    /// Player slot pinned at the top (like the YouTube app); details scroll below it.
    var page: some View {
        VStack(spacing: 0) {
            Color.black.aspectRatio(16 / 9, contentMode: .fit)
                .anchorPreference(key: PlayerSlot.self, value: .bounds) { $0 }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let error {
                        ErrorText(error) { await retry() }.frame(maxWidth: .infinity)
                    } else if let d = detail {
                        info(d).padding(.horizontal)
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding()
                    }
                }
                .padding(.top, 14)
            }
        }
    }

    // MARK: Info, like FreeTube's watch page

    @ViewBuilder func info(_ d: VideoDetail) -> some View {
        Text(d.video.title).font(.title3.bold())
        Text([d.viewCount, d.date].filter { !$0.isEmpty }.joined(separator: " • "))
            .font(.subheadline).foregroundStyle(.secondary)

        HStack(spacing: 12) {
            NavigationLink(value: Route.channel(id: d.channel.id, name: d.channel.name)) {
                HStack(spacing: 10) {
                    RemoteImage(url: d.channel.avatar).frame(width: 44, height: 44).clipShape(Circle())
                    VStack(alignment: .leading) {
                        Text(d.channel.name).font(.headline)
                        if let s = d.channel.subscribers { Text(s).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            .buttonStyle(.plain)
            Spacer()
            SubscribeButton(channel: d.channel)
        }

        HStack {
            Menu { SaveMenu(video: merged(d)) } label: { Label("Save", systemImage: "bookmark") }
            Spacer()
            ShareLink(item: video.youtubeURL) { Label("Share", systemImage: "square.and.arrow.up") }
        }
        .buttonStyle(.bordered)

        if !d.description.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(linkified(d.description)).font(.callout).lineLimit(showDescription ? nil : 3).textSelection(.enabled)
                Button(showDescription ? "Show less" : "Show more") { showDescription.toggle() }.font(.caption.bold())
            }
            .padding(12)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        }

        commentsSection

        if !d.related.isEmpty {
            Text("Up Next").font(.headline).padding(.top, 8)
            ItemGrid(items: d.related.map(Item.video)).padding(-16)
        }
    }

    @ViewBuilder var commentsSection: some View {
        if let comments {
            Text("Comments").font(.headline)
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(comments.items) { c in
                    HStack(alignment: .top, spacing: 10) {
                        RemoteImage(url: c.avatar).frame(width: 32, height: 32).clipShape(Circle())
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(c.author)  ").font(.caption.bold()) + Text(c.published).font(.caption).foregroundColor(.secondary)
                            Text(c.text).font(.callout).textSelection(.enabled)
                            HStack(spacing: 14) {
                                if !c.likes.isEmpty { Label(c.likes, systemImage: "hand.thumbsup") }
                                if !c.replies.isEmpty, c.replies != "0" { Label("\(c.replies) replies", systemImage: "bubble.left") }
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .task { if c.id == comments.items.last?.id { await comments.next() } }
                }
            }
            if comments.loading { ProgressView().frame(maxWidth: .infinity) }
            if let e = comments.error { Text(e).font(.caption).foregroundStyle(.red) }
            if comments.done, comments.items.isEmpty, comments.error == nil { Text("Comments are turned off").foregroundStyle(.secondary) }
        } else {
            Button("Click to view comments") {
                let id = video.id
                let pager = Pager<Comment> { _, cont in try await Settings.api.call { try await $0.comments(videoId: id, continuation: cont) } }
                comments = pager
                Task { await pager.next() }
            }
            .buttonStyle(.bordered)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: Loading

    /// Card data (duration, thumbnail) from the list we came from, filled in from the watch page and player.
    func merged(_ d: VideoDetail) -> Video {
        var v = video
        if v.title.isEmpty { v.title = d.video.title }
        if v.author.isEmpty { v.author = d.video.author; v.authorId = d.video.authorId }
        if v.lengthText == nil, duration > 0, !d.video.isLive { v.lengthText = Invidious.duration(Int(duration)) }
        return v
    }

    static let logger = Logger(subsystem: "com.blackout.FreeTube", category: "playback")

    /// Timestamped line in the on-screen log, mirrored to the device log (idevicesyslog | grep FreeTube).
    func note(_ s: String) {
        log.append("\(Date.now.formatted(.dateTime.hour().minute().second())) \(s)")
        Self.logger.notice("\(s, privacy: .public)")
        LogFile.append(s, video: video.id)
    }

    func fail(_ s: String) {
        note("FAILED: " + s)
        showLog = true
    }

    func retry() async {
        error = nil; detail = nil; showLog = false
        await load()
    }

    func load() async {
        let id = video.id
        player.onMessage = { handle($0) }
        await player.start()
        // Same video still in the player (rebuilt view, or back from a pushed channel): keep it playing as is.
        if player.videoId != id {
            note("video \(id) | metadata via \(Settings.d.string(forKey: "backend") ?? "local"), iOS \(UIDevice.current.systemVersion)")
            let resume = library.progress(id)
            player.load(videoId: id, start: resume > 10 ? resume : 0, invidious: Settings.instance)
        }
        guard detail == nil else { return }  // returning from a pushed view

        async let segments: [SponsorBlock.Segment] = sponsorBlock ? SponsorBlock.segments(id) : []
        do {
            detail = try await Settings.api.call(log: { l in DispatchQueue.main.async { note(l) } }) { try await $0.video(id) }
        } catch is CancellationError {
            return
        } catch {
            note("metadata failed: \(Net.describe(error))")
            self.error = error.localizedDescription
        }
        let segs = await segments
        if !segs.isEmpty { player.setSegments(segs) }
    }

    /// Messages from the web player (Web/src/main.ts `post`).
    func handle(_ m: [String: Any]) {
        let msg = m["msg"] as? String ?? ""
        switch m["type"] as? String {
        case "log": note("js \(m["level"] as? String ?? ""): \(msg)")
        case "error": fail("player: \(msg)")
        case "loaded":
            if let d = m["duration"] as? Double, d.isFinite, d > 0 { duration = d }
            note("loaded \"\(m["title"] as? String ?? "")\" \(Int(duration))s live \(m["isLive"] as? Bool ?? false)")
            if let d = detail { library.recordWatch(merged(d)) } else { library.recordWatch(video) }
        case "playing": note("playing")
        case "time":
            if let t = m["t"] as? Double, t.isFinite { position = t }
            if let d = m["duration"] as? Double, d > 0, d.isFinite { duration = d }
            library.setProgress(video.id, position)
        case "skipped":
            skipped = m["category"] as? String
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { skipped = nil }
        case "ended": note("ended")
        case "blocked":
            note("YouTube bot check: \(m["reason"] as? String ?? "")")
            blocked = (m["fallback"] as? Bool ?? false)
                ? "YouTube is blocking your IP address (bot check). Playing through your Invidious instance instead."
                : "YouTube is blocking your IP address (bot check). Set an Invidious instance in Settings to play anyway, or try another network."
            let shown = blocked
            DispatchQueue.main.asyncAfter(deadline: .now() + 12) { if blocked == shown { blocked = nil } }
        case "seek":
            // Repeated double taps add up, like YouTube.
            let d = m["delta"] as? Double ?? 0
            seekFlash = (seekFlash.map { ($0 < 0) == (d < 0) ? $0 : 0 } ?? 0) + d
            let shown = seekFlash
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { if seekFlash == shown { seekFlash = nil } }
        default: break
        }
    }

    func linkified(_ s: String) -> AttributedString {
        var a = AttributedString(s)
        guard let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return a }
        for m in det.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            if let r = Range(m.range, in: s), let ar = Range(r, in: a) { a[ar].link = m.url }
        }
        return a
    }
}

struct LogOverlay: View {
    let lines: [String]
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Playback log").font(.caption.bold())
                Spacer()
                Button("Copy") { UIPasteboard.general.string = lines.joined(separator: "\n") }
                Button { close() } label: { Image(systemName: "xmark") }
            }
            .font(.caption).padding(8)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { i, l in
                            Text(l).foregroundStyle(l.contains("FAILED") || l.contains("failed") || l.contains("error") ? .red : .white).id(i)
                        }
                    }
                    .font(.system(size: 10, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8).padding(.bottom, 8)
                }
                .onChange(of: lines.count) { proxy.scrollTo(lines.count - 1, anchor: .bottom) }
            }
        }
        .foregroundStyle(.white)
        .background(.black.opacity(0.88))
    }
}

// MARK: - SponsorBlock (k-anonymous: only the first 4 hex chars of the video id's SHA-256 leave the device)

enum SponsorBlock {
    struct Segment { let start: Double, end: Double, category: String }

    static func segments(_ id: String) async -> [Segment] {
        let hash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        var c = URLComponents(string: "https://sponsor.ajay.app/api/skipSegments/" + hash.prefix(4))!
        c.queryItems = [URLQueryItem(name: "categories", value: #"["sponsor","selfpromo","interaction"]"#)]
        guard let r = try? await Net.session.data(from: c.url!),
              let list = try? JSONSerialization.jsonObject(with: r.0) as? [[String: Any]],
              let mine = list.first(where: { $0["videoID"] as? String == id })?["segments"] as? [[String: Any]]
        else { return [] }
        return mine.compactMap { s in
            guard let seg = s["segment"] as? [Double], seg.count == 2 else { return nil }
            return Segment(start: seg[0], end: seg[1], category: s["category"] as? String ?? "segment")
        }
    }
}
