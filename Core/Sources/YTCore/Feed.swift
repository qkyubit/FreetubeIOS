import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Subscription feed from per-channel RSS, like FreeTube's default. No account, no API key.
/// `base` is https://www.youtube.com, or an Invidious instance (`/feed/channel/<id>`) to keep the list away from Google.
public enum Feed {
    public static func latest(channels: [String], invidious: URL? = nil) async -> [Video] {
        await withTaskGroup(of: [Video].self) { group in
            for id in channels {
                group.addTask {
                    // `_` busts YouTube's CDN copy (max-age=900), so a refresh sees uploads from the last 15 minutes.
                    let url = invidious.map { $0.appendingPathComponent("feed/channel/" + id) }
                        ?? URL(string: "https://www.youtube.com/feeds/videos.xml?channel_id=\(id)&_=\(Int(Date().timeIntervalSince1970))")!
                    // YouTube's RSS endpoint intermittently 404s/500s; one retry clears most of it.
                    // The feed says max-age=900; skip the local cache so a refresh shows new uploads.
                    var req = URLRequest(url: url)
                    req.cachePolicy = .reloadIgnoringLocalCacheData
                    for attempt in 0..<2 {
                        if let data = try? await Net.send(req) { return parse(data) }
                        if attempt == 0 { try? await Task.sleep(nanoseconds: 700_000_000) }
                    }
                    return []
                }
            }
            var all: [Video] = []
            var seen = Set<String>()
            for await v in group { all += v.filter { seen.insert($0.id).inserted } }
            return all.sorted { ($0.published ?? .distantPast) > ($1.published ?? .distantPast) }
        }
    }

    /// Keeps the order (newest first) but never shows one channel more than `maxRun` times in a row: the next
    /// video from another channel moves up instead. Runs stay only when nothing else is left.
    /// ponytail: O(n²) scan, fine for a few thousand feed items.
    public static func mixChannels(_ videos: [Video], maxRun: Int = 2) -> [Video] {
        var rest = videos, out: [Video] = []
        out.reserveCapacity(videos.count)
        while !rest.isEmpty {
            let run = out.suffix(maxRun)
            let blocked = run.count == maxRun && Set(run.map(\.authorId)).count == 1 ? run.first?.authorId : nil
            let i = rest.firstIndex { $0.authorId != blocked } ?? 0
            out.append(rest.remove(at: i))
        }
        return out
    }

    /// Different order on each refresh: the `keepTop` newest stay first, the rest of the last `days` days is
    /// shuffled, older videos follow newest-first. Expects `videos` sorted newest first.
    public static func shuffleRecent(_ videos: [Video], keepTop: Int = 3, days: Double = 7, now: Date = .now) -> [Video] {
        let cutoff = now.addingTimeInterval(-days * 86_400)
        let top = videos.prefix(keepTop)
        let rest = videos.dropFirst(keepTop)
        let recent = rest.filter { ($0.published ?? .distantPast) >= cutoff }
        let older = rest.filter { ($0.published ?? .distantPast) < cutoff }
        return Array(top) + recent.shuffled() + older
    }

    public static func parse(_ data: Data) -> [Video] {
        let p = RSS()
        let x = XMLParser(data: data)
        x.delegate = p
        _ = x.parse()
        return p.videos
    }

    final class RSS: NSObject, XMLParserDelegate {
        var videos: [Video] = []
        var cur: [String: String]?
        var buf = ""
        let iso = ISO8601DateFormatter()

        func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName q: String?, attributes a: [String: String]) {
            buf = ""
            if e == "entry" { cur = [:] }
            if e == "media:statistics", let v = a["views"] { cur?["views"] = v }
            if e == "link", a["rel"] == "alternate", let h = a["href"] { cur?["href"] = h }
        }
        func parser(_ p: XMLParser, foundCharacters s: String) { buf += s }
        func parser(_ p: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName q: String?) {
            if e == "entry", let c = cur, let id = c["yt:videoId"] {
                let date = c["published"].flatMap(iso.date(from:))
                videos.append(Video(id: id, title: c["title"] ?? "", author: c["name"] ?? "", authorId: c["yt:channelId"] ?? "",
                                    viewsText: c["views"].flatMap(Int.init).map { "\($0.formatted()) views" },
                                    published: date, isShort: c["href"].map { $0.contains("/shorts/") }))
                cur = nil
            } else if cur != nil, cur?[e] == nil {
                cur?[e] = buf.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
    }
}

/// Reads subscription exports from FreeTube (.db / profiles JSON), NewPipe (JSON) and YouTube Takeout (CSV).
public enum Importer {
    public static func subscriptions(_ data: Data) -> [Channel] {
        guard let s = String(data: data, encoding: .utf8) else { return [] }
        var out: [Channel] = []
        // FreeTube: one JSON object per line, each profile has "subscriptions": [{id, name, thumbnail}]. NewPipe: one JSON doc.
        for line in s.split(whereSeparator: \.isNewline) {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else { continue }
            for sub in all("subscriptions", in: o).compactMap({ $0 as? [J] }).joined() {
                if let id = sub["id"] as? String {
                    out.append(Channel(id: id, name: sub["name"] as? String ?? id,
                                       avatar: (sub["thumbnail"] as? String).flatMap(URL.init(string:))))
                } else if let url = sub["url"] as? String, let id = url.components(separatedBy: "/channel/").last, id.hasPrefix("UC") {
                    out.append(Channel(id: id, name: sub["name"] as? String ?? id))
                }
            }
        }
        if out.isEmpty {  // Takeout CSV: Channel Id,Channel Url,Channel Title
            for line in s.split(whereSeparator: \.isNewline).dropFirst() {
                let cols = line.split(separator: ",", maxSplits: 2).map(String.init)
                if cols.count == 3, cols[0].hasPrefix("UC") { out.append(Channel(id: cols[0], name: cols[2])) }
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.id).inserted }
    }
}
