import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Models

public struct Video: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var author: String = ""
    public var authorId: String = ""
    public var lengthText: String? = nil
    public var viewsText: String? = nil
    public var publishedText: String? = nil
    public var published: Date? = nil
    public var isLive = false
    /// Known Shorts (from the RSS feed's /shorts/ link); nil when the source does not say. Optional so library
    /// data saved before this field existed still decodes.
    public var isShort: Bool? = nil

    public init(id: String, title: String, author: String = "", authorId: String = "", lengthText: String? = nil,
                viewsText: String? = nil, publishedText: String? = nil, published: Date? = nil, isLive: Bool = false,
                isShort: Bool? = nil) {
        self.id = id; self.title = title; self.author = author; self.authorId = authorId; self.lengthText = lengthText
        self.viewsText = viewsText; self.publishedText = publishedText; self.published = published; self.isLive = isLive
        self.isShort = isShort
    }

    public var thumbnail: URL { URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg")! }
    public var youtubeURL: URL { URL(string: "https://www.youtube.com/watch?v=\(id)")! }
}

public struct Channel: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var avatar: URL? = nil
    public var subscribers: String? = nil
    public init(id: String, name: String, avatar: URL? = nil, subscribers: String? = nil) {
        self.id = id; self.name = name; self.avatar = avatar; self.subscribers = subscribers
    }
}

public struct PlaylistRef: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var author: String = ""
    public var countText: String? = nil
    public var thumbnail: URL? = nil
}

public enum Item: Hashable, Identifiable, Sendable {
    case video(Video), channel(Channel), playlist(PlaylistRef)
    public var id: String {
        switch self { case .video(let v): "v" + v.id; case .channel(let c): "c" + c.id; case .playlist(let p): "p" + p.id }
    }
}

public struct Page<T: Sendable>: Sendable {
    public var items: [T]
    public var continuation: String?
    public init(items: [T], continuation: String?) { self.items = items; self.continuation = continuation }
}

public struct Comment: Hashable, Identifiable, Sendable {
    public var id: String
    public var author: String
    public var avatar: URL?
    public var text: String
    public var published: String
    public var likes: String
    public var replies: String
}

public struct VideoDetail: Sendable {
    public var video: Video
    public var description: String
    public var viewCount: String
    public var date: String
    public var channel: Channel
    public var related: [Video]
}

public enum YTError: LocalizedError {
    case http(Int, String), unplayable(String), parse(String)
    public var errorDescription: String? {
        switch self {
        case .http(let c, let u): "HTTP \(c) from \(u)"
        case .unplayable(let r): "Video unavailable: \(r)"
        case .parse(let w): "Could not read \(w)"
        }
    }
}

// MARK: - Backend

public protocol Backend: Sendable {
    func search(_ query: String, continuation: String?) async throws -> Page<Item>
    func video(_ id: String) async throws -> VideoDetail
    func comments(videoId: String, continuation: String?) async throws -> Page<Comment>
    func channel(_ id: String) async throws -> (Channel, Page<Video>)
    func channelVideos(_ id: String, continuation: String) async throws -> Page<Video>
    func playlist(_ id: String, continuation: String?) async throws -> (String, Page<Video>)
}

/// Tries the preferred backend, then the fallback (FreeTube's "fallback to non-preferred backend on failure").
/// ponytail: continuation tokens are backend-specific, so a fallback on page 2+ fails too; fine since page 1 already worked.
public struct API: Sendable {
    public let primary: any Backend
    public let fallback: (any Backend)?
    public init(primary: any Backend, fallback: (any Backend)?) { self.primary = primary; self.fallback = fallback }

    /// `log` gets one line per attempt, with the full error, for on-screen diagnostics.
    public func call<T>(log: ((String) -> Void)? = nil, _ f: (any Backend) async throws -> T) async throws -> T {
        do {
            log?("\(primary.name): trying")
            let r = try await f(primary)
            log?("\(primary.name): ok")
            return r
        } catch {
            log?("\(primary.name) failed: \(Net.describe(error))")
            guard let fallback, !(error is CancellationError) else { throw error }
            log?("\(fallback.name): trying (fallback)")
            do {
                let r = try await f(fallback)
                log?("\(fallback.name): ok")
                return r
            } catch {
                log?("\(fallback.name) failed: \(Net.describe(error))")
                throw error
            }
        }
    }
}

extension Backend {
    public var name: String { String(describing: Self.self) }
}

// MARK: - Networking (no cookies, no cache on disk, no visitor ids)

public enum Net {
    public static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        c.urlCache = URLCache(memoryCapacity: 20_000_000, diskCapacity: 0, diskPath: nil)
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()

    /// When set (Invidious base URL), image URLs are rewritten to go through that instance instead of Google.
    nonisolated(unsafe) public static var imageProxy: String?

    public static func proxied(_ url: URL?) -> URL? {
        guard let url, let base = imageProxy?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) else { return url }
        var s = url.absoluteString
        if s.hasPrefix("//") { s = "https:" + s }
        for (google, path) in [("https://i.ytimg.com", ""), ("https://i9.ytimg.com", ""),
                               ("https://yt3.ggpht.com", "/ggpht"), ("https://yt3.googleusercontent.com", "/ggpht")]
        where s.hasPrefix(google) {
            return URL(string: base + path + s.dropFirst(google.count))
        }
        return url
    }

    static func get(_ url: URL, headers: [String: String] = [:]) async throws -> Data {
        var req = URLRequest(url: url)
        headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        return try await send(req)
    }

    static func send(_ req: URLRequest) async throws -> Data {
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let body = String(decoding: data.prefix(300), as: UTF8.self).replacingOccurrences(of: "\n", with: " ")
            throw YTError.http(code, "\(req.url?.host ?? "?")\(req.url?.path ?? "") — \(body)")
        }
        return data
    }

    /// Error text with domain, code and underlying errors, for logs.
    public static func describe(_ error: Error) -> String {
        if let e = error as? YTError { return e.localizedDescription }
        var parts: [String] = []
        var cur: NSError? = error as NSError
        while let e = cur {
            parts.append("\(e.domain) \(e.code): \(e.localizedDescription)" + (e.localizedFailureReason.map { " (\($0))" } ?? ""))
            cur = e.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return parts.joined(separator: " ← ")
    }

    static func json(_ data: Data) throws -> [String: Any] {
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw YTError.parse("JSON") }
        return o
    }
}

// MARK: - Loose JSON helpers (InnerTube layouts shift constantly; walk instead of fixed paths)

typealias J = [String: Any]

/// Depth-first walk. `visit` returns true to descend into that value.
func walk(_ o: Any?, _ visit: (String, Any) -> Bool) {
    if let d = o as? J {
        for (k, v) in d where visit(k, v) { walk(v, visit) }
    } else if let a = o as? [Any] {
        for v in a { walk(v, visit) }
    }
}

func all(_ key: String, in o: Any?, skip: Set<String> = []) -> [Any] {
    var out: [Any] = []
    walk(o) { k, v in
        if k == key { out.append(v); return false }
        return !skip.contains(k)
    }
    return out
}

func first(_ key: String, in o: Any?) -> Any? { all(key, in: o).first }

func dig(_ o: Any?, _ path: String...) -> Any? {
    path.reduce(o) { cur, k in
        if let i = Int(k), let a = cur as? [Any] { return a.indices.contains(i) ? a[i] : nil }
        return (cur as? J)?[k]
    }
}

/// simpleText / runs / content / plain string.
func text(_ o: Any?) -> String? {
    if let s = o as? String { return s }
    guard let d = o as? J else { return nil }
    if let s = d["simpleText"] as? String { return s }
    if let s = d["content"] as? String { return s }
    if let runs = d["runs"] as? [J] { return runs.compactMap { $0["text"] as? String }.joined() }
    return nil
}

func lastThumb(_ o: Any?) -> URL? {
    guard var s = ((o as? J)?["thumbnails"] as? [J])?.last?["url"] as? String else { return nil }
    if s.hasPrefix("//") { s = "https:" + s }
    return URL(string: s)
}
