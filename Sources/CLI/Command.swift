// The converterator command: Converterator's converting and checking, for Terminal, scripts and Linux (a Steam
// Deck, a NAS, over SSH). It runs the same code as the app (Sources/Core) but not its settings: only the options
// given. Redump DATs, the conversion record and remembered results are shared with the app on a Mac.
import Foundation
#if canImport(Glibc)
import Glibc
#endif

let usage = """
converterator \(AppVersion.number): convert and check disc images, as the Converterator app does.

Usage:
  converterator convert [options] <files or folders>…
      Converts disc images (BIN/CUE, GDI, ISO, PBP, ECM, CloneCD, Alcohol, DiscJuggler, Nero, cdrdao, and zip,
      7z or rar archives of them) to CHD, or GameCube/Wii discs to RVZ. CHDs and RVZs given are unpacked back
      to BIN/CUE, GDI or ISO.
        -m, --make chd|cso|zso|pbp|xiso   what to make (default: chd). cso: CSO for PSP games, ZSO for PS2.
        -o, --out <folder>         save there (default: next to each original)
        --verify                   check each file after writing it
        --overwrite                replace files already there (default: skip them)
        --iso cd|dvd               how to treat ISOs (default: tell from the disc)
        --sort-by-system           save each game in a folder per system (PlayStation/, Saturn/…)
        --esde-folders             …named as ES-DE, Batocera and RetroBat name them (psx/, saturn/…)
        --redump-names             name each file after the Redump game it matches
        --no-redump                don't check against Redump while converting
        --no-playlists             don't write .m3u playlists for multi-disc games
        --copy-to <folder>         also copy each finished game there (an SD card, a share…)
        --retroarch[=<folder>]     add games to RetroArch's playlists (or to the playlists in <folder>)
        --trash-originals          move the originals to the Trash once converted (kept if they don't match Redump)
        --verbose                  show what chdman and the other tools say (shown anyway for a game that fails)

  converterator check [--again] [--rename] <files or folders>…
      Checks CHDs and RVZs against Redump. --rename names matches after their Redump games.

  converterator damage [--again] <files or folders>…
      Reads CHDs and GameCube/Wii discs (RVZ, WIA, GCZ) all the way through to find damage.

  converterator report [--csv] [-o <file>] <folder>
      A Library Report of a folder: what's converted, missing, duplicated, damaged… (changes nothing)

  converterator redump update [--systems psx,ps2,…]
  converterator redump status
      Downloads Redump's DATs (needed for checking), or lists the ones there are.
      Systems: \(RedumpDB.systems.map(\.slug).joined(separator: ", ")).

  converterator tools        Lists the tools it uses (chdman, 7-Zip, dolphin-tool…) and where they are.
  converterator --version

Exit status: 0 when everything worked, 1 when something failed (or doesn't match, or is damaged), 2 for a
mistake in the command, 3 when a tool it needs is missing.
"""

struct UsageError: Error { let message: String; init(_ m: String) { message = m } }

/// What a command was given: flags (--verify), options with a value (--out x, -o x, --out=x) and the rest.
struct Options {
    var flags: Set<String> = []
    var values: [String: String] = [:]
    var paths: [String] = []

    init(_ args: [String], flags known: Set<String>, values takesValue: Set<String>, short: [String: String] = [:],
         optionalValue: Set<String> = []) throws {
        var i = 0
        while i < args.count {
            var a = args[i]; i += 1
            if a == "--" { paths += args[i...]; break }
            if let long = short[a] { a = long }
            guard a.hasPrefix("-"), a.count > 1 else { paths.append(a); continue }
            guard a.hasPrefix("--") else { throw UsageError("Unknown option \(a).") }
            var name = String(a.dropFirst(2)), value: String?
            if let eq = name.firstIndex(of: "=") { value = String(name[name.index(after: eq)...]); name = String(name[..<eq]) }
            if takesValue.contains(name) {
                if value == nil {
                    guard i < args.count else { throw UsageError("--\(name) needs a value.") }
                    value = args[i]; i += 1
                }
                values[name] = value
            } else if optionalValue.contains(name) {
                flags.insert(name)
                if let value { values[name] = value }
            } else if known.contains(name) {
                guard value == nil else { throw UsageError("--\(name) doesn't take a value.") }
                flags.insert(name)
            } else {
                throw UsageError("Unknown option --\(name).")
            }
        }
    }

    /// The paths given, as files that are there.
    func files(_ what: String) throws -> [URL] {
        guard !paths.isEmpty else { throw UsageError("Give the \(what): files or folders.") }
        return try paths.map { p in
            let u = URL(fileURLWithPath: (p as NSString).expandingTildeInPath).standardizedFileURL
            guard FileManager.default.fileExists(atPath: u.path) else { throw UsageError("There's nothing at \(p).") }
            return u
        }
    }

    func folder(_ key: String) -> URL? {
        values[key].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL }
    }
}

func printError(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

/// A status line at the bottom while working, on a terminal only (not when the output goes to a file).
@MainActor enum Status {
    static let isTerminal = isatty(1) != 0
    static var shown = false
    static func show(_ s: String) {
        guard isTerminal else { return }
        let width = 100
        let line = s.count > width ? String(s.prefix(width - 1)) + "…" : s
        print("\r\u{1B}[K" + line, terminator: ""); fflush(stdout)
        shown = true
    }
    static func clear() {
        guard shown else { return }
        print("\r\u{1B}[K", terminator: ""); fflush(stdout)
        shown = false
    }
    static func line(_ s: String) { clear(); print(s) }
}

/// Ctrl-C stops what's running (as the app's Stop button does); a second one quits at once.
@MainActor enum Interrupt {
    static var source: DispatchSourceSignal?
    static var count = 0
    static func onInterrupt(_ stop: @escaping @MainActor () -> Void) {
        signal(SIGINT, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        s.setEventHandler {
            MainActor.assumeIsolated {
                count += 1
                if count > 1 { Status.clear(); exit(130) }
                Status.line("Stopping… (press Ctrl-C again to quit now)")
                stop()
            }
        }
        s.resume()
        source = s
    }
}

/// The last few lines a tool wrote, with repeats (a progress line over and over) shown once.
func lastLines(_ lines: [String], count: Int = 12) -> [String] {
    var out: [(String, Int)] = []
    for l in lines { if let last = out.last, last.0 == l { out[out.count - 1].1 += 1 } else { out.append((l, 1)) } }
    return out.suffix(count).map { $0.1 > 1 ? "\($0.0)  (×\($0.1))" : $0.0 }
}

func plural(_ n: Int, _ one: String, _ many: String? = nil) -> String { "\(n) " + (n == 1 ? one : many ?? one + "s") }

@MainActor
func waitWhile(_ busy: () -> Bool, status: () -> String? = { nil }) async {
    while busy() {
        if let s = status() { Status.show(s) }
        try? await Task.sleep(nanoseconds: 250_000_000)
    }
    Status.clear()
}

/// Loads every Redump DAT that's been downloaded (by this tool, or by the app on a Mac).
@MainActor
func loadRedump() async {
    let db = RedumpDB.shared
    await waitWhile({ db.isLoading })
    db.autoDownload = false
    let present = Set(RedumpDB.systems.map(\.slug).filter { FileManager.default.fileExists(atPath: RedumpDB.storedDAT($0).path) })
    if present != db.systems {
        db.systems = present
        await waitWhile({ db.isLoading })
    }
}

// MARK: - Commands

@MainActor
func convert(_ args: [String]) async throws -> Int32 {
    let o = try Options(args, flags: ["verify", "overwrite", "sort-by-system", "esde-folders", "redump-names", "no-redump",
                                      "no-playlists", "trash-originals", "verbose"],
                        values: ["make", "out", "iso", "copy-to"], short: ["-m": "--make", "-o": "--out"], optionalValue: ["retroarch"])
    let urls = try o.files("games to convert")
    let c = Converter.shared
    guard c.toolsReady else {
        printError("chdman wasn't found. Install it (Linux: the mame-tools package; Mac: brew install rom-tools), or put it next to converterator.")
        return 3
    }
    switch (o.values["make"] ?? "chd").lowercased() {
    case "chd": c.outputFormat = .chd
    case "cso": c.outputFormat = .cso; c.csoFormat = .automatic
    case "zso": c.outputFormat = .cso; c.csoFormat = .zso
    case "pbp": c.outputFormat = .pbp
    case "xiso": c.outputFormat = .xiso
    case let other: throw UsageError("--make \(other)? Choose chd, cso, zso, pbp or xiso.")
    }
    switch o.values["iso"]?.lowercased() {
    case nil: c.isoMode = .automatic
    case "cd": c.isoMode = .cd
    case "dvd": c.isoMode = .dvd
    case let other?: throw UsageError("--iso \(other)? Choose cd or dvd.")
    }
    c.outputDir = o.folder("out")
    c.verify = o.flags.contains("verify")
    c.overwrite = o.flags.contains("overwrite")
    c.makeM3U = !o.flags.contains("no-playlists")
    c.organizeBySystem = o.flags.contains("sort-by-system") || o.flags.contains("esde-folders")
    c.systemFolderStyle = o.flags.contains("esde-folders") ? .esde : .readable
    c.copyDestination = o.folder("copy-to")
    c.retroArchPlaylists = o.flags.contains("retroarch")
    c.retroArchFolder = o.folder("retroarch")
    c.trashSources = o.flags.contains("trash-originals")
    c.pbpFolders = false
    await loadRedump()
    let db = RedumpDB.shared
    db.enabled = !o.flags.contains("no-redump")
    db.renameToRedump = o.flags.contains("redump-names")
    db.keepUnmatched = true

    let before = Set(c.jobs.map(\.id))
    c.add(urls)
    let mine = Set(c.jobs.filter { !before.contains($0.id) }.map(\.id))
    guard !mine.isEmpty else {
        print("There's nothing to convert in what was given.")
        return 1
    }
    // (Some are turned down as they're added: a missing track file, say.)
    for j in c.jobs where mine.contains(j.id) && j.state == .failed { print("✗ \(j.url.lastPathComponent): \(j.detail)") }
    // The tools' own lines ("  [chdman] …") only with --verbose, or for a game that fails.
    let verbose = o.flags.contains("verbose")
    // Where the reason says "— see log" (the app's window has one), the tool's own complaint goes in its place.
    var held: [String] = [], said: [String] = []
    Hooks.log = { line in
        var line = line
        if line.hasPrefix("  [") { said.append(line); if said.count > 500 { said.removeFirst(100) } }
        if !verbose && line.hasPrefix("  [") { held.append(line); return }
        if line.hasPrefix("✗"), let colon = line.range(of: ": ") {
            let game = Converter.gameName(URL(fileURLWithPath: String(line[line.index(line.startIndex, offsetBy: 2)..<colon.lowerBound])))
            line = String(line[..<colon.upperBound]) + Converter.reason(String(line[colon.upperBound...]), toolLines: said, game: game)
        }
        if line.hasPrefix("✗") { lastLines(held).forEach(Status.line) }
        if line.hasPrefix("▶") || line.hasPrefix("✓") || line.hasPrefix("✗") { held = []; said = [] }
        Status.line(line)
    }
    Interrupt.onInterrupt { c.cancel() }
    c.start()
    await waitWhile({ c.isRunning }, status: {
        guard let j = c.jobs.first(where: { mine.contains($0.id) && $0.state == .working }) else { return nil }
        let n = c.jobs.filter { mine.contains($0.id) && ($0.state == .done || $0.state == .failed) }.count + 1
        return "[\(n)/\(mine.count)] \(j.url.lastPathComponent): \(j.detail)"
    })
    let jobs = c.jobs.filter { mine.contains($0.id) }
    let done = jobs.filter { $0.state == .done }.count, failed = jobs.filter { $0.state == .failed }
    var summary = "Done: \(done) of \(plural(jobs.count, "game")) converted."
    if !failed.isEmpty { summary += " \(failed.count) failed." }
    if let saved = c.batchSavedText { summary += " " + saved.prefix(1).uppercased() + saved.dropFirst() + "." }
    print(summary)
    return failed.isEmpty && done == jobs.count ? 0 : 1
}

@MainActor
func check(_ args: [String]) async throws -> Int32 {
    let o = try Options(args, flags: ["again", "rename"], values: [])
    let urls = try o.files("CHDs or RVZs to check")
    await loadRedump()
    guard !RedumpDB.shared.index.isEmpty else {
        printError("No Redump DATs yet. Download them with: converterator redump update")
        return 3
    }
    let m = CHDCheck.shared
    m.clear()
    m.add(urls)
    guard !m.items.isEmpty else { print("There are no CHDs or RVZs in what was given."); return 1 }
    m.recheck = o.flags.contains("again")
    Interrupt.onInterrupt { m.cancel() }
    m.start()
    await waitWhile({ m.isRunning }, status: {
        guard let i = m.items.first(where: { $0.state == .checking }) else { return nil }
        return "Checking \(i.url.lastPathComponent)… \(Int(i.progress * 100))%"
    })
    var matches = 0, other = 0, failed = 0
    for item in m.items {
        switch (item.state, item.result) {
        case (.done, let r?):
            if r.isMatch { matches += 1 } else { other += 1 }
            print("\(r.isMatch ? "✓" : "✗") \(item.url.lastPathComponent): \(r.long)\(item.remembered ? " (checked before)" : "")")
        case (.failed, _):
            failed += 1
            print("? \(item.url.lastPathComponent): couldn't be checked\(item.error.map { " (\($0))" } ?? "")")
        default:
            break
        }
    }
    if o.flags.contains("rename"), !m.renameable.isEmpty {
        m.renameMatches()
        print(m.message)
    }
    print("\(matches) of \(m.items.count) match Redump." + (other > 0 ? " \(other) don't." : "") + (failed > 0 ? " \(failed) couldn't be checked." : ""))
    return other == 0 && failed == 0 ? 0 : 1
}

@MainActor
func damage(_ args: [String]) async throws -> Int32 {
    let o = try Options(args, flags: ["again"], values: [])
    let urls = try o.files("files to check")
    let m = DamageCheck.shared
    m.clear()
    m.add(urls)
    guard !m.items.isEmpty else { print("There are no CHD, RVZ, WIA or GCZ files in what was given."); return 1 }
    m.recheck = o.flags.contains("again")
    Interrupt.onInterrupt { m.cancel() }
    m.start()
    await waitWhile({ m.isRunning }, status: {
        guard let i = m.items.first(where: { $0.state == .checking }) else { return nil }
        return "Reading \(i.url.lastPathComponent)…" + (i.progress.map { " \(Int($0 * 100))%" } ?? "")
    })
    for item in m.items {
        switch item.state {
        case .ok: print("✓ \(item.url.lastPathComponent)" + (item.remembered != nil ? " (found undamaged recently, not read again)" : ""))
        case .damaged: print("✗ \(item.url.lastPathComponent): damaged" + (item.why.map { " (\($0))" } ?? ""))
        case .failed: print("? \(item.url.lastPathComponent): couldn't be checked" + (item.why.map { " (\($0))" } ?? ""))
        default: break
        }
    }
    print(m.message)
    return m.items.allSatisfy { $0.state == .ok } ? 0 : 1
}

@MainActor
func report(_ args: [String]) async throws -> Int32 {
    let o = try Options(args, flags: ["csv"], values: ["out"], short: ["-o": "--out"])
    guard let dir = try o.files("folder to report on").first, o.paths.count == 1 else { throw UsageError("Give one folder.") }
    await loadRedump()
    let c = Converter.shared
    let outDir = c.outputDir, sevenZip = c.sevenZip
    let redump = RedumpDB.shared.index, checked = RedumpCache.all(), damage = DamageRecord.all()
    let csv = o.flags.contains("csv")
    let text: String = await Task.detached {
        let r = LibraryReport.build(folder: dir, outputDir: outDir, sevenZip: sevenZip, log: ConversionLog.load(),
                                    redump: redump, checked: checked, patchesFolder: nil, preferLanguage: nil,
                                    damageChecks: damage, libCrypt: LibCrypt.known()) { s in
            Task { @MainActor in Status.show(s) }
        }
        return csv ? r.csv() : r.text(folder: dir)
    }.value
    Status.clear()
    if let out = o.values["out"] {
        try text.write(toFile: (out as NSString).expandingTildeInPath, atomically: true, encoding: .utf8)
        print("Saved the report to \(out).")
    } else {
        print(text)
    }
    return 0
}

@MainActor
func redump(_ args: [String]) async throws -> Int32 {
    guard let sub = args.first else { throw UsageError("redump update, or redump status?") }
    let db = RedumpDB.shared
    switch sub {
    case "update":
        let o = try Options(Array(args.dropFirst()), flags: [], values: ["systems"])
        await loadRedump()
        var wanted = db.systems.isEmpty ? RedumpDB.defaultSystems : db.systems
        if let list = o.values["systems"] {
            let slugs = Set(list.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
            let unknown = slugs.subtracting(RedumpDB.systems.map(\.slug))
            guard unknown.isEmpty else { throw UsageError("Unknown system \(unknown.sorted().joined(separator: ", ")). Choose from: \(RedumpDB.systems.map(\.slug).joined(separator: ", ")).") }
            wanted = slugs
        }
        db.systems = wanted
        await waitWhile({ db.isLoading })
        print("Checking redump.org for: " + wanted.sorted().map(RedumpDB.systemName).joined(separator: ", "))
        db.autoDownload = true   // (starts the download)
        await waitWhile({ db.isDownloading }, status: { db.downloadStatus })
        db.autoDownload = false
        await waitWhile({ db.isLoading })
        print(db.downloadStatus)
        print("\(db.index.gameCount) games in \(plural(db.dats.count, "DAT")).")
        return db.downloadStatus.hasPrefix("Couldn't") ? 1 : 0
    case "status":
        await loadRedump()
        if db.dats.isEmpty { print("No Redump DATs yet. Download them with: converterator redump update"); return 0 }
        for d in db.dats.sorted(by: { ($0.system ?? "") < ($1.system ?? "") }) {
            let slug = d.system ?? ""
            print("\(RedumpDB.systemName(slug)): \(d.games) games" + (db.datDate(slug).map { ", from \($0)" } ?? ""))
        }
        print(LibCrypt.isDownloaded ? "LibCrypt files: \(LibCrypt.known().count)" : "LibCrypt files: not downloaded (they come with PlayStation)")
        print("Kept in \(RedumpDB.storage.path)")
        return 0
    default:
        throw UsageError("redump \(sub)? Use redump update or redump status.")
    }
}

@MainActor
func tools() -> Int32 {
    let list: [(String, String)] = [("chdman", "everything (CHDs)"), ("7zz", ".7z and .rar archives"), ("dolphin-tool", "GameCube and Wii (RVZ)"),
                                    ("maxcso", "CSO and ZSO"), ("xdelta3", "xdelta patches"), ("psxpackager", "PBP files")]
    var missingNeeded = false
    for (name, use) in list {
        let found = Converter.findTool(name) ?? (name == "7zz" ? Converter.findTool("7z") : nil)
        print("\(name.padding(toLength: 13, withPad: " ", startingAt: 0)) \(found?.path ?? "not found")  (\(use))")
        if name == "chdman" && found == nil { missingNeeded = true }
    }
    #if os(Linux)
    print("\nOn Linux: chdman is in the mame-tools package (apt install mame-tools), 7-Zip in 7zip, xdelta3 in xdelta3.")
    #endif
    print("Data (Redump DATs, conversion record): \(AppPaths.dataDir.path)")
    return missingNeeded ? 3 : 0
}

@main
enum ConverteratorCommand {
    @MainActor static func main() async {
        setvbuf(stdout, nil, _IOLBF, 0)
        // Its own settings, never the app's (see AppDefaults), and no saved queue.
        let settings = ProcessInfo.processInfo.environment["CONVERTERATOR_SETTINGS"] ?? "converterator-command" // the tests' own
        AppDefaults.store = UserDefaults(suiteName: settings) ?? .standard
        Converter.keepsQueue = false
        var args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else { print(usage); exit(2) }
        args.removeFirst()
        do {
            let status: Int32
            switch command {
            case "convert": status = try await convert(args)
            case "check": status = try await check(args)
            case "damage": status = try await damage(args)
            case "report": status = try await report(args)
            case "redump": status = try await redump(args)
            case "tools": status = tools()
            case "help", "-h", "--help": print(usage); status = 0
            case "version", "-v", "--version": print("converterator \(AppVersion.number)"); status = 0
            default: throw UsageError("Unknown command “\(command)”.")
            }
            exit(status)
        } catch let e as UsageError {
            printError(e.message + "\nRun converterator --help to see how to use it.")
            exit(2)
        } catch {
            printError(error.localizedDescription)
            exit(1)
        }
    }
}
