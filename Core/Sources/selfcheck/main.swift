import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import YTCore

// Live smoke test against YouTube. Run: `cd Core && swift run selfcheck [invidious-url]`
var failed = false
func check(_ name: String, _ ok: Bool, _ info: String = "") {
    print(ok ? "PASS" : "FAIL", name, info)
    if !ok { failed = true }
}
func run(_ name: String, _ body: () async throws -> Void) async {
    do { try await body() } catch { check(name, false, "\(error)") }
}

let yt = InnerTube()

await run("search") {
    let p = try await yt.search("lofi hip hop", continuation: nil)
    let vids = p.items.compactMap { if case .video(let v) = $0 { v } else { nil } }
    check("search", vids.count > 5 && vids.allSatisfy { !$0.title.isEmpty }, "\(p.items.count) items")
    check("search metadata", vids.contains { $0.authorId.hasPrefix("UC") && $0.viewsText != nil }, vids.first.map { "\($0.title) | \($0.author) | \($0.viewsText ?? "-") | \($0.lengthText ?? "live")" } ?? "")
    let p2 = try await yt.search("lofi hip hop", continuation: p.continuation)
    check("search page 2", p2.items.count > 5, "\(p2.items.count) items")
}

await run("video") {
    let d = try await yt.video("dQw4w9WgXcQ")
    check("video", d.video.title.contains("Never Gonna") && d.video.author == "Rick Astley", d.video.title)
    check("description", d.description.count > 50, String(d.description.prefix(40)))
    check("related", d.related.count > 5, "\(d.related.count) related, first: \(d.related.first?.title ?? "")")
    check("channel info", d.channel.id.hasPrefix("UC") && d.channel.subscribers != nil, "\(d.channel.name) \(d.channel.subscribers ?? "")")
    check("date/views", !d.date.isEmpty && !d.viewCount.isEmpty, "\(d.date) \(d.viewCount)")
}

await run("comments") {
    let c = try await yt.comments(videoId: "dQw4w9WgXcQ", continuation: nil)
    check("comments", c.items.count > 5 && c.continuation != nil, "\(c.items.count): \(c.items.first?.text.prefix(50) ?? "")")
    let c2 = try await yt.comments(videoId: "dQw4w9WgXcQ", continuation: c.continuation)
    check("comments page 2", c2.items.count > 5 && Set(c2.items.map(\.id)).isDisjoint(with: c.items.map(\.id)), "\(c2.items.count)")
}

await run("channel") {
    let (ch, page) = try await yt.channel("UCuAXFkgsw1L7xaCfnd5JJOw")
    check("channel", ch.name == "Rick Astley" && ch.avatar != nil, "\(ch.name) \(ch.subscribers ?? "-")")
    check("channel videos", page.items.count > 10 && page.items.allSatisfy { $0.authorId == ch.id }, "\(page.items.count): \(page.items.first.map { "\($0.title) | \($0.viewsText ?? "-") | \($0.publishedText ?? "-")" } ?? "")")
    let p2 = try await yt.channelVideos(ch.id, continuation: page.continuation ?? "")
    check("channel page 2", p2.items.count > 10 && p2.items.first?.id != page.items.first?.id, "\(p2.items.count)")
}

await run("playlist") {
    let (title, p) = try await yt.playlist("PLFgquLnL59alCl_2TQvOiD5Vgm1hCaGSI", continuation: nil)
    check("playlist", !title.isEmpty && p.items.count > 10, "\(title): \(p.items.count)")
}

await run("rss") {
    let v = await Feed.latest(channels: ["UCuAXFkgsw1L7xaCfnd5JJOw", "UC4QobU6STFB0P71PMvOGN5A"])
    check("rss feed", v.count > 10 && v.first?.published != nil && Set(v.map(\.authorId)).count == 2, "\(v.count): \(v.first?.title ?? "")")
}

let freetube = """
{"name":"All Channels","subscriptions":[{"id":"UCuAXFkgsw1L7xaCfnd5JJOw","name":"Rick Astley","thumbnail":"https://yt3.ggpht.com/x"}],"_id":"allChannels"}
{"name":"Music","subscriptions":[{"id":"UCuAXFkgsw1L7xaCfnd5JJOw","name":"Rick Astley","thumbnail":""}],"_id":"x"}
"""
let rss = #"<feed><entry><yt:videoId>a</yt:videoId><title>A</title><link rel="alternate" href="https://www.youtube.com/shorts/a"/></entry><entry><yt:videoId>b</yt:videoId><title>B</title><link rel="alternate" href="https://www.youtube.com/watch?v=b"/></entry></feed>"#
let feed = ["a", "a", "a", "a", "b", "c"].enumerated().map { Video(id: "\($0.offset)", title: "", authorId: $0.element) }
check("mix channels", Feed.mixChannels(feed).map(\.authorId) == ["a", "a", "b", "a", "a", "c"], Feed.mixChannels(feed).map(\.authorId).joined())
let now = Date()
let dated = (0..<20).map { Video(id: "\($0)", title: "", published: now.addingTimeInterval(Double(-$0) * 86_400 / 2)) }  // 10 days, newest first
let shuffled = Feed.shuffleRecent(dated, now: now)
check("shuffle recent", shuffled.prefix(3).map(\.id) == ["0", "1", "2"] && shuffled.suffix(5).map(\.id) == ["15", "16", "17", "18", "19"]
      && Set(shuffled.map(\.id)) == Set(dated.map(\.id)), shuffled.map(\.id).joined(separator: ","))
check("rss shorts flag", Feed.parse(Data(rss.utf8)).map(\.isShort) == [true, false])
check("import freetube", Importer.subscriptions(Data(freetube.utf8)).map(\.id) == ["UCuAXFkgsw1L7xaCfnd5JJOw"])
let newpipe = #"{"app_version":"0.27","subscriptions":[{"service_id":0,"url":"https://www.youtube.com/channel/UC4QobU6STFB0P71PMvOGN5A","name":"jawed"}]}"#
check("import newpipe", Importer.subscriptions(Data(newpipe.utf8)).first?.name == "jawed")
let takeout = "Channel Id,Channel Url,Channel Title\nUC4QobU6STFB0P71PMvOGN5A,http://www.youtube.com/channel/UC4QobU6STFB0P71PMvOGN5A,jawed, the one\n"
check("import takeout", Importer.subscriptions(Data(takeout.utf8)).first?.name == "jawed, the one")

Net.imageProxy = "https://inv.example/"
check("image proxy", Net.proxied(URL(string: "https://yt3.ggpht.com/abc=s88"))?.absoluteString == "https://inv.example/ggpht/abc=s88")
Net.imageProxy = nil

if CommandLine.arguments.count > 1, let base = URL(string: CommandLine.arguments[1]) {
    let inv = Invidious(base: base)
    await run("invidious") {
        let s = try await inv.search("lofi", continuation: nil)
        check("invidious search", !s.items.isEmpty, "\(s.items.count)")
        let d = try await inv.video("dQw4w9WgXcQ")
        check("invidious video", !d.video.title.isEmpty, d.video.title)
    }
}

exit(failed ? 1 : 0)
