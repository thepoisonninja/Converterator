// Converterator — File → Library Report…
import Foundation
#if canImport(Combine)
import Combine
#endif

// MARK: - Library report

/// A look over a whole folder of games: what's converted, what isn't, leftovers, missing discs and playlists.
struct LibraryReport: Sendable {
    struct MissingDiscs: Identifiable, Sendable {
        let id = UUID()
        let dir: URL
        let name: String
        let have: [Int]
        let expected: Int
        let fromRedump: Bool
        var missing: [Int] { (1...max(expected, have.max() ?? 1)).filter { !have.contains($0) } }
    }
    struct NeedsPlaylist: Identifiable, Sendable {
        let id = UUID()
        let dir: URL
        let name: String
        let discs: [URL]
    }

    /// A game here with a patch waiting in your patches folder.
    struct PatchOffer: Identifiable, Sendable {
        let id = UUID()
        let game: URL                  // the original, or the CHD if that's all there is
        let patch: PatchLibrary.Entry
        let name: String               // what the patched CHD will be called
    }
    var patchOffers: [PatchOffer] = []
    var patchesFolderOn = false

    /// A PlayStation CHD Redump lists as LibCrypt-protected, with no .sbi next to it.
    struct MissingSBI: Identifiable, Sendable {
        var id: URL { chd }
        let chd: URL
        let sbi: URL                   // Redump's
    }
    var missingSBI: [MissingSBI] = []
    var libCryptListed = false         // whether Redump's LibCrypt files are downloaded

    var chds: [URL] = []
    var chdBytes = 0.0
    var redumpNamed = 0               // CHDs whose name is exactly a Redump game name
    var redumpMatched = 0             // CHDs remembered as matching Redump
    var redumpNotMatching: [URL] = [] // remembered as partial or no match
    var redumpUnchecked: [URL] = []   // never checked, or changed since
    var unconverted: [URL] = []
    var unconvertedBytes = 0.0
    var leftovers: [Cleanup.Item] = []  // originals whose CHDs exist
    var leftoverBytes = 0.0
    var missingDiscs: [MissingDiscs] = []
    var needsPlaylist: [NeedsPlaylist] = []

    /// Copies of the same disc: CHDs holding the same data, or files matching the same Redump game.
    struct IdenticalCopies: Identifiable, Sendable {
        let id = UUID()
        let files: [URL]
        let why: String
        /// What deleting all but the biggest copy would free.
        var extraBytes: Double { totalSize(files) - (files.map { totalSize([$0]) }.max() ?? 0) }
    }
    /// The same game in more than one version (region, language, revision or patch), not identical.
    struct Versions: Identifiable, Sendable {
        let id = UUID()
        let title: String
        let files: [URL]
    }
    var identical: [IdenticalCopies] = []
    var identicalBytes = 0.0
    var versions: [Versions] = []

    /// How much of Redump's list for one system you have.
    struct Completeness: Identifiable, Sendable {
        let id: String              // redump.org's name for the system ("psx"), or "" for DATs added by hand
        let name: String
        let total: Int
        let have: [String: URL]     // Redump game → one of your files for it
        let missing: [String]       // sorted
    }
    var completeness: [Completeness] = []

    /// Damage checks (File → Check for Damaged Files…): what can be checked here, how many have a current
    /// result, and the ones found damaged.
    var damageCheckable: [URL] = []
    var damageChecked = 0
    var damaged: [(url: URL, why: String)] = []

    nonisolated static func build(folder: URL, outputDir: URL?, sevenZip: URL?, log: [String: [String]],
                                  redump: RedumpIndex, checked: [String: RedumpCache.Entry] = [:],
                                  patchesFolder: URL? = nil, preferLanguage: String? = nil,
                                  damageChecks: [String: DamageRecord.Entry] = [:], libCrypt: [String: URL] = [:],
                                  status: @escaping @Sendable (String) -> Void) -> LibraryReport {
        var r = LibraryReport()
        let fm = FileManager.default
        status("Listing files…")
        let all = (fm.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])?
            .allObjects as? [URL] ?? [])
        r.chds = all.filter { $0.pathExtension.lowercased() == "chd" }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        r.chdBytes = totalSize(r.chds)

        // Redump game names, and for multi-disc games how many discs Redump lists.
        let redumpNames = Set(redump.trackCount.keys)
        var redumpDiscs: [String: Int] = [:]
        for name in redumpNames {
            if let d = DiscName.parse(name) { redumpDiscs[d.key] = max(redumpDiscs[d.key] ?? 0, d.of ?? d.disc) }
        }
        r.redumpNamed = r.chds.filter { redumpNames.contains($0.deletingPathExtension().lastPathComponent) }.count
        let rvzs = all.filter { $0.pathExtension.lowercased() == "rvz" }
        for chd in r.chds + rvzs {   // (GameCube/Wii RVZs are checked too)
            switch RedumpCache.result(for: chd, in: checked, datStamp: redump.stamp) {
            case .some(let res) where res.isMatch: r.redumpMatched += 1
            case .some: r.redumpNotMatching.append(chd)
            case .none: r.redumpUnchecked.append(chd)
            }
        }

        status("Comparing with Redump's lists…")
        r.completeness = completeness(files: all, index: redump, checked: checked)

        // LibCrypt games (by their Redump match, or their name) whose CHD has no .sbi next to it.
        r.libCryptListed = !libCrypt.isEmpty
        for chd in r.chds where !libCrypt.isEmpty {
            var game = chd.deletingPathExtension().lastPathComponent
            if case .match(let g) = RedumpCache.result(for: chd, in: checked, datStamp: redump.stamp) { game = g }
            guard let sbi = LibCrypt.file(for: game, in: libCrypt), Converter.sbiFile(for: chd) == nil else { continue }
            r.missingSBI.append(MissingSBI(chd: chd, sbi: sbi))
        }

        r.damageCheckable = all.filter { DamageCheck.extensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        for f in r.damageCheckable {
            guard let e = DamageRecord.entry(for: f, in: damageChecks) else { continue }
            r.damageChecked += 1
            if e.damaged { r.damaged.append((f, e.why ?? "damaged")) }
        }

        status("Matching originals with CHDs…")
        let (converted, unconverted) = Cleanup.scanSources(in: folder, outputDir: outputDir, sevenZip: sevenZip, log: log)
        r.leftovers = Cleanup.unambiguous(converted).0
        r.leftoverBytes = r.leftovers.reduce(0) { $0 + $1.bytes }
        r.unconverted = unconverted
        r.unconvertedBytes = unconverted.reduce(0) { $0 + totalSize(Converter.sourceFiles(for: $1)) }

        status("Looking for missing discs and playlists…")
        // Disc sets per folder, counting both CHDs and not-yet-converted disc images.
        let discFiles = r.chds + unconverted.filter { ["ecm"].contains($0.pathExtension.lowercased()) || Converter.inputExtensions.contains($0.pathExtension.lowercased()) }
        var sets: [String: (dir: URL, name: String, discs: Set<Int>, of: Int?)] = [:]
        for f in discFiles {
            guard let d = DiscName.parse(Converter.gameName(f)) else { continue }
            let dir = f.deletingLastPathComponent()
            let k = dir.path + "\u{0}" + d.key
            var e = sets[k] ?? (dir, d.key, [], nil)
            e.discs.insert(d.disc)
            if let of = d.of { e.of = max(e.of ?? 0, of) }
            sets[k] = e
        }
        for e in sets.values {
            let redumpCount = redumpDiscs[e.name]
            let expected = e.of ?? redumpCount ?? (e.discs.max() ?? 1)
            let set = MissingDiscs(dir: e.dir, name: e.name, have: e.discs.sorted(), expected: expected,
                                   fromRedump: e.of == nil && redumpCount != nil)
            if !set.missing.isEmpty { r.missingDiscs.append(set) }
        }
        r.missingDiscs.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        for dir in Set(r.chds.map { $0.deletingLastPathComponent() }) {
            r.needsPlaylist += Playlist.missing(in: dir).map { NeedsPlaylist(dir: dir, name: $0.name, discs: $0.discs) }
        }
        r.needsPlaylist.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        status("Looking for duplicates…")
        (r.identical, r.versions) = duplicates(compressed: r.chds + rvzs, originals: unconverted,
                                               checked: checked, datStamp: redump.stamp)
        r.identicalBytes = r.identical.reduce(0) { $0 + $1.extraBytes }

        if let patchesFolder {
            status("Looking for patches for your games…")
            r.patchesFolderOn = true
            r.patchOffers = patchOffers(patchesFolder: patchesFolder, prefer: preferLanguage, outputDir: outputDir,
                                        unconverted: unconverted, leftovers: r.leftovers, chds: r.chds)
        }
        return r
    }

    /// Files that can hold a whole game: disc images, archives, and compressed formats.
    nonisolated static let gameFileExtensions: Set<String> =
        Converter.inputExtensions.union(Converter.archiveExtensions).union(["chd", "rvz", "cso", "zso", "ecm"])

    /// For each system with at least one game here: how many of Redump's games you have, and which are
    /// missing. A file counts for a game when it's remembered as matching it, or is named exactly as in
    /// Redump (any game format: CHD, RVZ, CSO, .cue, .iso, a zip…). Each disc of a multi-disc game counts
    /// on its own, as Redump lists them.
    nonisolated static func completeness(files: [URL], index: RedumpIndex, checked: [String: RedumpCache.Entry]) -> [Completeness] {
        guard !index.isEmpty else { return [] }
        let byName = Dictionary(index.trackCount.keys.map { (Converter.safeFileName($0).lowercased(), $0) }, uniquingKeysWith: { a, b in min(a, b) })
        // CHDs and RVZs first, so they're the file shown for a game you also have the original of.
        let candidates = files.filter { gameFileExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { a, b in
                let (ca, cb) = (["chd", "rvz"].contains(a.pathExtension.lowercased()), ["chd", "rvz"].contains(b.pathExtension.lowercased()))
                return ca != cb ? ca : a.path.localizedStandardCompare(b.path) == .orderedAscending
            }
        var have: [String: URL] = [:]
        for f in candidates {
            var game: String?
            if case .match(let g) = RedumpCache.result(for: f, in: checked, datStamp: index.stamp) { game = g }
            if game == nil || index.trackCount[game!] == nil { game = byName[Converter.gameName(f).lowercased()] }
            if let game, have[game] == nil { have[game] = f }
        }
        var bySystem: [String: [String]] = [:]
        for game in index.trackCount.keys { bySystem[index.system[game] ?? "", default: []].append(game) }
        return bySystem.compactMap { slug, games -> Completeness? in
            var mine: [String: URL] = [:], missing: [String] = []
            for g in games { if let f = have[g] { mine[g] = f } else { missing.append(g) } }
            guard !mine.isEmpty else { return nil }
            return Completeness(id: slug, name: slug.isEmpty ? "DATs you added" : RedumpDB.systemName(slug), total: games.count,
                                have: mine, missing: missing.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The SHA-1 of the disc data a CHD holds, from its header (CHD versions 4 and 5), without reading the rest.
    nonisolated static func chdDataSHA1(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 124), d.count >= 108, d.prefix(8) == Data("MComprHD".utf8) else { return nil }
        let version = d[12...15].reduce(0) { $0 << 8 | Int($1) }
        let offset: Int
        switch version {
        case 5 where d.count >= 124: offset = 64
        case 4: offset = 88
        default: return nil
        }
        let sha = d[offset..<(offset + 20)]
        guard sha.contains(where: { $0 != 0 }) else { return nil }
        return sha.map { String(format: "%02x", $0) }.joined()
    }

    /// Which copy of an identical set to keep: one a playlist (.m3u) next to it lists, then one named exactly as
    /// in Redump, then one remembered as matching Redump, then one in a folder per system; otherwise the one with
    /// the shortest name. The rest can go.
    nonisolated static func keeper(of files: [URL], redumpNames: Set<String>, checked: [String: RedumpCache.Entry],
                                   datStamp: String) -> URL {
        func score(_ f: URL) -> Int {
            var s = 0
            let dir = f.deletingLastPathComponent()
            let m3us = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension.lowercased() == "m3u" }
            if m3us.contains(where: { m in
                ((try? String(contentsOf: m, encoding: .utf8)) ?? "").components(separatedBy: .newlines)
                    .contains { $0.trimmingCharacters(in: .whitespaces) == f.lastPathComponent }
            }) { s += 8 }
            let base = f.deletingPathExtension().lastPathComponent
            if redumpNames.contains(where: { Converter.safeFileName($0) == base }) { s += 4 }
            if RedumpCache.result(for: f, in: checked, datStamp: datStamp)?.isMatch == true { s += 2 }
            if Systems.folderNames.contains(f.deletingLastPathComponent().lastPathComponent) { s += 1 }
            return s
        }
        return files.max { a, b in
            let (sa, sb) = (score(a), score(b))
            if sa != sb { return sa < sb }
            if a.lastPathComponent.count != b.lastPathComponent.count { return a.lastPathComponent.count > b.lastPathComponent.count }
            return a.path.localizedStandardCompare(b.path) == .orderedDescending
        } ?? files[0]
    }

    /// A game's title without its tags and disc number: "Racing Lagoon (Japan, Asia) (Disc 1)" → "Racing Lagoon".
    nonisolated static func plainTitle(_ name: String) -> String {
        var t = DiscName.parse(name)?.key ?? name
        if let r = t.range(of: #"\s*[\(\[]"#, options: .regularExpression) { t = String(t[..<r.lowerBound]) }
        return t.trimmingCharacters(in: .whitespaces)
    }

    /// Identical copies (same CHD data, or the same Redump match) among the CHDs and RVZs, and games kept in
    /// more than one version among those and the not-yet-converted originals (same title and disc number).
    nonisolated static func duplicates(compressed: [URL], originals: [URL], checked: [String: RedumpCache.Entry],
                                       datStamp: String) -> ([IdenticalCopies], [Versions]) {
        // Group the CHDs and RVZs that share a data SHA-1 or a Redump match (either joins them).
        var parent = Array(compressed.indices)
        func find(_ i: Int) -> Int { var i = i; while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }; return i }
        var firstWith: [String: Int] = [:]
        var why: [Int: String] = [:]
        for (i, f) in compressed.enumerated() {
            var keys: [(String, String)] = []
            if f.pathExtension.lowercased() == "chd", let sha = chdDataSHA1(f) { keys.append(("data:" + sha, "same disc data")) }
            if case .match(let game) = RedumpCache.result(for: f, in: checked, datStamp: datStamp) {
                keys.append(("redump:" + game, "both match Redump's “\(game)”"))
            }
            for (k, reason) in keys {
                if let j = firstWith[k] {
                    let (a, b) = (find(i), find(j))
                    if a != b { parent[a] = b }
                    why[find(i)] = why[find(i)] ?? reason
                } else { firstWith[k] = i }
            }
        }
        var groups: [Int: [Int]] = [:]
        for i in compressed.indices { groups[find(i), default: []].append(i) }
        var identical: [IdenticalCopies] = []
        var groupOf: [URL: Int] = [:]
        for (root, members) in groups where members.count > 1 {
            let files = members.map { compressed[$0] }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            let reason = why[root] ?? members.compactMap { why[$0] }.first ?? "same disc data"
            identical.append(IdenticalCopies(files: files, why: files.count > 2 ? reason.replacingOccurrences(of: "both match", with: "all match") : reason))
            for f in files { groupOf[f] = identical.count - 1 }
        }
        identical.sort { $0.files[0].lastPathComponent.localizedStandardCompare($1.files[0].lastPathComponent) == .orderedAscending }

        // The same title and disc number in more than one file, unless they're all copies of one disc.
        var byTitle: [String: (title: String, files: [URL])] = [:]
        for f in compressed + originals {
            let name = Converter.gameName(f)
            let title = plainTitle(name)
            let key = PatchLibrary.key(title)
            guard key.count >= 2 else { continue }
            let disc = DiscName.parse(name)?.disc ?? 0
            let k = key + "#\(disc)"
            byTitle[k, default: (disc > 0 ? "\(title) (Disc \(disc))" : title, [])].files.append(f)
        }
        var versions: [Versions] = []
        for (_, v) in byTitle where v.files.count > 1 {
            let groupsHere = Set(v.files.map { groupOf[$0] ?? -1 })
            if groupsHere.count == 1, groupsHere.first != -1 { continue }   // all one identical set
            versions.append(Versions(title: v.title, files: v.files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }))
        }
        versions.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        return (identical, versions)
    }

    /// Games (originals not converted yet, originals with CHDs, and CHDs on their own) with a patch in
    /// the patches folder, leaving out ones whose patched CHD is already there and CHDs that are patched
    /// themselves.
    nonisolated static func patchOffers(patchesFolder: URL, prefer: String?, outputDir: URL?,
                                        unconverted: [URL], leftovers: [Cleanup.Item], chds: [URL]) -> [PatchOffer] {
        let entries = PatchLibrary.index(patchesFolder)
        guard !entries.isEmpty else { return [] }
        let covered = Set(leftovers.flatMap(\.chds).map(\.standardizedFileURL))
        let patchedTag = "(" + (Patcher.tags.map(\.name) + ["Patched"]).joined(separator: "|") + ")"
        let loneCHDs = chds.filter { chd in
            !covered.contains(chd.standardizedFileURL)
                && chd.deletingPathExtension().lastPathComponent.range(of: #"\(\#(patchedTag)\)"#, options: .regularExpression) == nil
        }
        var offers: [PatchOffer] = []
        for game in unconverted + leftovers.map(\.source) + loneCHDs {
            guard let e = PatchLibrary.match(game: game, entries: entries, prefer: prefer) else { continue }
            let inner = e.member.map { URL(fileURLWithPath: $0) } ?? e.url
            let name = Patcher.patchedName(game: game, patch: inner, alsoLookIn: e.member == nil ? nil : e.url.deletingPathExtension().lastPathComponent)
            let dirs = [game.deletingLastPathComponent()] + (outputDir.map { [$0] } ?? [])
            if dirs.contains(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent(name + ".chd").path) }) { continue }
            offers.append(PatchOffer(game: game, patch: e, name: name))
        }
        return offers.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

// MARK: Export

extension LibraryReport {
    /// One row per item: Section, Name, Folder, Details, Size (bytes). Opens in Numbers or Excel.
    nonisolated func csv() -> String {
        var rows = [["Section", "Name", "Folder", "Details", "Size (bytes)"]]
        func add(_ section: String, _ url: URL, name: String? = nil, _ details: String = "", size: Double? = nil) {
            rows.append([section, name ?? url.lastPathComponent, url.deletingLastPathComponent().path, details, size.map { String(Int64($0)) } ?? ""])
        }
        rows.append(["Summary", "CHDs", "", "\(chds.count)", String(Int64(chdBytes))])
        for c in completeness { rows.append(["Redump collection", c.name, "", "have \(c.have.count) of \(c.total)", ""]) }
        for d in damaged { add("Damaged", d.url, d.why, size: totalSize([d.url])) }
        for u in unconverted { add("Not converted yet", u, size: totalSize(Converter.sourceFiles(for: u))) }
        for i in leftovers { add("Originals with CHDs", i.source, "has " + i.chds.map(\.lastPathComponent).joined(separator: ", "), size: i.bytes) }
        for m in missingDiscs {
            rows.append(["Missing discs", m.name, m.dir.path,
                         "has \(m.have.map(String.init).joined(separator: ", ")); missing \(m.missing.map(String.init).joined(separator: ", "))", ""])
        }
        for p in needsPlaylist { rows.append(["Needs a playlist", p.name + ".m3u", p.dir.path, "\(p.discs.count) discs", ""]) }
        for m in missingSBI { add("Missing its LibCrypt file", m.chd, "Redump has \(m.sbi.lastPathComponent)") }
        for o in patchOffers { add("Patches available", o.game, name: o.name + ".chd", "from \(o.game.lastPathComponent) with \(o.patch.member ?? o.patch.name)") }
        for (n, g) in identical.enumerated() {
            for f in g.files { add("Identical copies", f, "set \(n + 1): \(g.why)", size: totalSize([f])) }
        }
        for v in versions {
            for f in v.files { add("Several versions", f, v.title, size: totalSize([f])) }
        }
        for u in redumpNotMatching { add("Don't match Redump", u, size: totalSize([u])) }
        for u in redumpUnchecked { add("Not checked against Redump", u, size: totalSize([u])) }
        func cell(_ s: String) -> String { s.contains(where: { ",\"\n".contains($0) }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s }
        return rows.map { $0.map(cell).joined(separator: ",") }.joined(separator: "\n") + "\n"
    }

    /// The report as plain text, section by section.
    nonisolated func text(folder: URL?) -> String {
        var out = "Converterator Library Report\n"
        if let folder { out += folder.path + "\n" }
        out += Date().formatted(date: .long, time: .shortened) + "\n\n"
        out += "CHDs: \(chds.count) (\(formatBytes(chdBytes)))\n"
        if !completeness.isEmpty {
            out += "\nAgainst Redump's lists:\n"
            for c in completeness { out += "  \(c.name): \(c.have.count) of \(c.total)\n" }
        }
        func section(_ title: String, _ lines: [String]) {
            out += "\n\(title): \(lines.count)\n"
            for l in lines { out += "  \(l)\n" }
        }
        section("Not converted yet", unconverted.map { "\($0.lastPathComponent)  (\($0.deletingLastPathComponent().lastPathComponent))" })
        section("Originals that already have CHDs", leftovers.map { "\($0.source.lastPathComponent)  (\(formatBytes($0.bytes)))" })
        section("Multi-disc games with a disc missing", missingDiscs.map {
            "\($0.name): has disc \($0.have.map(String.init).joined(separator: ", ")); missing \($0.missing.map(String.init).joined(separator: ", "))"
        })
        section("Multi-disc games without a playlist", needsPlaylist.map { "\($0.name) (\($0.discs.count) discs)" })
        if libCryptListed { section("PlayStation games missing their LibCrypt file (.sbi)", missingSBI.map(\.chd.lastPathComponent)) }
        if patchesFolderOn { section("Patches available", patchOffers.map { "\($0.name).chd  from \($0.game.lastPathComponent)" }) }
        section("Identical copies (could free \(formatBytes(identicalBytes)))", identical.map {
            $0.files.map(\.lastPathComponent).joined(separator: " = ") + "  (\($0.why))"
        })
        section("Games in several versions", versions.map { "\($0.title): " + $0.files.map(\.lastPathComponent).joined(separator: ", ") })
        section("Don't match Redump", redumpNotMatching.map(\.lastPathComponent))
        if damageChecked > 0 { section("Damaged (from the last damage check)", damaged.map { "\($0.url.lastPathComponent): \($0.why)" }) }
        out += "\nMatch Redump: \(redumpMatched)   Not checked yet: \(redumpUnchecked.count)\n"
        return out
    }

    /// Every game in Redump's lists for the systems shown, and whether you have it: System, Game, Status, File.
    nonisolated func collectionCSV() -> String {
        var rows = [["System", "Game", "Status", "File"]]
        for c in completeness {
            let all = (Array(c.have.keys) + c.missing).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            for g in all { rows.append([c.name, g, c.have[g] == nil ? "Missing" : "Have", c.have[g]?.path ?? ""]) }
        }
        func cell(_ s: String) -> String { s.contains(where: { ",\"\n".contains($0) }) ? "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : s }
        return rows.map { $0.map(cell).joined(separator: ",") }.joined(separator: "\n") + "\n"
    }
}

@MainActor
final class Library: ObservableObject {
    static let shared = Library()

    @Published var folder: URL?
    @Published private(set) var report: LibraryReport?
    @Published var isScanning = false
    @Published var hasLastSort = Organize.lastSort() != nil
    @Published var status = ""
    @Published var message = ""

    func scan(_ folder: URL) {
        self.folder = folder
        isScanning = true
        message = ""
        let outDir = Converter.shared.outputDir, sevenZip = Converter.shared.sevenZip
        let redump = RedumpDB.shared.index
        let checked = RedumpCache.all()
        let patches = PatchLibrary.shared.active ? PatchLibrary.shared.folder : nil
        let prefer = PatchLibrary.preferredLanguage
        let damage = DamageRecord.all()
        Task.detached {
            let r = LibraryReport.build(folder: folder, outputDir: outDir, sevenZip: sevenZip, log: ConversionLog.load(),
                                        redump: redump, checked: checked, patchesFolder: patches, preferLanguage: prefer,
                                        damageChecks: damage, libCrypt: LibCrypt.known()) { s in
                Task { @MainActor in self.status = s }
            }
            await MainActor.run { self.report = r; self.isScanning = false }
        }
    }

    func rescan() { if let folder { scan(folder) } }

    /// The copies Move Extra Copies to Trash would remove (all but one of each identical set).
    func extraCopies() -> [URL] {
        guard let report else { return [] }
        let names = Set(RedumpDB.shared.index.trackCount.keys), checked = RedumpCache.all(), stamp = RedumpDB.shared.index.stamp
        return report.identical.flatMap { g in
            let keep = LibraryReport.keeper(of: g.files, redumpNames: names, checked: checked, datStamp: stamp)
            return g.files.filter { $0 != keep }
        }
    }

    /// Moves the extra copies to the Trash (the Mac app asks first: see LibrarySort.swift).
    func trashExtraCopies(_ extra: [URL]) {
        var moved = 0, failed: [String] = []
        for f in extra {
            do { try Platform.trash(f); moved += 1 }
            catch { failed.append(f.lastPathComponent) }
        }
        message = "Moved \(moved) extra cop\(moved == 1 ? "y" : "ies") to the Trash." + (failed.isEmpty ? "" : " Couldn't move: \(failed.joined(separator: ", ")).")
        rescan()
    }

    /// Adds every game in the folder to RetroArch's playlists, by system.
    func addToRetroArch() {
        guard let folder else { return }
        let c = Converter.shared
        let (bySystem, unknown) = RetroArch.library(folder, index: RedumpDB.shared.index, checked: RedumpCache.all())
        var added = 0, errors: [String] = []
        for (system, entries) in bySystem {
            do { try RetroArch.add(entries, system: system, folder: c.retroArchPlaylistFolder); added += entries.count }
            catch { errors.append(error.localizedDescription) }
        }
        var parts = ["Added \(added) game\(added == 1 ? "" : "s") to \(bySystem.count) RetroArch playlist\(bySystem.count == 1 ? "" : "s")."]
        if !unknown.isEmpty {
            parts.append("\(unknown.count) couldn't be placed: their system isn't known. Put them in a folder named for the system (like “PlayStation”), or check them against Redump first.")
        }
        parts += errors
        message = parts.joined(separator: " ")
    }


    /// Puts Redump's .sbi next to each LibCrypt game's CHD that doesn't have one.
    func addLibCryptFiles() {
        guard let report else { return }
        var added = 0, failed: [String] = []
        for m in report.missingSBI {
            let dest = m.chd.deletingPathExtension().appendingPathExtension("sbi")
            do { try FileManager.default.copyItem(at: m.sbi, to: dest); added += 1 } catch { failed.append(m.chd.lastPathComponent) }
        }
        message = "Added \(added) LibCrypt file\(added == 1 ? "" : "s")." + (failed.isEmpty ? "" : " Couldn't add: \(failed.joined(separator: ", ")).")
        rescan()
    }

    /// Downloads Redump's LibCrypt files now (they otherwise come with the PlayStation DAT).
    func downloadLibCrypt() {
        message = "Downloading Redump's LibCrypt files…"
        Task {
            do {
                try await LibCrypt.fetch()
                message = "Downloaded Redump's LibCrypt files."
                rescan()
            } catch {
                message = "Couldn't download Redump's LibCrypt files: \(error.localizedDescription)"
            }
        }
    }

    func makePlaylists() {
        guard let report else { return }
        var written = 0
        for dir in Set(report.needsPlaylist.map(\.dir)) { written += Playlist.make(in: dir).count }
        message = "Wrote \(written) playlist\(written == 1 ? "" : "s")."
        rescan()
    }
}
