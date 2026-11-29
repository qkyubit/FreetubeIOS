import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Talks to YouTube's private InnerTube API directly (WEB client), the way FreeTube's "Local API" does:
/// search, watch-page metadata, related, comments, channels, playlists. Streaming lives in the web player.
/// Never sent: cookies, visitorData, clickTrackingParams, playback stats pings. Ad renderers are ignored by the parser.
public struct InnerTube: Backend {
    struct Client: Sendable {
        let name: String, version: String, id: Int, userAgent: String
        let extra: [String: String]
    }

    static let web = Client(
        name: "WEB", version: "2.20251120.01.00", id: 1,
        userAgent: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
        extra: [:])
    public init() {}

    func post(_ endpoint: String, _ body: J, client: Client = web) async throws -> J {
        var req = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(client.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue(String(client.id), forHTTPHeaderField: "X-Youtube-Client-Name")
        req.setValue(client.version, forHTTPHeaderField: "X-Youtube-Client-Version")
        var ctx: [String: String] = ["clientName": client.name, "clientVersion": client.version, "hl": "en", "gl": "US"]
        ctx.merge(client.extra) { a, _ in a }
        var b = body
        b["context"] = ["client": ctx]
        req.httpBody = try JSONSerialization.data(withJSONObject: b)
        return try Net.json(try await Net.send(req))
    }

    // MARK: Backend

    public func search(_ query: String, continuation: String?) async throws -> Page<Item> {
        let r = try await post("search", continuation.map { ["continuation": $0] } ?? ["query": query])
        return Page(items: Self.items(in: r), continuation: Self.continuation(in: r))
    }

    /// Watch-page metadata only. Playback happens in the web player (App/Player), which makes its own
    /// player request with a BotGuard PO token and streams over SABR, as FreeTube does.
    public func video(_ id: String) async throws -> VideoDetail {
        let n = try await post("next", ["videoId": id])
        let primary = first("videoPrimaryInfoRenderer", in: n)
        let secondary = first("videoSecondaryInfoRenderer", in: n)
        let owner = first("videoOwnerRenderer", in: n)
        guard primary != nil else { throw YTError.unplayable(text(first("reason", in: n)) ?? "no watch page for \(id)") }
        let views = dig(primary, "viewCount", "videoViewCountRenderer")
        let video = Video(id: id, title: text(dig(primary, "title")) ?? "", author: text(dig(owner, "title")) ?? "",
                          authorId: first("browseId", in: dig(owner, "navigationEndpoint")) as? String ?? "",
                          publishedText: text(dig(primary, "dateText")), isLive: dig(views, "isLive") as? Bool ?? false)
        let channel = Channel(id: video.authorId, name: video.author, avatar: lastThumb(dig(owner, "thumbnail")),
                              subscribers: text(dig(owner, "subscriberCountText")))
        let related = Self.items(in: dig(n, "contents", "twoColumnWatchNextResults", "secondaryResults"))
            .compactMap { if case .video(let v) = $0 { v } else { nil } }
        return VideoDetail(video: video, description: text(dig(secondary, "attributedDescription")) ?? "",
                           viewCount: text(dig(views, "viewCount")) ?? "", date: video.publishedText ?? "",
                           channel: channel, related: related)
    }

    public func comments(videoId: String, continuation: String?) async throws -> Page<Comment> {
        var token = continuation
        if token == nil {
            let n = try await post("next", ["videoId": videoId])
            let sections = all("itemSectionRenderer", in: dig(n, "contents", "twoColumnWatchNextResults", "results"))
            let section = sections.first { (($0 as? J)?["sectionIdentifier"] as? String) == "comment-item-section" }
            token = Self.continuation(in: section)
        }
        guard let token else { return Page(items: [], continuation: nil) }  // comments disabled
        let r = try await post("next", ["continuation": token])
        let comments: [Comment] = all("commentEntityPayload", in: r).compactMap {
            guard let c = $0 as? J, let id = dig(c, "properties", "commentId") as? String else { return nil }
            return Comment(id: id,
                           author: dig(c, "author", "displayName") as? String ?? "",
                           avatar: (dig(c, "author", "avatarThumbnailUrl") as? String).flatMap(URL.init(string:)),
                           text: dig(c, "properties", "content", "content") as? String ?? "",
                           published: dig(c, "properties", "publishedTime") as? String ?? "",
                           likes: dig(c, "toolbar", "likeCountNotliked") as? String ?? "",
                           replies: dig(c, "toolbar", "replyCount") as? String ?? "")
        }
        return Page(items: comments, continuation: Self.continuation(in: r, skip: ["commentThreadRenderer"]))
    }

    public func channel(_ id: String) async throws -> (Channel, Page<Video>) {
        async let about = post("browse", ["browseId": id])
        let r = try await post("browse", ["browseId": id, "params": "EgZ2aWRlb3PyBgQKAjoA"])  // "Videos" tab
        let a = try await about
        let meta = dig(a, "metadata", "channelMetadataRenderer")
        let header = first("pageHeaderViewModel", in: a)
        let rows = (all("metadataParts", in: header) as? [[J]] ?? []).flatMap { $0 }.compactMap { text($0["text"]) }
        let ch = Channel(id: id, name: dig(meta, "title") as? String ?? "", avatar: lastThumb(dig(meta, "avatar")),
                         subscribers: rows.first { $0.contains("subscriber") })
        var videos = Self.videos(in: r)
        for i in videos.indices where videos[i].authorId.isEmpty { videos[i].author = ch.name; videos[i].authorId = id }
        return (ch, Page(items: videos, continuation: Self.continuation(in: r)))
    }

    public func channelVideos(_ id: String, continuation: String) async throws -> Page<Video> {
        let r = try await post("browse", ["continuation": continuation])
        return Page(items: Self.videos(in: r), continuation: Self.continuation(in: r))
    }

    public func playlist(_ id: String, continuation: String?) async throws -> (String, Page<Video>) {
        let r = try await post("browse", continuation.map { ["continuation": $0] } ?? ["browseId": "VL" + id])
        let title = text(dig(first("pageHeaderViewModel", in: r), "title")) ?? dig(r, "metadata", "playlistMetadataRenderer", "title") as? String ?? ""
        return (title, Page(items: Self.videos(in: r), continuation: Self.continuation(in: r)))
    }

    // MARK: Parsing

    static func videos(in o: Any?) -> [Video] { items(in: o).compactMap { if case .video(let v) = $0 { v } else { nil } } }

    /// Collects every known content renderer anywhere in the response. Anything else (ads, promos, shorts shelves) is ignored.
    static func items(in o: Any?) -> [Item] {
        var out: [Item] = [], seen = Set<String>()
        walk(o) { key, value in
            guard let d = value as? J else { return true }
            let item: Item?
            switch key {
            case "videoRenderer", "compactVideoRenderer", "gridVideoRenderer", "playlistVideoRenderer": item = classicVideo(d).map(Item.video)
            case "lockupViewModel": item = lockup(d)
            case "channelRenderer": item = classicChannel(d).map(Item.channel)
            case "playlistRenderer": item = classicPlaylist(d).map(Item.playlist)
            default: return !dialogs.contains(key)
            }
            if let item, seen.insert(item.id).inserted { out.append(item) }
            return false
        }
        return out
    }

    /// Next-page token: the last continuationItemRenderer outside `skip` (e.g. comment reply threads).
    /// Channel headers embed "About" dialogs with their own continuations; never follow those.
    static let dialogs: Set<String> = ["showEngagementPanelEndpoint", "engagementPanels"]

    static func continuation(in o: Any?, skip: Set<String> = []) -> String? {
        all("continuationItemRenderer", in: o, skip: skip.union(dialogs))
            .compactMap { (first("continuationCommand", in: $0) as? J)?["token"] as? String }.last
    }

    static func classicVideo(_ d: J) -> Video? {
        guard let id = d["videoId"] as? String else { return nil }
        let owner = d["ownerText"] ?? d["shortBylineText"] ?? d["longBylineText"]
        let badges = (d["badges"] as? [J] ?? []).compactMap { dig($0, "metadataBadgeRenderer", "label") as? String }
        let views = text(d["shortViewCountText"]) ?? text(d["viewCountText"])
        let length = text(d["lengthText"])
        return Video(id: id, title: text(d["title"]) ?? "", author: text(owner) ?? "",
                     authorId: (first("browseId", in: owner) as? String) ?? "",
                     lengthText: length, viewsText: views,
                     publishedText: text(d["publishedTimeText"]) ?? (dig(d, "videoInfo").flatMap(text)),
                     isLive: badges.contains { $0.uppercased().contains("LIVE") } || (length == nil && views?.contains("watching") == true))
    }

    static func lockup(_ d: J) -> Item? {
        guard let id = d["contentId"] as? String else { return nil }
        let meta = dig(d, "metadata", "lockupMetadataViewModel")
        let title = text(dig(meta, "title")) ?? ""
        let badge = all("thumbnailBadgeViewModel", in: d["contentImage"]).first as? J
        let badgeText = badge?["text"] as? String
        let rows: [[String]] = (all("metadataRows", in: meta).first as? [J] ?? []).map {
            ($0["metadataParts"] as? [J] ?? []).compactMap { text($0["text"]) }
        }
        let authorId = all("browseId", in: meta).compactMap { $0 as? String }.first { $0.hasPrefix("UC") } ?? ""
        switch d["contentType"] as? String {
        case "LOCKUP_CONTENT_TYPE_VIDEO":
            // Rows: [channel], [views, age] — or just [views, age] on channel pages.
            let author = rows.count >= 2 ? rows[0].joined(separator: " ") : ""
            let tail = rows.last ?? []
            let views = tail.first { !$0.contains("ago") && !$0.hasPrefix("Streamed") }
            let age = tail.first { $0.contains("ago") }
            let live = (badge?["badgeStyle"] as? String)?.contains("LIVE") == true
            return .video(Video(id: id, title: title, author: author, authorId: authorId,
                                lengthText: live ? nil : badgeText, viewsText: views, publishedText: age, isLive: live))
        case "LOCKUP_CONTENT_TYPE_PLAYLIST", "LOCKUP_CONTENT_TYPE_PODCAST":
            let thumb = (all("sources", in: d["contentImage"]).first as? [J])?.last?["url"] as? String
            return .playlist(PlaylistRef(id: id, title: title, author: rows.first?.first ?? "", countText: badgeText,
                                         thumbnail: thumb.flatMap(URL.init(string:))))
        default: return nil
        }
    }

    static func classicChannel(_ d: J) -> Channel? {
        guard let id = d["channelId"] as? String else { return nil }
        // YouTube now puts the subscriber count in videoCountText when the handle occupies subscriberCountText.
        let subs = [text(d["videoCountText"]), text(d["subscriberCountText"])].compactMap { $0 }.first { $0.contains("subscriber") }
        return Channel(id: id, name: text(d["title"]) ?? "", avatar: lastThumb(d["thumbnail"]), subscribers: subs)
    }

    static func classicPlaylist(_ d: J) -> PlaylistRef? {
        guard let id = d["playlistId"] as? String else { return nil }
        return PlaylistRef(id: id, title: text(d["title"]) ?? "", author: text(d["shortBylineText"]) ?? "",
                           countText: (d["videoCount"] as? String).map { "\($0) videos" },
                           thumbnail: lastThumb((d["thumbnails"] as? [Any])?.first))
    }
}
