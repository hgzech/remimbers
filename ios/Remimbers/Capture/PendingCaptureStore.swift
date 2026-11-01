import Foundation

/// Crash insurance for a recording, not an archive (DESIGN.md section 5.1).
///
/// Mirrors `src/lib/audioQueue.ts`, but simpler: on-disk files ARE the
/// queue, so there is no separate manifest to keep in sync. A file lives
/// here from the moment recording stops until transcription succeeds.
enum PendingCaptureStore {
    static var directory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PendingCaptures", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func enqueue(data: Data) throws -> URL {
        let url = directory.appendingPathComponent("\(UUID().uuidString).m4a")
        try data.write(to: url, options: .atomic)
        return url
    }

    static func dequeue(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    static func pending() -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
    }
}
