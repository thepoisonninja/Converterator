// Box art and game lists for ES-DE and for Batocera / RetroBat. Cover pictures come from libretro's thumbnail
// collection (the one RetroArch uses), which names each picture exactly as Redump names the game, so a game
// that matches Redump, or is named after it, finds its cover. Only the picture's address is requested; nothing
// about you or your files is sent.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif

/// A stop button's flag, safe to read from any thread.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
}

enum Frontend: String, CaseIterable, Identifiable, Sendable {
    case esde, batocera, opl
    var id: String { rawValue }
    var label: String {
        switch self {
        case .esde: return "ES-DE"
        case .batocera: return "Batocera / RetroBat"
        case .opl: return "Open PS2 Loader"
        }
    }
}

enum FrontendMedia {
    /// A game to give box art (and a game list entry): a file in a folder named for its system.
    struct Game: Sendable, Equatable {
        let file: URL
        let system: GameSystem
        let systemFolder: URL
        let lookup: String      // the name to find its cover by (Redump's name, or the file's)
        var name: String        // what the frontend shows
        var hidden: Bool        // a disc listed in an .m3u (the .m3u is the game)
        /// "Sub/Game (USA)": the file's place in its system folder, without the extension.
        var relativeBase: String {
            let base = systemFolder.standardizedFileURL.path
            var rel = file.standardizedFileURL.deletingPathExtension().path
            if rel.hasPrefix(base + "/") { rel.removeFirst(base.count + 1) }
            return rel
        }
        var relativePath: String { "./" + relativeBase + "." + file.pathExtension }
    }

    nonisolated static let gameExtensions: Set<String> = ["chd", "rvz", "wia", "gcz", "iso", "cso", "zso", "pbp", "m3u", "cue", "gdi"]

    /// The games in a folder: in a folder named for their system ("psx", "PlayStation"…), up to two levels up.
    /// Returns the ones it couldn't place too (not in a system folder).
    nonisolated static func games(in folder: URL, index: RedumpIndex, checked: [String: RedumpCache.Entry]) -> (games: [Game], unplaced: [URL]) {
        let files = (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])?
            .allObjects as? [URL] ?? [])
            .filter { gameExtensions.contains($0.pathExtension.lowercased()) }
            .filter { !$0.pathComponents.contains { ["images", "media", "videos", "manuals", "downloaded_media"].contains($0.lowercased()) } }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        // The tracks of a .cue/.gdi and the discs an .m3u lists
        var inPlaylist = Set<String>()
        for m in files where m.pathExtension.lowercased() == "m3u" {
            for line in ((try? String(contentsOf: m, encoding: .utf8)) ?? "").components(separatedBy: .newlines) {
                let name = line.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !name.hasPrefix("#") else { continue }
                inPlaylist.insert(Systems.pathKey(m.deletingLastPathComponent().appendingPathComponent(name)))
            }
        }
        var games: [Game] = [], unplaced: [URL] = []
        for f in files {
            var dir = f.deletingLastPathComponent(), place: (GameSystem, URL)?
            for _ in 0..<3 {
                if let s = Systems.fromFolderName(dir.lastPathComponent) { place = (s, dir); break }
                if dir.standardizedFileURL.path == folder.deletingLastPathComponent().standardizedFileURL.path { break }
                dir = dir.deletingLastPathComponent()
            }
            guard let (folderSystem, systemFolder) = place else { unplaced.append(f); continue }
            var lookup = Converter.gameName(f), system = folderSystem
            if case .match(let game) = RedumpCache.result(for: f, in: checked, datStamp: index.stamp) {
                lookup = game
                if let id = index.system[game], let s = Systems.byID(id) { system = s }
            }
            if f.pathExtension.lowercased() == "rvz", let s = Systems.rvzSystem(f) { system = s }
            games.append(Game(file: f, system: system, systemFolder: systemFolder, lookup: lookup,
                              name: LibraryReport.plainTitle(Converter.gameName(f)), hidden: inPlaylist.contains(Systems.pathKey(f))))
        }
        // Two games in one system folder with the same title (different regions, versions, discs) keep their full names.
        let counts = Dictionary(grouping: games.indices) { "\(games[$0].systemFolder.path)|\(games[$0].name.lowercased())" }
        for (_, idx) in counts where idx.count > 1 { for i in idx { games[i].name = Converter.gameName(games[i].file) } }
        return (games, unplaced)
    }

    // MARK: Covers

    /// libretro's name for a picture: the game's name with &*/:`<>?\|" made "_".
    nonisolated static func thumbnailName(_ game: String) -> String {
        String(game.map { "&*/:`<>?\\|\"".contains($0) ? "_" : $0 })
    }

    /// The address of a game's cover in libretro's collection on GitHub.
    nonisolated static func coverURL(system: GameSystem, name: String) -> URL {
        let repo = system.retroArch.replacingOccurrences(of: " ", with: "_")
        var allowed = CharacterSet.urlPathAllowed; allowed.remove(charactersIn: "#?%")
        let file = (thumbnailName(name) + ".png").addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        return URL(string: "https://raw.githubusercontent.com/libretro-thumbnails/\(repo)/master/Named_Boxarts/\(file)")!
    }

    /// Names to try for a game's cover: its own, then (for a patched or renamed game) its title in a few regions.
    nonisolated static func lookupNames(_ name: String) -> [String] {
        var names = [name]
        let disc = DiscName.parse(name)
        if let disc { names.append(disc.key) }
        let title = LibraryReport.plainTitle(name)
        if !title.isEmpty, title != name {
            for region in ["USA", "Europe", "Japan", "World"] {
                names.append("\(title) (\(region))" + (disc.map { " (Disc \($0.disc))" } ?? ""))
                if disc != nil { names.append("\(title) (\(region))") }
            }
        }
        var seen = Set<String>()
        return names.filter { seen.insert($0).inserted }
    }

    typealias Fetch = @Sendable (URL) async -> Data?

    /// Downloads a URL: its data when the server says 200, otherwise nil.
    nonisolated static let download: Fetch = { url in
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.setValue("Converterator", forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    nonisolated static func isPNG(_ d: Data) -> Bool { d.starts(with: [0x89, 0x50, 0x4E, 0x47]) }

    /// A game's cover as a PNG, trying each of its names. In the collection some pictures are links to another
    /// one (a text file naming it), which are followed.
    nonisolated static func cover(for game: Game, fetch: Fetch) async -> Data? {
        await cover(system: game.system, lookup: game.lookup, fetch: fetch)
    }

    nonisolated static func cover(system: GameSystem, lookup: String, fetch: Fetch) async -> Data? {
        for name in lookupNames(lookup) {
            let url = coverURL(system: system, name: name)
            guard var data = await fetch(url) else { continue }
            if !isPNG(data), data.count < 512, let target = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               target.lowercased().hasSuffix(".png"), !target.contains("..") {
                var allowed = CharacterSet.urlPathAllowed; allowed.remove(charactersIn: "#?%")
                guard let enc = target.addingPercentEncoding(withAllowedCharacters: allowed),
                      let linked = URL(string: enc, relativeTo: url.deletingLastPathComponent()),
                      let d = await fetch(linked.absoluteURL) else { continue }
                data = d
            }
            if isPNG(data) { return data }
        }
        return nil
    }

    /// Where a game's cover goes: ES-DE's `downloaded_media/<system folder>/covers/<file>.png`, or
    /// Batocera's and RetroBat's `<system folder>/images/<file>.png`.
    nonisolated static func coverFile(_ game: Game, frontend: Frontend, esdeMedia: URL?) -> URL? {
        switch frontend {
        case .batocera:
            return game.systemFolder.appendingPathComponent("images").appendingPathComponent(game.relativeBase + ".png")
        case .esde:
            return esdeMedia?.appendingPathComponent(game.systemFolder.lastPathComponent).appendingPathComponent("covers")
                .appendingPathComponent(game.relativeBase + ".png")
        case .opl:
            return nil   // (see OPL.swift)
        }
    }

    /// ES-DE's media folder for a library: next to the ROMs on an EmuDeck card (`Emulation/tools/downloaded_media`),
    /// else the one chosen before, else ES-DE's own (`~/ES-DE/downloaded_media`), if it's there.
    nonisolated static func esdeMediaFolder(for library: URL, chosen: URL?) -> URL? {
        let fm = FileManager.default
        var dir = library.standardizedFileURL
        while dir.pathComponents.count > 1 {
            if dir.lastPathComponent.lowercased() == "roms", dir.deletingLastPathComponent().lastPathComponent == "Emulation" {
                let media = dir.deletingLastPathComponent().appendingPathComponent("tools/downloaded_media", isDirectory: true)
                if fm.fileExists(atPath: media.deletingLastPathComponent().path) { return media }
            }
            dir = dir.deletingLastPathComponent()
        }
        if let chosen, fm.fileExists(atPath: chosen.path) { return chosen }
        let own = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("ES-DE/downloaded_media", isDirectory: true)
        return fm.fileExists(atPath: own.path) ? own : nil
    }

    // MARK: Game lists

    /// Adds games to a `gamelist.xml` (EmulationStation's format, which Batocera, RetroBat and ES-DE read):
    /// a new entry with its name and cover for each game not listed yet, and for games already listed only what
    /// their entry is missing, so names and pictures from a scraper are kept. Discs an .m3u lists are hidden.
    /// Returns how many entries were added or filled in.
    @discardableResult
    nonisolated static func updateGamelist(_ file: URL, games: [Game], covers: [String: String]) throws -> Int {
        let doc: XMLDocument
        if FileManager.default.fileExists(atPath: file.path) {
            do { doc = try XMLDocument(contentsOf: file, options: [.nodePreserveWhitespace]) }
            catch { throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "\(file.path) couldn't be read as a game list, so it was left alone"]) }
        } else {
            doc = XMLDocument(rootElement: XMLElement(name: "gameList"))
            doc.version = "1.0"; doc.characterEncoding = "UTF-8"
        }
        guard let root = doc.rootElement(), root.name == "gameList" else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSLocalizedDescriptionKey: "\(file.path) isn't a game list, so it was left alone"])
        }
        func key(_ p: String) -> String {
            var p = p.trimmingCharacters(in: .whitespacesAndNewlines)
            while p.hasPrefix("./") { p.removeFirst(2) }
            return p.precomposedStringWithCanonicalMapping.lowercased()
        }
        var existing: [String: XMLElement] = [:]
        for g in root.elements(forName: "game") {
            if let p = g.elements(forName: "path").first?.stringValue { existing[key(p)] = g }
        }
        var changed = 0
        for game in games {
            let el: XMLElement
            var touched = false
            if let e = existing[key(game.relativePath)] { el = e } else {
                el = XMLElement(name: "game")
                el.addChild(XMLElement(name: "path", stringValue: game.relativePath))
                root.addChild(el); existing[key(game.relativePath)] = el
                touched = true
            }
            func fill(_ tag: String, _ value: String?) {
                guard let value else { return }
                if let cur = el.elements(forName: tag).first {
                    guard (cur.stringValue ?? "").trimmingCharacters(in: .whitespaces).isEmpty else { return }
                    cur.stringValue = value
                } else {
                    el.addChild(XMLElement(name: tag, stringValue: value))
                }
                touched = true
            }
            fill("name", game.name)
            fill("image", covers[game.relativePath])
            fill("thumbnail", covers[game.relativePath])
            if game.hidden { fill("hidden", "true") }
            if touched { changed += 1 }
        }
        guard changed > 0 else { return 0 }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = doc.xmlData(options: [.nodePrettyPrint, .nodeCompactEmptyElement])
        try data.write(to: file, options: .atomic)
        return changed
    }

    struct Outcome: Sendable {
        var games = 0, downloaded = 0, alreadyHad = 0, notFound: [String] = [], listed = 0, gamelists = 0
        var unplaced: [URL] = []
        var noID: [String] = []   // (Open PS2 Loader) discs whose ID couldn't be read
        var errors: [String] = []
        var cancelled = false
    }

    /// Gives every game in `folder` its cover and a game list entry, for `frontend`. ES-DE's game lists are written
    /// only when `esdeMedia` is ES-DE's own folder (with `gamelists` next to it); on an EmuDeck card ES-DE keeps
    /// them on the Steam Deck itself.
    nonisolated static func add(folder: URL, frontend: Frontend, esdeMedia: URL?, index: RedumpIndex,
                                checked: [String: RedumpCache.Entry], fetch: Fetch = download,
                                progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in },
                                cancelled: @escaping @Sendable () -> Bool = { false }) async -> Outcome {
        if frontend == .opl { return await OPL.add(folder: folder, fetch: fetch, progress: progress, cancelled: cancelled) }
        var out = Outcome()
        let fm = FileManager.default
        // Each address fetched once (a game's discs often link to the same picture).
        actor Cache {
            var seen: [URL: Data?] = [:]
            func get(_ u: URL, _ fetch: Fetch) async -> Data? {
                if let d = seen[u] { return d }
                let d = await fetch(u); seen[u] = d; return d
            }
        }
        let cache = Cache()
        let fetch: Fetch = { u in await cache.get(u, fetch) }
        let (games, unplaced) = games(in: folder, index: index, checked: checked)
        out.games = games.count; out.unplaced = unplaced
        // Covers: each picture fetched once, even when several files share it (a game's discs).
        var covers: [String: String] = [:]   // relative path → "./images/…png" (Batocera's gamelist)
        var fetched: [String: Data?] = [:]
        for (n, game) in games.enumerated() {
            if cancelled() { out.cancelled = true; break }
            progress(n, games.count)
            guard let dest = coverFile(game, frontend: frontend, esdeMedia: esdeMedia) else { continue }
            if fm.fileExists(atPath: dest.path) {
                out.alreadyHad += 1
            } else {
                let k = "\(game.system.id)|\(game.lookup)"
                let data: Data?
                if let d = fetched[k] { data = d } else { data = await cover(for: game, fetch: fetch); fetched[k] = data }
                guard let data else { if !game.hidden { out.notFound.append(game.file.lastPathComponent) }; continue }
                do {
                    try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: dest, options: .atomic)
                    out.downloaded += 1
                } catch { out.errors.append("Couldn't save \(dest.lastPathComponent): \(error.localizedDescription)"); continue }
            }
            if frontend == .batocera { covers[game.relativePath] = "./images/" + game.relativeBase + ".png" }
        }
        progress(games.count, games.count)
        if out.cancelled { return out }
        // Game lists, one per system folder
        var lists: [(URL, [Game])] = []
        let bySystemFolder = Dictionary(grouping: games) { $0.systemFolder.standardizedFileURL }
        for (dir, gs) in bySystemFolder.sorted(by: { $0.key.path < $1.key.path }) {
            switch frontend {
            case .batocera: lists.append((dir.appendingPathComponent("gamelist.xml"), gs))
            case .esde:
                guard let media = esdeMedia, media.lastPathComponent == "downloaded_media" else { continue }
                let gl = media.deletingLastPathComponent().appendingPathComponent("gamelists", isDirectory: true)
                guard fm.fileExists(atPath: gl.path) else { continue }
                lists.append((gl.appendingPathComponent(dir.lastPathComponent).appendingPathComponent("gamelist.xml"), gs))
            case .opl: continue
            }
        }
        for (file, gs) in lists {
            do {
                let n = try updateGamelist(file, games: gs, covers: covers)
                out.listed += n
                if n > 0 { out.gamelists += 1 }
            } catch { out.errors.append(error.localizedDescription) }
        }
        return out
    }

    nonisolated static func describe(_ o: Outcome, frontend: Frontend) -> String {
        var parts: [String] = []
        if o.cancelled { parts.append("Stopped.") }
        parts.append("\(o.games) game\(o.games == 1 ? "" : "s"): \(o.downloaded) cover\(o.downloaded == 1 ? "" : "s") downloaded"
                     + (o.alreadyHad > 0 ? ", \(o.alreadyHad) already there" : "") + ".")
        if !o.notFound.isEmpty {
            parts.append("No cover found for \(o.notFound.count) (covers are found by Redump's names; check them against Redump or rename them first)"
                         + ": " + o.notFound.prefix(3).joined(separator: ", ") + (o.notFound.count > 3 ? "…" : "") + ".")
        }
        if !o.noID.isEmpty {
            parts.append("Couldn't read the disc ID of \(o.noID.count) (OPL names covers by it): " + o.noID.prefix(3).joined(separator: ", ") + (o.noID.count > 3 ? "…" : "") + ".")
        }
        if frontend == .opl && o.games == 0 && !o.cancelled {
            return "No games found. Choose the drive's top folder, the one with the DVD and CD folders in it."
        }
        if o.gamelists > 0 { parts.append("Updated \(o.listed) entr\(o.listed == 1 ? "y" : "ies") in \(o.gamelists) gamelist.xml file\(o.gamelists == 1 ? "" : "s").") }
        if !o.unplaced.isEmpty {
            parts.append("\(o.unplaced.count) file\(o.unplaced.count == 1 ? " isn't" : "s aren't") in a folder named for a system, so \(o.unplaced.count == 1 ? "it was" : "they were") skipped. Use Sort into System Folders first.")
        }
        parts += o.errors.prefix(3)
        return parts.joined(separator: " ")
    }
}
