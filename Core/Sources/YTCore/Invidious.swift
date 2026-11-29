import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Invidious REST API (https://docs.invidious.io/api/), for metadata as FreeTube does: either the preferred
/// backend or the fallback. Playback always goes through the web player.
public struct Invidious: Backend {
    public let base: URL
    public init(base: URL) { self.base = base }

    func get(_ path: String, _ query: [String: String?] = [:]) async throws -> Any {
        var c = URLComponents(url: base.appendingPathComponent("api/v1/" + path), resolvingAgainstBaseURL: false)!
        let q = query.compactMap { k, v in v.map { URLQueryItem(name: k, value: $0) } }
        if !q.isEmpty { c.queryItems = q }
        return try JSONSerialization.jsonObject(with: try await Net.get(c.url!))
    }

    func abs(_ s: String?) -> URL? { s.flatMap { URL(string: $0, relativeTo: base)?.absoluteURL } }

    static func video(_ d: J) -> Video? {
        guard let id = d["videoId"] as? String else { return nil }
        let secs = d["lengthSeconds"] as? Int ?? 0
        let live = d["liveNow"] as? Bool ?? false
        return Video(id: id, title: d["title"] as? String ?? "", author: d["author"] as? String ?? "",
                     authorId: d["authorId"] as? String ?? "",
                     lengthText: live || secs == 0 ? nil : duration(secs),
                     viewsText: d["viewCountText"] as? String ?? (d["viewCount"] as? Int).map { "\($0) views" },
                     publishedText: d["publishedText"] as? String,
                     published: (d["published"] as? Double).map { Date(timeIntervalSince1970: $0) }, isLive: live)
    }

    public static func duration(_ s: Int) -> String {
        s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    func thumb(_ o: Any?) -> URL? {
        let list = o as? [J] ?? []
        return abs((list.first { ($0["width"] as? Int ?? 0) >= 100 } ?? list.last)?["url"] as? String)
    }

    // MARK: Backend

    public func search(_ query: String, continuation: String?) async throws -> Page<Item> {
        let page = Int(continuation ?? "1") ?? 1
        let r = try await get("search", ["q": query, "page": String(page)]) as? [J] ?? []
        let items: [Item] = r.compactMap { d in
            switch d["type"] as? String {
            case "video": return Self.video(d).map(Item.video)
            case "channel":
                return .channel(Channel(id: d["authorId"] as? String ?? "", name: d["author"] as? String ?? "",
                                        avatar: thumb(d["authorThumbnails"]),
                                        subscribers: (d["subCount"] as? Int).map { "\($0) subscribers" }))
            case "playlist":
                return .playlist(PlaylistRef(id: d["playlistId"] as? String ?? "", title: d["title"] as? String ?? "",
                                             author: d["author"] as? String ?? "",
                                             countText: (d["videoCount"] as? Int).map { "\($0) videos" },
                                             thumbnail: abs(d["playlistThumbnail"] as? String)))
            default: return nil
            }
        }
        return Page(items: items, continuation: items.isEmpty ? nil : String(page + 1))
    }

    public func video(_ id: String) async throws -> VideoDetail {
        guard let d = try await get("videos/" + id) as? J, let video = Self.video(d) else {
            throw YTError.parse("video")
        }
        let related = (d["recommendedVideos"] as? [J] ?? []).compactMap(Self.video)
        return VideoDetail(video: video, description: d["description"] as? String ?? "",
                           viewCount: (d["viewCount"] as? Int).map { "\($0.formatted()) views" } ?? "",
                           date: d["publishedText"] as? String ?? "",
                           channel: Channel(id: video.authorId, name: video.author, avatar: thumb(d["authorThumbnails"]),
                                            subscribers: (d["subCountText"] as? String).map { "\($0) subscribers" }),
                           related: related)
    }

    public func comments(videoId: String, continuation: String?) async throws -> Page<Comment> {
        let r = try await get("comments/" + videoId, ["continuation": continuation]) as? J ?? [:]
        let items = (r["comments"] as? [J] ?? []).map { c in
            Comment(id: c["commentId"] as? String ?? UUID().uuidString, author: c["author"] as? String ?? "",
                    avatar: thumb(c["authorThumbnails"]), text: c["content"] as? String ?? "",
                    published: c["publishedText"] as? String ?? "", likes: (c["likeCount"] as? Int).map(String.init) ?? "",
                    replies: (dig(c, "replies", "replyCount") as? Int).map(String.init) ?? "")
        }
        return Page(items: items, continuation: r["continuation"] as? String)
    }

    public func channel(_ id: String) async throws -> (Channel, Page<Video>) {
        async let info = get("channels/" + id)
        let videos = try await channelVideosPage(id, continuation: nil)
        let d = try await info as? J ?? [:]
        let ch = Channel(id: id, name: d["author"] as? String ?? "", avatar: thumb(d["authorThumbnails"]),
                         subscribers: (d["subCount"] as? Int).map { "\($0.formatted()) subscribers" })
        return (ch, videos)
    }

    public func channelVideos(_ id: String, continuation: String) async throws -> Page<Video> {
        try await channelVideosPage(id, continuation: continuation)
    }

    func channelVideosPage(_ id: String, continuation: String?) async throws -> Page<Video> {
        let r = try await get("channels/\(id)/videos", ["continuation": continuation]) as? J ?? [:]
        return Page(items: (r["videos"] as? [J] ?? []).compactMap(Self.video), continuation: r["continuation"] as? String)
    }

    public func playlist(_ id: String, continuation: String?) async throws -> (String, Page<Video>) {
        let page = Int(continuation ?? "1") ?? 1
        let r = try await get("playlists/" + id, ["page": String(page)]) as? J ?? [:]
        let videos = (r["videos"] as? [J] ?? []).compactMap(Self.video)
        return (r["title"] as? String ?? "", Page(items: videos, continuation: videos.isEmpty ? nil : String(page + 1)))
    }
}
