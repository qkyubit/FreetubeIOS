import SwiftUI
import UniformTypeIdentifiers
import YTCore

struct RootView: View {
    var body: some View {
        TabView {
            tab(SubscriptionsView(), "Subscriptions", "play.rectangle.on.rectangle")
            tab(SearchView(), "Search", "magnifyingglass")
            tab(PlaylistsView(), "Playlists", "bookmark")
            tab(HistoryView(), "History", "clock.arrow.circlepath")
            tab(SettingsView(), "Settings", "gearshape")
        }
    }

    func tab(_ v: some View, _ title: String, _ icon: String) -> some View {
        NavigationStack { v.routes() }.tabItem { Label(title, systemImage: icon) }
    }
}

// MARK: - Subscriptions (RSS feed, no account)

struct SubscriptionsView: View {
    @Environment(Library.self) private var library
    @AppStorage("feedViaInvidious") private var feedViaInvidious = false
    @AppStorage("feedFilter") private var filter = FeedFilter.videos
    @State private var videos: [Video] = []
    @State private var loading = false
    @State private var loadedFor: [String] = []
    @State private var loadedAt = Date.distantPast

    enum FeedFilter: String, CaseIterable {
        case videos = "Videos", shorts = "Shorts", all = "All"
    }

    /// Videos whose kind the feed did not report (Invidious feed) count as long-form.
    /// Filtered, then mixed so one busy channel can't fill the screen.
    var shown: [Video] {
        let kept: [Video] = switch filter {
        case .videos: videos.filter { $0.isShort != true }
        case .shorts: videos.filter { $0.isShort == true }
        case .all: videos
        }
        return Feed.mixChannels(kept)
    }

    var body: some View {
        ScrollView {
            if library.data.subscriptions.isEmpty {
                ContentUnavailableView("No subscriptions", systemImage: "person.2",
                                       description: Text("Subscribe from a channel page, or import from FreeTube, NewPipe or YouTube Takeout in Channels."))
            } else {
                if loading && videos.isEmpty { ProgressView().padding() }
                ItemGrid(items: shown.map(Item.video))
            }
        }
        .navigationTitle("Subscriptions")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Picker("Show", selection: $filter) {
                    ForEach(FeedFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.menu)
            }
            ToolbarItem {
                NavigationLink { ChannelsView() } label: { Label("Channels", systemImage: "person.2") }
            }
        }
        .refreshable { await refresh() }
        .task(id: library.data.subscriptions.map(\.id)) {
            if loadedFor != library.data.subscriptions.map(\.id) { await refresh() }
        }
        .onAppear {
            // Coming back to the tab after a while: pick up new uploads without a manual pull.
            if !loading, loadedAt != .distantPast, loadedAt.timeIntervalSinceNow < -600 { Task { await refresh() } }
        }
    }

    func refresh() async {
        loading = true
        defer { loading = false }
        let ids = library.data.subscriptions.map(\.id)
        let invidious = feedViaInvidious ? Settings.instance : nil
        // Unstructured: SwiftUI cancels a .refreshable task when the view redraws mid-refresh, which made every
        // request fail (-999) and blanked the feed.
        let fresh = await Task { await Feed.latest(channels: ids, invidious: invidious) }.value
        // An empty result while we already show videos means the requests failed, not that the feed is empty.
        guard !fresh.isEmpty || videos.isEmpty else { return }
        // Shuffled once per refresh (not per redraw), so the list holds still while you scroll.
        videos = Feed.shuffleRecent(fresh)
        loadedFor = ids
        loadedAt = .now
    }
}

struct ChannelsView: View {
    @Environment(Library.self) private var library
    @State private var importing = false
    @State private var message: String?
    @State private var filter = ""

    var body: some View {
        List {
            ForEach(library.data.subscriptions.filter { filter.isEmpty || $0.name.localizedCaseInsensitiveContains(filter) }) { c in
                ChannelCard(channel: c)
                    .swipeActions { Button("Unsubscribe", role: .destructive) { library.toggleSubscription(c) } }
            }
        }
        .searchable(text: $filter)
        .navigationTitle("Channels (\(library.data.subscriptions.count))")
        .toolbar {
            Button { importing = true } label: { Label("Import", systemImage: "square.and.arrow.down") }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data, .json, .commaSeparatedText, .plainText]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else { message = "Could not read file"; return }
            let channels = Importer.subscriptions(data)
            message = channels.isEmpty ? "No subscriptions found in that file" : "Imported \(library.importSubscriptions(channels)) new channels"
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {}
    }
}

// MARK: - Search

struct SearchView: View {
    @AppStorage("searchSuggestions") private var suggestionsOn = true
    @State private var query = ""
    @State private var suggestions: [String] = []
    @State private var submitted: String?  // suggestions stay hidden until the text changes again
    @State private var pager: Pager<Item>?

    var body: some View {
        ScrollView {
            if let pager { PagedGrid(pager: pager) }
        }
        .navigationTitle("Search")
        .searchable(text: $query, prompt: "Search or paste a YouTube link")
        .searchSuggestions {
            // Tapping a suggestion searches right away instead of only filling the field.
            ForEach(suggestions, id: \.self) { s in
                Button { query = s; search() } label: { Label(s, systemImage: "magnifyingglass") }.foregroundStyle(.primary)
            }
        }
        .onSubmit(of: .search) { search() }
        .task(id: query) {
            guard suggestionsOn, query.count > 1, query != submitted else { suggestions = []; return }
            // A cancelled sleep must end the task, or a stale fetch refills the list after Enter.
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            let found = await Self.suggest(query)
            if !Task.isCancelled, query != submitted { suggestions = found }
        }
    }

    func search() {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        submitted = query
        suggestions = []
        if let id = Self.videoID(in: q) {
            pager = Pager<Item> { _, _ in Page(items: [.video(Video(id: id, title: ""))], continuation: nil) }
        } else {
            pager = Pager<Item> { _, cont in try await Settings.api.call { try await $0.search(q, continuation: cont) } }
        }
        let p = pager
        Task { await p?.next() }
    }

    /// youtu.be/ID, watch?v=ID, /shorts/ID, /live/ID
    static func videoID(in s: String) -> String? {
        guard let r = s.range(of: #"(?:youtu\.be/|[?&]v=|/shorts/|/live/|/embed/)([A-Za-z0-9_-]{11})"#, options: .regularExpression) else { return nil }
        return String(s[r].suffix(11))
    }

    /// Same suggestion endpoint FreeTube's local API uses. Toggle off in Settings to keep keystrokes on device.
    static func suggest(_ q: String) async -> [String] {
        var c = URLComponents(string: "https://suggestqueries.google.com/complete/search")!
        c.queryItems = [.init(name: "client", value: "firefox"), .init(name: "ds", value: "yt"), .init(name: "q", value: q)]
        guard let r = try? await Net.session.data(from: c.url!),
              let a = try? JSONSerialization.jsonObject(with: r.0) as? [Any] else { return [] }
        return (a.count > 1 ? a[1] as? [String] : nil) ?? []
    }
}

// MARK: - Playlists (local only)

struct PlaylistsView: View {
    @Environment(Library.self) private var library
    @State private var naming = false
    @State private var newName = ""

    var body: some View {
        List {
            ForEach(library.data.playlists) { p in
                NavigationLink(value: Route.local(p.id)) {
                    HStack(spacing: 12) {
                        RemoteImage(url: p.videos.first?.thumbnail).frame(width: 96, height: 54).clipShape(RoundedRectangle(cornerRadius: 6))
                        VStack(alignment: .leading) {
                            Text(p.name).font(.headline)
                            Text("\(p.videos.count) videos").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .onDelete { library.data.playlists.remove(atOffsets: $0) }
        }
        .navigationTitle("Playlists")
        .toolbar { Button { naming = true } label: { Label("New playlist", systemImage: "plus") } }
        .alert("New playlist", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Create") {
                if !newName.isEmpty { library.data.playlists.append(LocalPlaylist(name: newName)) }
                newName = ""
            }
            Button("Cancel", role: .cancel) { newName = "" }
        }
    }
}

// MARK: - History (local only)

struct HistoryView: View {
    @Environment(Library.self) private var library
    @State private var filter = ""
    @State private var confirmClear = false

    var body: some View {
        let entries = library.data.history.filter { filter.isEmpty || $0.video.title.localizedCaseInsensitiveContains(filter) || $0.video.author.localizedCaseInsensitiveContains(filter) }
        List {
            ForEach(entries) { e in
                NavigationLink(value: Route.video(e.video)) {
                    HStack(spacing: 12) {
                        RemoteImage(url: e.video.thumbnail).frame(width: 128, height: 72).clipShape(RoundedRectangle(cornerRadius: 6))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(e.video.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                            Text(e.video.author).font(.caption).foregroundStyle(.secondary)
                            Text(e.watchedAt.formatted(.relative(presentation: .named))).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                .swipeActions { Button("Remove", role: .destructive) { library.data.history.removeAll { $0.id == e.id } } }
            }
        }
        .searchable(text: $filter)
        .navigationTitle("History")
        .toolbar { Button("Clear", role: .destructive) { confirmClear = true }.disabled(library.data.history.isEmpty) }
        .confirmationDialog("Clear all watch history?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear history", role: .destructive) { library.data.history = [] }
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @AppStorage("backend") private var backend = "local"
    @AppStorage("fallback") private var fallback = true
    @AppStorage("instance") private var instance = Settings.defaultInstance
    @AppStorage("proxyImages") private var proxyImages = false
    @AppStorage("feedViaInvidious") private var feedViaInvidious = false
    @AppStorage("sponsorBlock") private var sponsorBlock = true
    @AppStorage("searchSuggestions") private var searchSuggestions = true
    @AppStorage("history") private var history = true
    @AppStorage(LogFile.key) private var saveLogs = true
    @State private var logSize = LogFile.sizeText

    var body: some View {
        Form {
            Section {
                Picker("Preferred API", selection: $backend) {
                    Text("Local API (direct)").tag("local")
                    Text("Invidious").tag("invidious")
                }
                Toggle("Fall back to the other API on errors", isOn: $fallback)
                TextField("Invidious instance", text: $instance)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            } header: { Text("Data source") } footer: {
                Text("Local API talks to YouTube directly with no cookies or account, like FreeTube. Invidious routes requests and video through a third-party server so YouTube never sees your IP.")
            }

            Section("Privacy") {
                Toggle("Load images through Invidious", isOn: $proxyImages)
                Toggle("Fetch subscription feed through Invidious", isOn: $feedViaInvidious)
                Toggle("Search suggestions", isOn: $searchSuggestions)
                Toggle("Remember watch history", isOn: $history)
            }

            Section {
                Toggle("SponsorBlock", isOn: $sponsorBlock)
            } footer: {
                Text("Skips sponsor reads, self-promotion and subscribe reminders. Only a 4-character hash prefix of the video id is sent.")
            }

            Section("Data") {
                ShareLink(item: Library.url) { Label("Export library (JSON)", systemImage: "square.and.arrow.up") }
                NavigationLink("Import subscriptions") { ChannelsView() }
            }

            Section {
                Toggle("Save playback logs", isOn: $saveLogs)
                ShareLink(item: LogFile.url) { Label("Export playback log", systemImage: "square.and.arrow.up") }
                    .disabled(logSize == LogFile.emptySize)
                Button("Clear playback logs", role: .destructive) {
                    LogFile.clear()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { logSize = LogFile.sizeText }
                }
            } header: { Text("Diagnostics") } footer: {
                Text("Keeps the player's log (\(logSize)) on this device so playback problems can be looked at later. It is also in the Files app under On My iPhone › FreeTube. Nothing is uploaded.")
            }
            .onAppear { logSize = LogFile.sizeText }

            Section("About") {
                Text("No account, no ads, no analytics. Subscriptions, playlists and history live only on this device.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Settings")
    }
}
