// Find Patches on romhacking.net: opens the site's search for a game in your browser (the site only answers
// people, not apps), then watches your Downloads folder for the next 20 minutes. A patch (IPS, BPS, PPF, xdelta,
// or a zip of them) that arrives is offered for that game.
import SwiftUI
import AppKit

@MainActor
final class PatchFinder: ObservableObject {
    static let shared = PatchFinder()

    enum Kind: String, CaseIterable, Identifiable {
        case translations, hacks
        var id: String { rawValue }
        var label: String { self == .translations ? "Translations" : "Hacks and Fixes" }
    }

    /// The game whose patch is being waited for, while watching.
    @Published private(set) var waitingFor: (id: UUID, name: String)?
    private var timer: Timer?
    private var started = Date()
    private var known = Set<String>()        // files already there, or turned down
    private var sizes: [String: Int64] = [:] // last seen size, to tell when a download has finished
    /// The Downloads folder (the tests use their own).
    var downloads: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    nonisolated static let watchMinutes = 20.0

    /// The title to search for: "Racing Lagoon (Japan) (Disc 1).cue" → "Racing Lagoon".
    nonisolated static func searchTitle(_ game: URL) -> String {
        LibraryReport.plainTitle(Converter.gameName(game))
    }

    /// romhacking.net's list of translations or hacks, filtered by title.
    nonisolated static func searchURL(title: String, kind: Kind) -> URL {
        var c = URLComponents(string: "https://www.romhacking.net/")!
        c.queryItems = [URLQueryItem(name: "page", value: kind.rawValue), URLQueryItem(name: "title", value: title),
                        URLQueryItem(name: "search", value: "Go")]
        return c.url!
    }

    /// Opens the search in the browser and starts watching Downloads for a patch for this game.
    func find(_ job: Job, kind: Kind) {
        let title = Self.searchTitle(job.url)
        NSWorkspace.shared.open(Self.searchURL(title: title, kind: kind))
        start(for: job.id, name: job.url.lastPathComponent)
    }

    func start(for id: UUID, name: String) {
        stop()
        waitingFor = (id, name)
        started = Date()
        known = Set(Self.files(in: downloads).map(\.path))
        sizes = [:]
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scan() }
        }
    }

    func stop() {
        timer?.invalidate(); timer = nil
        waitingFor = nil
    }

    nonisolated static func files(in dir: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
    }

    /// Whether a file is a patch Converterator can use: IPS, BPS, PPF or xdelta, or a zip with one inside.
    nonisolated static func isPatch(_ f: URL) -> Bool {
        PatchFormat.of(f) != nil || (f.pathExtension.lowercased() == "zip" && Patcher.isPatchZip(f))
    }

    /// New, finished patches in Downloads since watching started (each file once its size has stopped changing).
    func newPatches() -> [URL] {
        var found: [URL] = []
        for f in Self.files(in: downloads) where !known.contains(f.path) {
            // A browser's partial download (.crdownload, .download, .part) is skipped until it's renamed.
            if ["crdownload", "download", "part", "partial"].contains(f.pathExtension.lowercased()) { continue }
            let size = Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            defer { sizes[f.path] = size }
            guard size > 0, sizes[f.path] == size else { continue }
            known.insert(f.path)
            if Self.isPatch(f) { found.append(f) }
        }
        return found
    }

    private func scan() {
        guard let wanted = waitingFor else { return stop() }
        if Date().timeIntervalSince(started) > Self.watchMinutes * 60 { return stop() }
        guard let job = Converter.shared.jobs.first(where: { $0.id == wanted.id }) else { return stop() }
        guard let patch = newPatches().first else { return }
        timer?.invalidate(); timer = nil   // (while asking)
        let a = NSAlert()
        a.messageText = "Use “\(patch.lastPathComponent)” for \(job.url.lastPathComponent)?"
        a.informativeText = "It just arrived in your Downloads folder. Converterator checks that it fits the game when it converts it, and the patched game gets its own name; your original isn't changed."
        a.addButton(withTitle: "Use This Patch")
        a.addButton(withTitle: "Not This One")
        a.addButton(withTitle: "Stop Looking")
        switch a.runModal() {
        case .alertFirstButtonReturn:
            use(patch, for: job.id)
        case .alertSecondButtonReturn:
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.scan() }
            }
        default:
            stop()
        }
    }

    /// Attaches the patch to the game and stops watching.
    func use(_ patch: URL, for id: UUID) {
        Converter.shared.setPatch(patch, for: id)
        Converter.shared.append("Patch from romhacking.net: \(patch.lastPathComponent)")
        stop()
    }
}
