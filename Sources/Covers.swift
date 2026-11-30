// Covers in the app: each game's box art, shown in the file list and the Library's Collection page. Pictures come
// from libretro's thumbnail collection (as Download Artwork's do), only when turned on, and are kept in the app's
// data folder (Covers/), so each is downloaded once. A game with no picture isn't asked for again for 30 days.
import SwiftUI
import AppKit

@MainActor
final class CoverStore: ObservableObject {
    static let shared = CoverStore()

    @Published var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: "showCovers"); if enabled { pump() } }
    }
    /// How pictures are fetched (the tests use a stand-in).
    var fetch: FrontendMedia.Fetch = FrontendMedia.download

    private var memory: [String: NSImage] = [:]
    private var waiting: [(key: String, system: GameSystem, name: String)] = []
    private var asked = Set<String>()
    private var running = 0
    private var misses: [String: Date]

    nonisolated static var folder: URL { AppPaths.dataDir.appendingPathComponent("Covers", isDirectory: true) }
    nonisolated static var missesFile: URL { folder.appendingPathComponent("not-found.json") }

    init() {
        enabled = UserDefaults.standard.bool(forKey: "showCovers")
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        misses = (try? Data(contentsOf: Self.missesFile)).flatMap { try? dec.decode([String: Date].self, from: $0) } ?? [:]
    }

    nonisolated static func key(_ system: GameSystem, _ name: String) -> String {
        system.id + "/" + FrontendMedia.thumbnailName(name)
    }
    nonisolated static func file(_ key: String) -> URL { folder.appendingPathComponent(key + ".png") }

    /// A game's cover if it's here; otherwise nil, and (when covers are on) it's fetched and the views showing it update.
    func image(system: GameSystem?, name: String) -> NSImage? {
        guard let system, !name.isEmpty else { return nil }
        let k = Self.key(system, name)
        if let img = memory[k] { return img }
        if let img = NSImage(contentsOf: Self.file(k)) { memory[k] = img; return img }
        guard enabled, !asked.contains(k) else { return nil }
        if let missed = misses[k], Date().timeIntervalSince(missed) < 30 * 86400 { return nil }
        asked.insert(k)
        waiting.append((k, system, name))
        DispatchQueue.main.async { self.pump() }   // (not while a view is being drawn)
        return nil
    }

    /// Fetches waiting covers, four at a time.
    private func pump() {
        while enabled, running < 4, !waiting.isEmpty {
            let w = waiting.removeFirst()
            running += 1
            let fetch = self.fetch
            Task {
                let data = await FrontendMedia.cover(system: w.system, lookup: w.name, fetch: fetch)
                self.finished(w.key, data)
            }
        }
    }

    private func finished(_ key: String, _ data: Data?) {
        running -= 1
        if let data, let img = NSImage(data: data) {
            let f = Self.file(key)
            try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: f, options: .atomic)
            memory[key] = img
        } else {
            misses[key] = Date()
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
            try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
            try? enc.encode(misses).write(to: Self.missesFile, options: .atomic)
        }
        objectWillChange.send()
        pump()
    }

    /// Whether everything asked for so far has been fetched (for the tests).
    var isIdle: Bool { running == 0 && waiting.isEmpty }
}

/// A game's cover, or a plain placeholder while there isn't one.
struct CoverThumb: View {
    let system: GameSystem?
    let name: String
    var size: CGFloat = 36
    @ObservedObject private var store = CoverStore.shared

    var body: some View {
        Group {
            if let img = store.image(system: system, name: name) {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fit)
            } else {
                RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                    .overlay(Image(systemName: "opticaldisc").font(.system(size: size * 0.4)).foregroundStyle(.tertiary))
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}
