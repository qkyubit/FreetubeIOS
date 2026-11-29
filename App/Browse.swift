import SwiftUI
import YTCore

// MARK: - Navigation

enum Route: Hashable {
    case video(Video)
    case channel(id: String, name: String)
    case playlist(id: String, title: String)
    case local(LocalPlaylist.ID)
}

extension View {
    func routes() -> some View {
        navigationDestination(for: Route.self) { r in
            switch r {
            case .video(let v): WatchView(video: v)
            case .channel(let id, let name): ChannelView(id: id, name: name)
            case .playlist(let id, let title): RemotePlaylistView(id: id, title: title)
            case .local(let id): LocalPlaylistView(id: id)
            }
        }
    }
}

// MARK: - Paging

@Observable
final class Pager<T: Sendable> {
    var items: [T] = []
    var error: String?
    var loading = false
    var done = false
    var title: String?       // filled by playlist fetches
    var channel: Channel?    // filled by channel fetches
    private var continuation: String?
    private let fetch: (Pager<T>, String?) async throws -> Page<T>

    init(_ fetch: @escaping (Pager<T>, String?) async throws -> Page<T>) { self.fetch = fetch }

    @MainActor func next() async {
        guard !loading, !done else { return }
        loading = true
        defer { loading = false }
        do {
            let p = try await fetch(self, continuation)
            items += p.items
            continuation = p.continuation
            done = p.continuation == nil || p.items.isEmpty
            error = nil
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
            done = true
        }
    }

    @MainActor func reload() async {
        items = []; continuation = nil; done = false; error = nil
        await next()
    }
}

// MARK: - Images (loaded through the cookieless session, optionally proxied)

struct RemoteImage: View {
    let url: URL?
    @State private var image: UIImage?

    var body: some View {
        Rectangle().fill(.quaternary)
            .overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .clipped()
            .task(id: url) {
                guard let u = Net.proxied(url), let r = try? await Net.session.data(from: u) else { return }
                image = UIImage(data: r.0)
            }
    }
}

extension Video {
    /// "1:02:03" -> 3723
    var seconds: Double? {
        guard let t = lengthText else { return nil }
        let parts = t.split(separator: ":").compactMap { Double($0) }
        return parts.isEmpty ? nil : parts.reduce(0) { $0 * 60 + $1 }
    }

    var metaLine: String {
        [viewsText, publishedText ?? published.map { $0.formatted(.relative(presentation: .named)) }]
            .compactMap { $0 }.joined(separator: " • ")
    }
}

// MARK: - Cards (FreeTube grid layout)

struct VideoCard: View {
    let video: Video
    @Environment(Library.self) private var library

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            NavigationLink(value: Route.video(video)) {
                RemoteImage(url: video.thumbnail)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay(alignment: .bottomTrailing) { badge.padding(6) }
                    .overlay(alignment: .bottom) { watchedBar }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            NavigationLink(value: Route.video(video)) {
                Text(video.title).font(.subheadline.weight(.semibold)).lineLimit(2).multilineTextAlignment(.leading)
                    .foregroundStyle(.primary)
            }
            if !video.author.isEmpty {
                NavigationLink(value: Route.channel(id: video.authorId, name: video.author)) {
                    Text(video.author).font(.caption).foregroundStyle(.secondary)
                }
                .disabled(video.authorId.isEmpty)
            }
            Text(video.metaLine).font(.caption).foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .contextMenu { SaveMenu(video: video) }
    }

    @ViewBuilder var badge: some View {
        if video.isLive {
            Text("LIVE").font(.caption2.bold()).padding(.horizontal, 5).padding(.vertical, 2)
                .background(Color.freeTubeRed, in: RoundedRectangle(cornerRadius: 4)).foregroundStyle(.white)
        } else if let len = video.lengthText {
            Text(len).font(.caption2.bold().monospacedDigit()).padding(.horizontal, 5).padding(.vertical, 2)
                .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 4)).foregroundStyle(.white)
        }
    }

    @ViewBuilder var watchedBar: some View {
        let p = library.progress(video.id)
        if p > 0, let total = video.seconds, total > 0 {
            GeometryReader { g in
                Rectangle().fill(Color.freeTubeRed).frame(width: g.size.width * min(1, p / total), height: 3)
                    .frame(maxHeight: .infinity, alignment: .bottom)
            }
        }
    }
}

struct SaveMenu: View {
    let video: Video
    @Environment(Library.self) private var library

    var body: some View {
        ForEach(library.data.playlists) { p in
            Button {
                library.toggle(video, in: p.id)
            } label: {
                Label(library.isSaved(video.id, in: p.id) ? "Remove from \(p.name)" : "Save to \(p.name)",
                      systemImage: library.isSaved(video.id, in: p.id) ? "bookmark.slash" : "bookmark")
            }
        }
        ShareLink(item: video.youtubeURL) { Label("Share YouTube link", systemImage: "square.and.arrow.up") }
    }
}

struct ChannelCard: View {
    let channel: Channel
    var body: some View {
        NavigationLink(value: Route.channel(id: channel.id, name: channel.name)) {
            HStack(spacing: 14) {
                RemoteImage(url: channel.avatar).frame(width: 72, height: 72).clipShape(Circle())
                VStack(alignment: .leading) {
                    Text(channel.name).font(.headline)
                    if let s = channel.subscribers { Text(s).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
            }
        }
        .buttonStyle(.plain)
    }
}

struct PlaylistCard: View {
    let playlist: PlaylistRef
    var body: some View {
        NavigationLink(value: Route.playlist(id: playlist.id, title: playlist.title)) {
            VStack(alignment: .leading, spacing: 6) {
                RemoteImage(url: playlist.thumbnail)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay(alignment: .trailing) {
                        Label(playlist.countText ?? "Playlist", systemImage: "list.bullet")
                            .font(.caption.bold()).foregroundStyle(.white).padding(8)
                            .frame(maxHeight: .infinity).background(.black.opacity(0.7))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                Text(playlist.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                Text(playlist.author).font(.caption).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
    }
}

struct ItemGrid: View {
    let items: [Item]
    var loadMore: (() async -> Void)? = nil

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 16, alignment: .top)], spacing: 22) {
            ForEach(items) { item in
                Group {
                    switch item {
                    case .video(let v): VideoCard(video: v)
                    case .channel(let c): ChannelCard(channel: c)
                    case .playlist(let p): PlaylistCard(playlist: p)
                    }
                }
                .task { if item.id == items.last?.id { await loadMore?() } }
            }
        }
        .padding()
    }
}

/// Grid + spinner + error for any pager.
struct PagedGrid: View {
    let pager: Pager<Item>
    var body: some View {
        ItemGrid(items: pager.items) { await pager.next() }
        if pager.loading { ProgressView().padding() }
        if let e = pager.error { ErrorText(e) { await pager.reload() } }
        if pager.done, pager.items.isEmpty, pager.error == nil, !pager.loading {
            Text("Nothing here").foregroundStyle(.secondary).padding()
        }
    }
}

struct ErrorText: View {
    let message: String
    let retry: () async -> Void
    init(_ m: String, retry: @escaping () async -> Void) { message = m; self.retry = retry }
    var body: some View {
        VStack(spacing: 8) {
            Text(message).foregroundStyle(.red).multilineTextAlignment(.center)
            Button("Retry") { Task { await retry() } }.buttonStyle(.bordered)
        }
        .padding()
    }
}

// MARK: - Channel

struct ChannelView: View {
    let id: String
    let name: String
    @State private var pager: Pager<Item>

    init(id: String, name: String) {
        self.id = id; self.name = name
        _pager = State(initialValue: Pager<Item> { pager, cont in
            let api = Settings.api
            if let cont {
                let p = try await api.call { try await $0.channelVideos(id, continuation: cont) }
                return Page(items: p.items.map(Item.video), continuation: p.continuation)
            }
            let (ch, p) = try await api.call { try await $0.channel(id) }
            await MainActor.run { pager.channel = ch }
            return Page(items: p.items.map(Item.video), continuation: p.continuation)
        })
    }

    var body: some View {
        let ch = pager.channel ?? Channel(id: id, name: name)
        ScrollView {
            HStack(spacing: 14) {
                RemoteImage(url: ch.avatar).frame(width: 80, height: 80).clipShape(Circle())
                VStack(alignment: .leading, spacing: 4) {
                    Text(ch.name).font(.title2.bold())
                    if let s = ch.subscribers { Text(s).font(.subheadline).foregroundStyle(.secondary) }
                }
                Spacer()
            }
            .padding([.horizontal, .top])
            SubscribeButton(channel: ch).frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
            PagedGrid(pager: pager)
        }
        .navigationTitle(ch.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { if pager.items.isEmpty { await pager.next() } }
        .refreshable { await pager.reload() }
    }
}

struct SubscribeButton: View {
    let channel: Channel
    @Environment(Library.self) private var library

    var body: some View {
        let subbed = library.isSubscribed(channel.id)
        Button(subbed ? "Unsubscribe" : "Subscribe") { library.toggleSubscription(channel) }
            .buttonStyle(.borderedProminent)
            .tint(subbed ? .gray : .freeTubeRed)
            .disabled(channel.id.isEmpty)
    }
}

// MARK: - Playlists

struct RemotePlaylistView: View {
    let id: String
    let title: String
    @State private var pager: Pager<Item>

    init(id: String, title: String) {
        self.id = id; self.title = title
        _pager = State(initialValue: Pager<Item> { pager, cont in
            let (t, p) = try await Settings.api.call { try await $0.playlist(id, continuation: cont) }
            await MainActor.run { pager.title = t }
            return Page(items: p.items.map(Item.video), continuation: p.continuation)
        })
    }

    var body: some View {
        ScrollView { PagedGrid(pager: pager) }
            .navigationTitle(pager.title ?? title)
            .task { if pager.items.isEmpty { await pager.next() } }
    }
}

struct LocalPlaylistView: View {
    let id: LocalPlaylist.ID
    @Environment(Library.self) private var library

    var body: some View {
        let p = library.data.playlists.first { $0.id == id }
        ScrollView {
            if let p, p.videos.isEmpty {
                Text("Long-press any video and choose \"Save to \(p.name)\".").foregroundStyle(.secondary).padding()
            }
            ItemGrid(items: (p?.videos ?? []).map(Item.video))
        }
        .navigationTitle(p?.name ?? "Playlist")
    }
}
