import SwiftUI
import AVFoundation
import YTCore

/// Orientation mask for every window; WebPlayer narrows it to landscape while a wide video is fullscreen.
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientations: UIInterfaceOrientationMask = .allButUpsideDown
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientations
    }
}

@main
struct FreeTubeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var library = Library()
    @AppStorage("proxyImages") private var proxyImages = false
    @AppStorage("instance") private var instance = Settings.defaultInstance

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(library)
                .tint(.freeTubeRed)
                .onAppear { Net.imageProxy = proxyImages ? instance : nil }
                .onChange(of: proxyImages) { Net.imageProxy = proxyImages ? instance : nil }
                .onChange(of: instance) { Net.imageProxy = proxyImages ? instance : nil }
        }
    }
}

extension Color {
    static let freeTubeRed = Color(red: 0.96, green: 0.26, blue: 0.21)
}

// MARK: - Settings (UserDefaults; read fresh on every request so changes apply immediately)

enum Settings {
    static let defaultInstance = "https://yt.chocolatemoo53.com"  // public instances churn; see api.invidious.io
    static var d: UserDefaults { .standard }

    static var instance: URL? {
        URL(string: (d.string(forKey: "instance") ?? defaultInstance).trimmingCharacters(in: .whitespaces))
    }

    static var api: API {
        let local = InnerTube()
        let inv = instance.map(Invidious.init)
        let fallback = d.object(forKey: "fallback") as? Bool ?? true
        if d.string(forKey: "backend") == "invidious", let inv {
            return API(primary: inv, fallback: fallback ? local : nil)
        }
        return API(primary: local, fallback: fallback ? inv : nil)
    }
}

// MARK: - Library: everything the user owns, stored only on device as one JSON file

struct HistoryEntry: Codable, Identifiable {
    var video: Video
    var watchedAt: Date
    var progress: Double
    var id: String { video.id }
}

struct LocalPlaylist: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var videos: [Video] = []
}

struct LibraryData: Codable {
    var subscriptions: [Channel] = []
    var history: [HistoryEntry] = []
    var playlists: [LocalPlaylist] = [LocalPlaylist(name: "Favorites")]
}

@Observable
final class Library {
    static let url = URL.applicationSupportDirectory.appending(path: "library.json")

    var data: LibraryData { didSet { save() } }

    init() {
        data = (try? JSONDecoder().decode(LibraryData.self, from: Data(contentsOf: Self.url))) ?? LibraryData()
    }

    // ponytail: rewrites the whole file per change; fine up to tens of thousands of history entries.
    func save() {
        try? FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(data).write(to: Self.url, options: .atomic)
    }

    // Subscriptions
    func isSubscribed(_ id: String) -> Bool { data.subscriptions.contains { $0.id == id } }

    func toggleSubscription(_ c: Channel) {
        if isSubscribed(c.id) { data.subscriptions.removeAll { $0.id == c.id } }
        else { data.subscriptions.append(c); data.subscriptions.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending } }
    }

    func importSubscriptions(_ channels: [Channel]) -> Int {
        let new = channels.filter { !isSubscribed($0.id) }
        data.subscriptions = (data.subscriptions + new).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return new.count
    }

    // History
    func recordWatch(_ v: Video) {
        guard Settings.d.object(forKey: "history") as? Bool ?? true else { return }
        let progress = progress(v.id)
        data.history.removeAll { $0.id == v.id }
        data.history.insert(HistoryEntry(video: v, watchedAt: .now, progress: progress), at: 0)
    }

    func progress(_ id: String) -> Double { data.history.first { $0.id == id }?.progress ?? 0 }

    func setProgress(_ id: String, _ seconds: Double) {
        guard let i = data.history.firstIndex(where: { $0.id == id }) else { return }
        data.history[i].progress = seconds
    }

    // Playlists
    func isSaved(_ id: String, in p: LocalPlaylist.ID) -> Bool {
        data.playlists.first { $0.id == p }?.videos.contains { $0.id == id } ?? false
    }

    func toggle(_ v: Video, in p: LocalPlaylist.ID) {
        guard let i = data.playlists.firstIndex(where: { $0.id == p }) else { return }
        if isSaved(v.id, in: p) { data.playlists[i].videos.removeAll { $0.id == v.id } }
        else { data.playlists[i].videos.insert(v, at: 0) }
    }
}
