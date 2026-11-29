import Foundation

/// Saved playback log (Settings › Save playback logs): every line the player log shows, with date and video,
/// appended to Documents/playback-log.txt. Documents is visible in the Files app (On My iPhone › FreeTube), so
/// the log survives for later even when nobody is watching the device log. Rotates at 2 MB, keeping one older file.
enum LogFile {
    static let key = "saveLogs"
    static var enabled: Bool { Settings.d.object(forKey: key) as? Bool ?? true }

    static var url: URL { dir.appendingPathComponent("playback-log.txt") }
    static var oldURL: URL { dir.appendingPathComponent("playback-log.old.txt") }
    private static var dir: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    private static let queue = DispatchQueue(label: "FreeTube.LogFile")
    private static let maxBytes = 2_000_000
    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func append(_ line: String, video: String) {
        guard enabled else { return }
        let text = "\(stamp.string(from: .now)) [\(video)] \(line)\n"
        queue.async {
            let fm = FileManager.default
            if let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > maxBytes {
                try? fm.removeItem(at: oldURL)
                try? fm.moveItem(at: url, to: oldURL)
            }
            if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
            guard let h = try? FileHandle(forWritingTo: url) else { return }
            defer { try? h.close() }
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: Data(text.utf8))
        }
    }

    static func clear() {
        queue.async {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: oldURL)
        }
    }

    static let emptySize = ByteCountFormatter.string(fromByteCount: 0, countStyle: .file)

    /// Size of the saved logs, for Settings.
    static var sizeText: String {
        let bytes = [url, oldURL].compactMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.size] as? Int }.reduce(0, +)
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
