// Converterator's tests. Built and run by tests/test.sh, which makes the sample files first.
// Arguments: <fixtures folder> <scratch folder> [--network] <repo folder>
import Foundation
#if canImport(AppKit)
import AppKit
import AppIntents
import ImageIO
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(Compression)
import Compression
#endif
#if canImport(Glibc)
import Glibc
#endif

var failures = 0, passes = 0
func check(_ ok: Bool, _ what: String, _ detail: @autoclosure () -> String = "") {
    TestWatch.shared.mark(what)
    if ok { passes += 1; print("  ✓ \(what)") }
    else { failures += 1; print("  ✗ \(what)\(detail().isEmpty ? "" : " — \(detail())")") }
}
func section(_ name: String) { TestWatch.shared.mark(name); print("\n\(name)") }

/// If the tests stop moving (something waiting forever), says after which check, with the last lines logged and
/// what's running, and stops: better than sitting until CI gives up with nothing printed.
final class TestWatch: @unchecked Sendable {
    static let shared = TestWatch()
    private let lock = NSLock()
    private var last = Date(), what = "starting", log: [String] = []
    func mark(_ s: String) { lock.lock(); last = Date(); what = s; lock.unlock() }
    func logLine(_ s: String) { lock.lock(); log.append(s); if log.count > 40 { log.removeFirst(log.count - 40) }; lock.unlock() }
    func start(limit: TimeInterval) {
        Thread.detachNewThread { [self] in
            while true {
                Thread.sleep(forTimeInterval: 5)
                lock.lock(); let idle = Date().timeIntervalSince(last), w = what, l = log; lock.unlock()
                guard idle > limit else { continue }
                print("\n  ✗ STUCK: nothing happened for \(Int(idle)) seconds after “\(w)”. The last lines logged:")
                for s in l { print("    \(s)") }
                print("  Running now:")
                fflush(stdout)
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-eo", "pid,ppid,etime,args"]
                try? p.run(); p.waitUntilExit()
                exit(1)
            }
        }
    }
}
/// Whether the tools a section needs are here. On a Mac they always are (the app bundles them, so a missing one
/// should fail); on Linux a section needing one that isn't installed is skipped, and the summary says so.
var skippedSections: [String] = []
func has(_ tools: String...) -> Bool {
    let missing = tools.filter { Converter.findTool($0) == nil }
    #if os(macOS)
    return true
    #else
    guard missing.isEmpty else {
        skippedSections.append(missing.joined(separator: ", "))
        print("  – skipped: needs \(missing.joined(separator: ", ")), which isn't installed")
        return false
    }
    return true
    #endif
}
/// A zip of a folder's contents, or of one file.
func makeZip(_ source: URL, _ zip: URL) {
    #if os(macOS)
    _ = Platform.run("/usr/bin/ditto", ["-c", "-k", source.path, zip.path])
    #else
    var isDir: ObjCBool = false
    _ = FileManager.default.fileExists(atPath: source.path, isDirectory: &isDir)
    let p = Process(); p.executableURL = Converter.findTool("zip")
    p.currentDirectoryURL = isDir.boolValue ? source : source.deletingLastPathComponent()
    p.arguments = ["-q", "-r", zip.path, isDir.boolValue ? "." : source.lastPathComponent]
    try? p.run(); p.waitUntilExit()
    #endif
}

let fm = FileManager.default
func url(_ path: String) -> URL { URL(fileURLWithPath: path) }
func exists(_ u: URL) -> Bool { fm.fileExists(atPath: u.path) }
/// Converterator's temporary folders that exist right now.
func tempFolders() -> Set<String> {
    Set(((try? fm.contentsOfDirectory(atPath: NSTemporaryDirectory())) ?? []).filter {
        ($0.hasPrefix("converterator-") && !$0.hasPrefix("converterator-tests")) || $0.hasPrefix("pbp2chd-")
    })
}
func sha1(_ u: URL) -> String? { RedumpResult.sha1Hex(of: u) { _ in } }
/// A fresh folder with copies of the given fixture files (relative paths keep their subfolders).
func workspace(_ name: String, from fixtures: URL, _ files: [String], into work: URL) -> URL {
    let dir = work.appendingPathComponent(name)
    try? fm.removeItem(at: dir)
    try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
    for f in files {
        let dest = dir.appendingPathComponent((f as NSString).lastPathComponent)
        try! fm.copyItem(at: fixtures.appendingPathComponent(f), to: dest)
    }
    return dir
}
@MainActor func runBatch(_ urls: [URL]) async -> [Job] {
    let c = Converter.shared
    c.clearAll()
    c.add(urls)
    c.start()
    while c.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
    return c.jobs
}
/// The job whose file path ends with `suffix` ("convert/game.cue", or just "ps2.iso").
func job(_ jobs: [Job], _ suffix: String) -> Job? { jobs.first { $0.url.path.hasSuffix("/" + suffix) } }
@MainActor func tags(_ chd: URL) -> String {
    let p = Process(); p.executableURL = Converter.findTool("chdman"); p.arguments = ["info", "-i", chd.path]
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    try? p.run(); let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); p.waitUntilExit()
    return out
}

/// A made-up original Xbox disc: an XDVDFS file system (at 0x18300000 like a Redump dump, or at 0 like an XISO)
/// with files spread out among filler, so packing them makes it smaller. `files` maps "Folder/Name" to contents;
/// a path ending in "/" is an empty folder. Each folder's table is a chain of entries (a valid, if lopsided, tree)
/// that never crosses a sector, so a big folder's table spans several sectors.
func makeXbox(_ url: URL, redump: Bool, files: [String: [UInt8]]) {
    let base: UInt64 = redump ? XISO.redumpOffset : 0
    var nextSector: UInt32 = 40
    var image: [UInt64: [UInt8]] = [:]   // byte offset → bytes
    func le32(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * UInt32($0))) } }
    func alloc(_ bytes: [UInt8]) -> UInt32 {
        let at = nextSector
        image[base + UInt64(at) * 2048] = bytes
        nextSector += UInt32(max(1, (bytes.count + 2047) / 2048)) + 3   // with filler between
        return at
    }
    // Folder tree: path → children names
    var children: [String: Set<String>] = ["": []]
    for path in files.keys {
        let parts = path.split(separator: "/").map(String.init)
        for i in parts.indices {
            let parent = parts[0..<i].joined(separator: "/")
            children[parent, default: []].insert(parts[i])
            if i < parts.count - 1 || path.hasSuffix("/") { children[parts[0...i].joined(separator: "/"), default: []] = children[parts[0...i].joined(separator: "/")] ?? [] }
        }
    }
    func table(_ folder: String) -> (sector: UInt32, size: UInt32) {
        let names = (children[folder] ?? []).sorted { $0.uppercased() < $1.uppercased() }
        if names.isEmpty { return (0, 0) }
        var entries: [(name: String, sector: UInt32, size: UInt32, dir: Bool)] = []
        for n in names {
            let path = folder.isEmpty ? n : folder + "/" + n
            if children[path] != nil {
                let t = table(path); entries.append((n, t.sector, t.size, true))
            } else {
                let data = files[path] ?? []
                entries.append((n, data.isEmpty ? 0 : alloc(data), UInt32(data.count), false))
            }
        }
        var bytes: [UInt8] = []
        var offsets: [Int] = []
        for e in entries {
            let len = (14 + e.name.utf8.count + 3) / 4 * 4
            if bytes.count / 2048 != (bytes.count + len - 1) / 2048 { bytes += [UInt8](repeating: 0xFF, count: 2048 - bytes.count % 2048) }
            offsets.append(bytes.count)
            bytes += [UInt8](repeating: 0, count: len)
        }
        for (i, e) in entries.enumerated() {
            let o = offsets[i]
            let right = i + 1 < entries.count ? UInt16(offsets[i + 1] / 4) : 0
            bytes[o + 2] = UInt8(right & 0xFF); bytes[o + 3] = UInt8(right >> 8)
            bytes.replaceSubrange((o + 4)..<(o + 8), with: le32(e.sector))
            bytes.replaceSubrange((o + 8)..<(o + 12), with: le32(e.size))
            bytes[o + 12] = e.dir ? 0x10 : 0x20
            bytes[o + 13] = UInt8(e.name.utf8.count)
            bytes.replaceSubrange((o + 14)..<(o + 14 + e.name.utf8.count), with: Array(e.name.utf8))
        }
        let pad = (2048 - bytes.count % 2048) % 2048
        let size = UInt32(bytes.count)
        return (alloc(bytes + [UInt8](repeating: 0xFF, count: pad)), size)
    }
    let root = table("")
    var volume = XISO.magic + le32(root.sector) + le32(root.size) + [UInt8](repeating: 0, count: 2048 - 28)
    volume.replaceSubrange(0x7EC..<(0x7EC + 20), with: XISO.magic)
    image[base + 32 * 2048] = volume
    let end = base + UInt64(nextSector + 100) * 2048
    fm.createFile(atPath: url.path, contents: nil)
    let h = try! FileHandle(forWritingTo: url)
    if redump { try! h.seek(toOffset: 0x1000); try! h.write(contentsOf: Data(repeating: 0x5A, count: 4096)) }   // "video partition"
    // Filler everywhere in the game partition, then the real data over it.
    try! h.seek(toOffset: base); try! h.write(contentsOf: Data((0..<Int(end - base)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 3) }))
    for (at, bytes) in image { try! h.seek(toOffset: at); try! h.write(contentsOf: Data(bytes)) }
    try! h.close()
}

@main struct Tests {
    @MainActor static func main() async {
        #if canImport(AppKit)
        _ = NSApplication.shared
        #endif
        setvbuf(stdout, nil, _IOLBF, 0)   // (each line as it's printed, even into a pipe)
        Hooks.log = { TestWatch.shared.logLine($0) }
        TestWatch.shared.start(limit: Double(ProcessInfo.processInfo.environment["CONVERTERATOR_TEST_STUCK_SECONDS"] ?? "") ?? 240)
        let args = CommandLine.arguments
        let F = url(args[1]), W = url(args[2])
        let network = args.contains("--network")
        let repo = url(args.last!)
        try? fm.createDirectory(at: W, withIntermediateDirectories: true)

        let c = Converter.shared
        let db = RedumpDB.shared
        Converter.stallTimeout = 6
        db.autoDownload = false
        db.systems = []
        c.verify = false; c.overwrite = false; c.trashSources = false; c.outputDir = nil; c.makeM3U = true; c.isoMode = .automatic
        db.enabled = false; db.renameToRedump = false
        check(c.chdman != nil, "chdman found")

        // MARK: Names
        section("Disc names")
        let names: [(String, String?, Int?)] = [
            ("Game (USA) (Disc 2)", "Game (USA)", 2), ("Game (Disc 2 of 3)", "Game", 2),
            ("Armored Core - Master of Arena - Disc 2", "Armored Core - Master of Arena", 2),
            ("Final Fantasy VII CD2", "Final Fantasy VII", 2), ("Game_Disc3", "Game", 3),
            ("Discworld (USA)", nil, nil), ("Disc Station", nil, nil),
        ]
        for (n, key, disc) in names {
            let p = DiscName.parse(n)
            check(p?.key == key && p?.disc == disc, "“\(n)”", "got \(p.map { "\($0.key) / \($0.disc)" } ?? "none")")
        }
        check(Converter.safeFileName("A: B / C") == "A - B - C", "Redump names made safe for files")
        #if os(macOS)
        check(UpdateChecker.isNewer("1.10.0", than: "1.9.0") && !UpdateChecker.isNewer("1.9.0", than: "1.10.0")
              && UpdateChecker.isNewer("v2.0", than: "1.99.9") && !UpdateChecker.isNewer("1.9", than: "1.9.0"),
              "version comparison (1.10 is newer than 1.9)")
        #endif

        // MARK: ISO type
        section("ISO: CD or DVD")
        for (n, dvd) in [("psp", true), ("ps2", true), ("ps1", false), ("plain", false), ("big", true)] {
            let (isDVD, why) = Converter.isoLooksLikeDVD(F.appendingPathComponent("\(n).iso"))
            check(isDVD == dvd, "\(n).iso → \(dvd ? "DVD" : "CD")", why)
        }

        // MARK: Converting
        section("Converting")
        c.verify = true
        let conv = workspace("convert", from: F, ["cd/game.cue", "cd/game.bin", "ps2.iso", "plain.iso"], into: W)
        // An existing damaged CHD next to a source: verify must stop chdman and fail it, keeping the file.
        let broken = workspace("broken", from: F, ["cd/game.cue", "cd/game.bin"], into: W)
        try! fm.copyItem(at: F.appendingPathComponent("chd/bad.chd"), to: broken.appendingPathComponent("game.chd"))
        // A cue whose track file is missing
        let missing = W.appendingPathComponent("missing"); try? fm.createDirectory(at: missing, withIntermediateDirectories: true)
        try! "FILE \"gone.bin\" BINARY\n  TRACK 01 MODE2/2352\n    INDEX 01 00:00:00\n".write(to: missing.appendingPathComponent("gone.cue"), atomically: true, encoding: .utf8)
        // And one that lists no tracks (chdman would spin on it at "nan%" until the stall stop)
        try! Data(count: 2352 * 20).write(to: missing.appendingPathComponent("notracks.bin"))
        try! "FILE \"notracks.bin\" BINARY\n".write(to: missing.appendingPathComponent("notracks.cue"), atomically: true, encoding: .utf8)
        var jobs = await runBatch([conv, broken.appendingPathComponent("game.cue"), missing.appendingPathComponent("gone.cue"),
                                   missing.appendingPathComponent("notracks.cue")])
        check(job(jobs, "convert/game.cue")?.state == .done && exists(conv.appendingPathComponent("game.chd")), "CUE → CHD", job(jobs, "convert/game.cue")?.detail ?? "")
        check(job(jobs, "ps2.iso")?.state == .done && tags(conv.appendingPathComponent("ps2.chd")).contains("Tag='DVD '"), "PS2 ISO → DVD CHD")
        check(tags(conv.appendingPathComponent("ps2.chd")).contains("2,048 bytes"), "DVD CHD uses 2048-byte hunks")
        check(tags(conv.appendingPathComponent("plain.chd")).contains("Tag='CHT2'"), "plain ISO → CD CHD")
        check(job(jobs, "convert/game.cue")?.detail.contains("verified") == true, "Verify runs after writing")
        let brokenJob = jobs.first { $0.url.path.contains("/broken/") }
        check(brokenJob?.state == .failed && brokenJob?.detail.contains("stopped responding") == true, "damaged existing CHD stops the watchdog", brokenJob?.detail ?? "")
        check(exists(broken.appendingPathComponent("game.chd")), "damaged CHD that already existed is kept")
        check(job(jobs, "gone.cue")?.detail.contains("Missing track file: gone.bin") == true, "missing track file flagged", job(jobs, "gone.cue")?.detail ?? "")
        check(job(jobs, "notracks.cue")?.state == .failed && job(jobs, "notracks.cue")?.detail == Converter.noTracksCue
              && !Converter.cueHasNoTracks(F.appendingPathComponent("cd/game.cue")),
              "a .cue that lists no tracks is turned down, not left to chdman", job(jobs, "notracks.cue")?.detail ?? "")
        c.verify = false

        // MARK: Folder scans and archives
        section("Folder scans and archives")
        let tempBefore = tempFolders()
        let arch = workspace("archives", from: F, ["zip/one.zip", "zip/two.zip", "zip/snes.zip", "chd/game.chd"], into: W)
        c.clearAll(); c.add([arch])
        let found = Set(c.jobs.map(\.url.lastPathComponent))
        check(found == ["one.zip", "two.zip"], "folder scan picks disc zips, skips cartridge zip and .chd", "\(found.sorted())")
        try? fm.removeItem(at: arch.appendingPathComponent("game.chd"))
        jobs = await runBatch([arch.appendingPathComponent("one.zip"), arch.appendingPathComponent("two.zip")])
        check(job(jobs, "one.zip")?.state == .done && exists(arch.appendingPathComponent("game.chd")), "zip with a game in a subfolder")
        check(exists(arch.appendingPathComponent("alpha.chd")) && exists(arch.appendingPathComponent("beta.chd")), "zip with two games")
        let leftovers = tempFolders().subtracting(tempBefore)
        check(leftovers.isEmpty, "temporary files cleaned up", "\(leftovers.sorted())")

        // MARK: 7z and RAR (bundled 7-Zip)
        section("7z and RAR")
        let rw = workspace("rar", from: F, ["rar/one.rar", "rar/Split Game.part1.rar", "rar/Split Game.part2.rar",
                                            "rar/Split Game.part3.rar", "zip/seven.7z"], into: W)
        let part1 = rw.appendingPathComponent("Split Game.part1.rar")
        check(c.sevenZip?.path.contains("/vendor/7zz-") == true, "uses the bundled 7-Zip", c.sevenZip?.path ?? "none")
        c.clearAll(); c.add([rw])
        let rarFound = c.jobs.map(\.url.lastPathComponent).sorted()
        check(rarFound == ["Split Game.part1.rar", "one.rar", "seven.7z"], "folder scan: .rar, .7z, and only part 1 of a split archive", "\(rarFound)")
        c.clearAll(); c.add([rw.appendingPathComponent("Split Game.part3.rar")])
        check(c.jobs.map(\.url.lastPathComponent) == ["Split Game.part1.rar"], "a dropped later part adds part 1")
        c.clearAll(); c.add([part1, rw.appendingPathComponent("Split Game.part2.rar")])
        check(c.jobs.count == 1, "dropping every part adds the archive once", "\(c.jobs.map(\.url.lastPathComponent))")
        check(Converter.sourceFiles(for: part1).map(\.lastPathComponent)
              == ["Split Game.part1.rar", "Split Game.part2.rar", "Split Game.part3.rar"], "all three parts belong to the archive")
        let gameSize = totalSize([F.appendingPathComponent("cd/game.cue"), F.appendingPathComponent("cd/game.bin")])
        check(Converter.spaceNeeded(for: rw.appendingPathComponent("one.rar")).temp == gameSize, "unpacked size read from the .rar",
              "\(Converter.spaceNeeded(for: rw.appendingPathComponent("one.rar")).temp) vs \(gameSize)")
        let tempBeforeRar = tempFolders()
        jobs = await runBatch([rw])
        check(job(jobs, "one.rar")?.state == .done && exists(rw.appendingPathComponent("game.chd")), "RAR with a game in a subfolder", job(jobs, "one.rar")?.detail ?? "")
        check(job(jobs, "Split Game.part1.rar")?.state == .done && exists(rw.appendingPathComponent("Two.chd")), "RAR split over three parts",
              job(jobs, "Split Game.part1.rar")?.detail ?? "")
        check(job(jobs, "seven.7z")?.state == .done && exists(rw.appendingPathComponent("alpha.chd")), "7z", job(jobs, "seven.7z")?.detail ?? "")
        let rarScan = Cleanup.scanSources(in: rw, outputDir: nil, sevenZip: c.sevenZip)
        let splitItem = rarScan.converted.first { $0.source.lastPathComponent == "Split Game.part1.rar" }
        check(splitItem?.files.count == 3 && rarScan.converted.count == 3 && rarScan.unconverted.isEmpty,
              "Clean Up Originals: a split archive is one original with all its parts",
              "\(rarScan.converted.map { "\($0.source.lastPathComponent): \($0.files.count)" }) / \(rarScan.unconverted)")
        check(tempFolders().subtracting(tempBeforeRar).isEmpty, "temporary files cleaned up")

        // MARK: ECM
        section("ECM")
        let ecmBin = F.appendingPathComponent("ecm/ECM Game.bin"), ecmFile = F.appendingPathComponent("ecm/ECM Game.bin.ecm")
        check(ECM.isECM(ecmFile) && !ECM.isECM(ecmBin), "recognised by its signature")
        check(ECM.decodedName(ecmFile) == "ECM Game.bin" && ECM.gameName(ecmFile) == "ECM Game", "names: Game.bin.ecm → Game.bin → Game")
        let decoded = W.appendingPathComponent("decoded.bin")
        do {
            try ECM.decode(ecmFile, to: decoded)
            check(sha1(decoded) == sha1(ecmBin), "decodes to the original image (Mode 1, Mode 2 Form 1 and Form 2, damaged and plain sectors)")
        } catch { check(false, "decodes to the original image", "\(error)") }
        do {
            try ECM.decode(F.appendingPathComponent("ecm/damaged.bin.ecm"), to: decoded)
            check(false, "a damaged ECM file is refused")
        } catch let e as ECM.DecodeError {
            check(e.message.contains("damaged"), "a damaged ECM file is refused", e.message)
        } catch { check(false, "a damaged ECM file is refused", "\(error)") }
        let ew = workspace("ecm", from: F, ["ecm/ECM Game.cue", "ecm/ECM Game.bin.ecm"], into: W)
        let lone = workspace("ecm-lone", from: F, ["ecm/lone/Lone Game.bin.ecm"], into: W)
        let ez = workspace("ecm-zip", from: F, ["ecm/zip/zipped.zip"], into: W)
        let ecmCue = ew.appendingPathComponent("ECM Game.cue")
        check(Converter.missingTracks(for: ecmCue).isEmpty, "a track kept as .ecm isn't missing")
        check(Converter.sourceFiles(for: ecmCue).map(\.lastPathComponent) == ["ECM Game.cue", "ECM Game.bin.ecm"], "the .ecm is one of the game's files")
        check(Converter.spaceNeeded(for: ecmCue).temp > 0, "room is needed to expand it")
        c.clearAll(); c.add([ew, lone, ez])
        let ecmFound = c.jobs.map(\.url.lastPathComponent).sorted()
        check(ecmFound == ["ECM Game.cue", "Lone Game.bin.ecm", "zipped.zip"], "folder scan: the .cue (not its .ecm), a lone .ecm, a zip with ECM inside", "\(ecmFound)")
        c.clearAll(); c.add([ew.appendingPathComponent("ECM Game.bin.ecm")])
        check(c.jobs.map(\.url.lastPathComponent) == ["ECM Game.cue"], "a dropped .ecm goes through its .cue")
        let tempBeforeECM = tempFolders()
        jobs = await runBatch([ecmCue, lone.appendingPathComponent("Lone Game.bin.ecm"), ez.appendingPathComponent("zipped.zip")])
        @MainActor func discBin(_ chd: URL) async -> String? {
            let out = W.appendingPathComponent("ecm-check-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: out) }
            guard case .success(let disc) = await Converter.unpackCHD(chd, into: out, chdman: c.chdman!),
                  let bin = Converter.sourceFiles(for: disc).dropFirst().first else { return nil }
            return sha1(bin)
        }
        let original = sha1(ecmBin)
        for (j, chd, what) in [("ECM Game.cue", ew.appendingPathComponent("ECM Game.chd"), ".cue with an .ecm track"),
                               ("Lone Game.bin.ecm", lone.appendingPathComponent("Lone Game.chd"), "lone .bin.ecm (a .cue made for it)"),
                               ("zipped.zip", ez.appendingPathComponent("ECM Game.chd"), "zip with a .cue and an .ecm inside")] {
            let ok = job(jobs, j)?.state == .done
            let same = ok ? await discBin(chd) == original : false
            check(ok && same, "\(what) → CHD holding the original image", job(jobs, j)?.detail ?? "")
        }
        check(job(jobs, "ECM Game.cue")?.bytesIn == totalSize([ecmCue, ew.appendingPathComponent("ECM Game.bin.ecm")]),
              "savings compare the CHD with the .ecm on disk")
        check(tempFolders().subtracting(tempBeforeECM).isEmpty, "temporary files cleaned up")
        let ecmScan = Cleanup.scanSources(in: ew, outputDir: nil, sevenZip: nil)
        check(ecmScan.converted.map(\.source.lastPathComponent) == ["ECM Game.cue"] && ecmScan.converted.first?.files.count == 2,
              "Clean Up Originals: the .cue and its .ecm", "\(ecmScan.converted.map(\.source.lastPathComponent))")
        let loneScan = Cleanup.scanSources(in: lone, outputDir: nil, sevenZip: nil)
        check(loneScan.converted.map(\.source.lastPathComponent) == ["Lone Game.bin.ecm"], "Clean Up Originals: a lone .ecm")
        c.clearAll()

        // MARK: Playlists
        section("Playlists")
        let discs = W.appendingPathComponent("discs"); try? fm.createDirectory(at: discs, withIntermediateDirectories: true)
        for n in 1...2 {
            try! fm.copyItem(at: F.appendingPathComponent("cd/game.bin"), to: discs.appendingPathComponent("Game G (Disc \(n)).bin"))
            try! "FILE \"Game G (Disc \(n)).bin\" BINARY\n  TRACK 01 MODE2/2352\n    INDEX 01 00:00:00\n"
                .write(to: discs.appendingPathComponent("Game G (Disc \(n)).cue"), atomically: true, encoding: .utf8)
        }
        _ = await runBatch([discs])
        let m3u = (try? String(contentsOf: discs.appendingPathComponent("Game G.m3u"), encoding: .utf8)) ?? ""
        check(m3u == "Game G (Disc 1).chd\nGame G (Disc 2).chd\n", "batch writes Game G.m3u in disc order", m3u)
        try! "Other.chd\nGame G (Disc 1).chd\n".write(to: discs.appendingPathComponent("Mine.m3u"), atomically: true, encoding: .utf8)
        try? fm.removeItem(at: discs.appendingPathComponent("Game G.m3u"))
        check(Playlist.make(in: discs).isEmpty, "a playlist someone else wrote is left alone")

        // MARK: Extracting
        section("Extracting CHDs")
        let ext = workspace("extract", from: F, ["chd/game.chd", "chd/ps2.chd"], into: W)
        jobs = await runBatch([ext.appendingPathComponent("game.chd"), ext.appendingPathComponent("ps2.chd")])
        check(sha1(ext.appendingPathComponent("game.bin")) == sha1(F.appendingPathComponent("cd/game.bin")), "CD CHD → identical BIN/CUE")
        check(sha1(ext.appendingPathComponent("ps2.iso")) == sha1(F.appendingPathComponent("ps2.iso")), "DVD CHD → identical ISO")

        // MARK: Redump while converting
        section("Redump while converting")
        db.add([F.appendingPathComponent("redump.zip")])
        while db.isLoading { try? await Task.sleep(for: .milliseconds(50)) }
        check(db.index.gameCount == 7, "DAT read from a .zip", "\(db.index.gameCount) games")
        db.enabled = true; db.renameToRedump = true; db.keepUnmatched = true
        let rd = workspace("redump", from: F, ["cd/game.cue", "cd/game.bin", "ps2.iso", "plain.iso",
                                               "two/Two.cue", "two/Two (Track 1).bin", "two/Two (Track 2).bin"], into: W)
        c.trashSources = false
        jobs = await runBatch([rd])
        check(job(jobs, "game.cue")?.detail.contains("✓ Redump") == true && exists(rd.appendingPathComponent("Good Game (USA).chd")),
              "match, and the CHD is named after Redump", job(jobs, "game.cue")?.detail ?? "")
        check(job(jobs, "ps2.iso")?.detail.contains("✓ Redump") == true, "ISO match")
        check(job(jobs, "Two.cue")?.detail.contains("partial") == true, "partial match", job(jobs, "Two.cue")?.detail ?? "")
        check(job(jobs, "plain.iso")?.detail.contains("not in Redump") == true, "no match")
        check(RedumpCache.lookup(rd.appendingPathComponent("Good Game (USA).chd"))?.isMatch == true, "new CHD's result is remembered")
        let log = ConversionLog.load()[rd.appendingPathComponent("game.cue").standardizedFileURL.path] ?? []
        check(log.first?.hasSuffix("Good Game (USA).chd") == true, "conversion record points at the renamed CHD")
        // Trash on + unmatched: originals must stay (nothing here may reach the real Trash)
        let keep = workspace("keep", from: F, ["plain.iso"], into: W)
        c.trashSources = true
        jobs = await runBatch([keep.appendingPathComponent("plain.iso")])
        c.trashSources = false
        check(exists(keep.appendingPathComponent("plain.iso")) && job(jobs, "plain.iso")?.detail.contains("originals kept") == true,
              "unmatched originals kept with Trash on")
        db.renameToRedump = false

        // MARK: Checking CHDs
        section("Checking CHDs against Redump")
        let ck = workspace("check", from: F, ["chd/game.chd", "chd/ps2.chd", "chd/two.chd", "chd/gd.chd", "chd/bad.chd"], into: W)
        try! "game.chd\nother.chd\n".write(to: ck.appendingPathComponent("set.m3u"), atomically: true, encoding: .utf8)
        let k = CHDCheck.shared
        k.clear(); k.recheck = false
        k.add([ck])
        k.start(); while k.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        func item(_ n: String) -> CHDCheck.Item? { k.items.first { $0.url.lastPathComponent == n } }
        func why(_ n: String) -> String { item(n).map { "\($0.state): \($0.result?.long ?? $0.error ?? "no result")" } ?? "missing" }
        check(item("game.chd")?.result?.isMatch == true, "CD CHD matches", why("game.chd"))
        check(item("ps2.chd")?.result?.isMatch == true, "DVD CHD matches", why("ps2.chd"))
        check(item("gd.chd")?.result?.isMatch == true, "Dreamcast GD-ROM CHD matches (Redump layout, gaps included)", item("gd.chd")?.result?.long ?? item("gd.chd")?.error ?? "")
        if case .partial(_, 1, 2) = item("two.chd")?.result { check(true, "partial match reported") } else { check(false, "partial match reported", item("two.chd")?.result?.long ?? "") }
        check(item("bad.chd")?.state == .failed, "damaged CHD fails", item("bad.chd")?.error ?? "")
        // Second run: unchanged CHDs come from memory
        k.clear(); k.add([ck]); k.start(); while k.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        check(item("game.chd")?.remembered == true && item("gd.chd")?.remembered == true, "unchanged CHDs aren't unpacked again",
              "game: \(why("game.chd")), remembered \(item("game.chd")?.remembered ?? false); gd remembered \(item("gd.chd")?.remembered ?? false)")
        check(item("bad.chd")?.remembered == false, "failed checks aren't remembered")
        k.renameMatches()
        check(exists(ck.appendingPathComponent("Good Game (USA).chd")) && exists(ck.appendingPathComponent("GD Game (USA).chd")), "matches renamed")
        let set = (try? String(contentsOf: ck.appendingPathComponent("set.m3u"), encoding: .utf8)) ?? ""
        check(set.hasPrefix("Good Game (USA).chd\n"), "playlist updated after rename", set)
        check(RedumpCache.lookup(ck.appendingPathComponent("Good Game (USA).chd"))?.isMatch == true, "remembered result follows the rename")

        // MARK: Cleanup and library report
        section("Clean Up Originals and Library Report")
        let lib = W.appendingPathComponent("library"); try? fm.createDirectory(at: lib, withIntermediateDirectories: true)
        let chd = F.appendingPathComponent("chd/game.chd")
        for n in ["Solo.chd", "Game A (Disc 1).chd", "Game A (Disc 2).chd", "Game B (Disc 1 of 3).chd", "Game B (Disc 3 of 3).chd",
                  "Game D (USA) (Disc 1).chd", "Game D (USA) (Disc 2).chd"] {
            try! fm.copyItem(at: chd, to: lib.appendingPathComponent(n))
        }
        try! fm.copyItem(at: F.appendingPathComponent("cd/game.bin"), to: lib.appendingPathComponent("Solo.bin"))
        try! "FILE \"Solo.bin\" BINARY\n  TRACK 01 MODE2/2352\n    INDEX 01 00:00:00\n".write(to: lib.appendingPathComponent("Solo.cue"), atomically: true, encoding: .utf8)
        try! fm.copyItem(at: F.appendingPathComponent("plain.iso"), to: lib.appendingPathComponent("New.iso"))
        RedumpCache.store(lib.appendingPathComponent("Solo.chd"), .match("Solo"))
        let r = LibraryReport.build(folder: lib, outputDir: nil, sevenZip: nil, log: ConversionLog.load(),
                                    redump: db.index, checked: RedumpCache.all()) { _ in }
        check(r.unconverted.map(\.lastPathComponent) == ["New.iso"], "not converted yet", "\(r.unconverted.map(\.lastPathComponent))")
        check(r.leftovers.map(\.source.lastPathComponent) == ["Solo.cue"] && r.leftovers.first?.files.count == 2, "original with a CHD (cue + bin)")
        let gaps = Dictionary(uniqueKeysWithValues: r.missingDiscs.map { ($0.name, $0.missing) })
        check(gaps["Game B"] == [2], "missing disc from “Disc 1 of 3” / “3 of 3”", "\(gaps)")
        check(gaps["Game D (USA)"] == [3], "missing disc from Redump's disc count", "\(gaps)")
        check(Set(r.needsPlaylist.map(\.name)) == ["Game A", "Game B", "Game D (USA)"], "sets without playlists", "\(r.needsPlaylist.map(\.name))")
        check(r.redumpMatched == 1 && r.redumpUnchecked.count == 6, "Redump counts from remembered results", "\(r.redumpMatched) / \(r.redumpUnchecked.count)")
        // Export
        let csv = r.csv()
        check(csv.hasPrefix("Section,Name,Folder,Details,Size (bytes)\n") && csv.contains("Not converted yet,New.iso,")
              && csv.contains("Missing discs,Game B,") && csv.contains("\"has 1, 3; missing 2\""), "report exports as CSV (with quoting)")
        let txt = r.text(folder: lib)
        check(txt.contains("Not converted yet: 1") && txt.contains("Game B: has disc 1, 3; missing 2"), "report exports as text")
        // Duplicates: stand-in CHDs whose headers name their disc data (a v5 header is all that's read)
        func fakeCHD(_ url: URL, data: UInt8, size: Int = 4096) {
            var d = Data("MComprHD".utf8) + Data([0, 0, 0, 124, 0, 0, 0, 5]) + Data(count: 48)
            d += Data(repeating: data, count: 20) + Data(count: 40)
            d += Data(count: size - d.count)
            try! d.write(to: url)
        }
        let dup = W.appendingPathComponent("dups"); try? fm.createDirectory(at: dup.appendingPathComponent("more"), withIntermediateDirectories: true)
        fakeCHD(dup.appendingPathComponent("Alpha (USA).chd"), data: 1)
        fakeCHD(dup.appendingPathComponent("more/Alpha (USA) copy.chd"), data: 1, size: 8192)
        fakeCHD(dup.appendingPathComponent("Alpha (Japan).chd"), data: 2)
        fakeCHD(dup.appendingPathComponent("Gamma (USA).chd"), data: 3)
        fakeCHD(dup.appendingPathComponent("gamma.chd"), data: 4)
        fakeCHD(dup.appendingPathComponent("Epsilon (Disc 1).chd"), data: 5)
        fakeCHD(dup.appendingPathComponent("Epsilon (Disc 2).chd"), data: 6)
        fakeCHD(dup.appendingPathComponent("Zeta.chd"), data: 7)
        fakeCHD(dup.appendingPathComponent("more/Zeta.chd"), data: 7)
        try! fm.copyItem(at: F.appendingPathComponent("plain.iso"), to: dup.appendingPathComponent("Alpha (Europe).iso"))
        RedumpCache.store(dup.appendingPathComponent("Gamma (USA).chd"), .match("Gamma (USA)"))
        RedumpCache.store(dup.appendingPathComponent("gamma.chd"), .match("Gamma (USA)"))
        check(LibraryReport.chdDataSHA1(F.appendingPathComponent("chd/game.chd"))?.count == 40
              && LibraryReport.chdDataSHA1(F.appendingPathComponent("plain.iso")) == nil, "reads a CHD's data SHA-1 from its header")
        let dr = LibraryReport.build(folder: dup, outputDir: nil, sevenZip: nil, log: [:], redump: db.index,
                                     checked: RedumpCache.all()) { _ in }
        let sets = dr.identical.map { $0.files.map(\.lastPathComponent).sorted() }
        check(sets.contains(["Alpha (USA) copy.chd", "Alpha (USA).chd"]), "identical copies: same disc data, whatever the name", "\(sets)")
        check(sets.contains(["Gamma (USA).chd", "gamma.chd"])
              && dr.identical.first { $0.files.contains { $0.lastPathComponent == "gamma.chd" } }?.why.contains("Redump") == true,
              "identical copies: both match the same Redump game", "\(sets)")
        check(sets.contains(["Zeta.chd", "Zeta.chd"]) && sets.count == 3, "identical copies in different folders, and nothing else", "\(sets)")
        check(dr.identicalBytes == 4096 * 3, "counts what deleting the extra copies would free", "\(dr.identicalBytes)")
        let versions = Dictionary(uniqueKeysWithValues: dr.versions.map { ($0.title, $0.files.map(\.lastPathComponent).sorted()) })
        check(versions["Alpha"] == ["Alpha (Europe).iso", "Alpha (Japan).chd", "Alpha (USA) copy.chd", "Alpha (USA).chd"],
              "several versions: regions, including one not converted yet", "\(versions)")
        check(versions.count == 1, "discs 1 and 2 of a game, and identical copies alone, aren't versions", "\(versions.keys.sorted())")
        check(dr.csv().contains("Identical copies,") && dr.csv().contains("Several versions,Alpha (Japan).chd")
              && dr.text(folder: dup).contains("Games in several versions: 1"), "duplicates are in the exports")

        // Ambiguous: two originals pointing at one CHD in a shared folder are left out of cleanup
        let shared = W.appendingPathComponent("shared"); let a1 = W.appendingPathComponent("amb1"), a2 = W.appendingPathComponent("amb2")
        for d in [shared, a1, a2] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
        try! fm.copyItem(at: chd, to: shared.appendingPathComponent("game.chd"))
        for d in [a1, a2] { for f in ["game.cue", "game.bin"] { try! fm.copyItem(at: F.appendingPathComponent("cd/\(f)"), to: d.appendingPathComponent(f)) } }
        let amb = Cleanup.findConverted(in: W, outputDir: shared, sevenZip: nil)
        let (clear, skipped) = Cleanup.unambiguous(amb.filter { $0.source.path.contains("/amb") })
        check(clear.isEmpty && skipped == 2, "files sharing one CHD name are left out of cleanup")

        // MARK: Patches
        section("Patches")
        @MainActor func chdBin(_ chd: URL) -> String? {
            let out = W.appendingPathComponent("unpacked-\(UUID().uuidString)")
            try? fm.createDirectory(at: out, withIntermediateDirectories: true)
            let p = Process(); p.executableURL = c.chdman
            p.arguments = ["extractcd", "-i", chd.path, "-o", out.appendingPathComponent("x.cue").path, "-sb"]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
            let bins = ((try? fm.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "bin" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            return bins.compactMap(sha1).joined(separator: ",")
        }
        let patchNames: [(game: String, patch: String, redump: String?, want: String)] = [
            ("Racing Lagoon (Japan).cue", "racinglagoonenglish.xdelta", nil, "Racing Lagoon (English)"),
            ("racinglagoon.cue", "racinglagoonenglish.xdelta", "Racing Lagoon (Japan)", "Racing Lagoon (English)"),
            ("Game (Japan) (Disc 1).cue", "game_t-es_v1.0.ppf", nil, "Game (Spanish)"),
            ("Game (Japan).cue", "GAME-PTBR.xdelta", nil, "Game (Portuguese)"),
            ("Game (Japan).cue", "game-undub.xdelta", nil, "Game (Undub)"),
            ("Game (Japan).cue", "fix.ips", nil, "Game (Patched)"),
            ("Game (Japan).cue", "Tengai Makyou Zero (English) v1.1.xdelta", nil, "Tengai Makyou Zero (English) v1.1"),
        ]
        for n in patchNames {
            let got = Patcher.patchedName(game: url("/x/\(n.game)"), patch: url("/x/\(n.patch)"), redumpGame: n.redump)
            check(got == n.want, "“\(n.patch)” on “\(n.redump ?? n.game)” → “\(n.want)”", "got “\(got)”")
        }
        let wantPatched = sha1(F.appendingPathComponent("patch/target.bin"))
        check(Converter.findTool("xdelta3") != nil, "xdelta3 found")
        for (patchName, chdName) in [("Base (English).xdelta", "Base (English).chd"), ("Base (IPS).ips", "Base (IPS).chd"),
                                     ("Base (BPS).bps", "Base (BPS).chd"), ("Base (PPF).ppf", "Base (PPF).chd")] {
            let ws = workspace("patch-\(PatchFormat.of(url(patchName))!.rawValue)", from: F, ["patch/Base.cue", "patch/Base.bin", "patch/\(patchName)"], into: W)
            c.clearAll(); c.add([ws.appendingPathComponent("Base.cue")])
            if let id = c.jobs.first?.id { c.setPatch(ws.appendingPathComponent(patchName), for: id) }
            c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            let chd = ws.appendingPathComponent(chdName)
            check(c.jobs.first?.state == .done && exists(chd) && chdBin(chd) == wantPatched,
                  "\(PatchFormat.of(url(patchName))!.rawValue) patch applied, CHD named after it", c.jobs.first?.detail ?? "")
            check(!exists(ws.appendingPathComponent("Base.chd")) && sha1(ws.appendingPathComponent("Base.bin")) == sha1(F.appendingPathComponent("patch/Base.bin")),
                  "\(PatchFormat.of(url(patchName))!.rawValue): original untouched, no unpatched CHD")
        }
        // Wrong game: the patch must refuse, not produce garbage
        let wrong = workspace("patch-wrong", from: F, ["cd/game.cue", "plain.iso"], into: W)
        try! fm.copyItem(at: F.appendingPathComponent("two/Two (Track 1).bin"), to: wrong.appendingPathComponent("game.bin"))
        for p in ["Base (English).xdelta", "Base (BPS).bps", "Base (PPF).ppf"] {
            try? fm.copyItem(at: F.appendingPathComponent("patch/\(p)"), to: wrong.appendingPathComponent(p))
            c.clearAll(); c.add([wrong.appendingPathComponent("game.cue")])
            if let id = c.jobs.first?.id { c.setPatch(wrong.appendingPathComponent(p), for: id) }
            c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            check(c.jobs.first?.state == .failed && c.jobs.first?.detail.contains("doesn't fit") == true,
                  "\(PatchFormat.of(url(p))!.rawValue) patch for a different game is refused", c.jobs.first?.detail ?? "")
        }
        // Multi-track: the xdelta patch for track 2 is found and applied to track 2 only
        let mt = workspace("patch-two", from: F, ["two/Two.cue", "two/Two (Track 1).bin", "two/Two (Track 2).bin", "patch/Two (Fixed).xdelta"], into: W)
        try! fm.moveItem(at: mt.appendingPathComponent("Two (Fixed).xdelta"), to: mt.appendingPathComponent("Two.xdelta"))
        c.clearAll(); c.add([mt.appendingPathComponent("Two.cue")])
        check(c.jobs.first?.patch?.lastPathComponent == "Two.xdelta", "a patch next to the game with the same name is picked up")
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        let wantTwo = [F.appendingPathComponent("two/Two (Track 1).bin"), F.appendingPathComponent("patch/two-track2-target.bin")].compactMap(sha1).joined(separator: ",")
        check(chdBin(mt.appendingPathComponent("Two (Patched).chd")) == wantTwo, "multi-track: only the track the patch was made for is changed",
              c.jobs.first?.detail ?? "")
        // MARK: Zipped patches and the patches folder
        // (Redump off here: the sample disc matches “Good Game” in the test DAT, which would name the CHDs.)
        db.enabled = false
        @MainActor func zip(_ dir: URL, _ name: String, _ files: [(from: URL, as: String)]) -> URL {
            let stage = W.appendingPathComponent("zipstage-\(UUID().uuidString)")
            try? fm.createDirectory(at: stage, withIntermediateDirectories: true)
            for f in files { try! fm.copyItem(at: f.from, to: stage.appendingPathComponent(f.as)) }
            try! "Apply with Delta Patcher.".write(to: stage.appendingPathComponent("readme.txt"), atomically: true, encoding: .utf8)
            let out = dir.appendingPathComponent(name)
            let p = Process(); p.executableURL = url("/usr/bin/zip"); p.currentDirectoryURL = stage
            p.arguments = ["-q", "-r", out.path, "."]; try? p.run(); p.waitUntilExit()
            return out
        }
        func waitForLookup() async { while PatchLibrary.shared.isLooking { try? await Task.sleep(for: .milliseconds(50)) } }
        let px = F.appendingPathComponent("patch")
        check(Patcher.patchedName(game: url("/x/Racing Lagoon (Japan).cue"), patch: url("/x/patch.xdelta"), alsoLookIn: "racinglagoon-english")
              == "Racing Lagoon (English)", "a patch called “patch” takes its language from the zip’s name")

        // A zip with a patch for another game and the right one: the right one is used
        let zp = workspace("patch-zip", from: F, ["patch/Base.cue", "patch/Base.bin"], into: W)
        let bundle = zip(zp, "Base English v1.zip", [(px.appendingPathComponent("Two (Fixed).xdelta"), "patch-other-game.xdelta"),
                                                     (px.appendingPathComponent("Base (English).xdelta"), "Base (English).xdelta")])
        check(Patcher.isPatchZip(bundle), "a zip of patches is recognised as a patch")
        c.clearAll(); c.add([zp.appendingPathComponent("Base.cue"), bundle])
        check(c.jobs.count == 1 && c.jobs.first?.patch == bundle, "a patch zip dropped with its game goes with it (not converted as a game)")
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(chdBin(zp.appendingPathComponent("Base (English).chd")) == wantPatched, "the patch in the zip that fits is applied", c.jobs.first?.detail ?? "")
        // A patch zip next to the game with the same name is picked up
        let zn = workspace("patch-zip-next", from: F, ["patch/Base.cue", "patch/Base.bin"], into: W)
        _ = zip(zn, "Base.zip", [(px.appendingPathComponent("Base (BPS).bps"), "Base (BPS).bps")])
        c.clearAll(); c.add([zn.appendingPathComponent("Base.cue")])
        check(c.jobs.first?.patch?.lastPathComponent == "Base.zip", "a patch zip next to the game is picked up")

        // Patches folder
        let plib = PatchLibrary.shared
        let pf = W.appendingPathComponent("patches-folder"); try? fm.createDirectory(at: pf, withIntermediateDirectories: true)
        try! fm.copyItem(at: px.appendingPathComponent("Base (BPS).bps"), to: pf.appendingPathComponent("some unrelated name.bps"))
        try! fm.copyItem(at: px.appendingPathComponent("Base (English).xdelta"), to: pf.appendingPathComponent("racingbaseenglish.xdelta"))
        try! fm.copyItem(at: px.appendingPathComponent("Base (English).xdelta"), to: pf.appendingPathComponent("racingbasespanish.xdelta"))
        plib.enabled = true
        plib.folder = pf
        let bf = workspace("folder-bps", from: F, ["patch/Base.cue", "patch/Base.bin"], into: W)
        c.clearAll(); c.add([bf.appendingPathComponent("Base.cue")]); await waitForLookup()
        check(c.jobs.first?.patch?.lastPathComponent == "some unrelated name.bps" && c.jobs.first?.patchFromFolder == true,
              "patches folder: BPS found by checksum, whatever its name", "\(c.jobs.first?.patch?.lastPathComponent ?? "none")")
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(chdBin(bf.appendingPathComponent("Base (Patched).chd")) == wantPatched, "…and applied", c.jobs.first?.detail ?? "")
        // xdelta by name: the game "Racing Base (Japan)"; English preferred over Spanish
        let nf = W.appendingPathComponent("folder-name"); try? fm.createDirectory(at: nf, withIntermediateDirectories: true)
        try! fm.copyItem(at: px.appendingPathComponent("Base.bin"), to: nf.appendingPathComponent("Racing Base (Japan).bin"))
        try! "FILE \"Racing Base (Japan).bin\" BINARY\n  TRACK 01 MODE2/2352\n    INDEX 01 00:00:00\n"
            .write(to: nf.appendingPathComponent("Racing Base (Japan).cue"), atomically: true, encoding: .utf8)
        try? fm.removeItem(at: pf.appendingPathComponent("some unrelated name.bps"))   // so only the name can match
        c.clearAll(); c.add([nf.appendingPathComponent("Racing Base (Japan).cue")]); await waitForLookup()
        check(c.jobs.first?.patch?.lastPathComponent == "racingbaseenglish.xdelta", "patches folder: xdelta found by the game's name, in your language",
              "\(c.jobs.first?.patch?.lastPathComponent ?? "none") (preferred: \(PatchLibrary.preferredLanguage ?? "?"))")
        check(c.jobs.first?.patchedName == "Racing Base (English)", "…and the list shows “Racing Base (English).chd”")
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(chdBin(nf.appendingPathComponent("Racing Base (English).chd")) == wantPatched, "…and applied", c.jobs.first?.detail ?? "")
        // A name match that doesn't fit: converted without the patch
        let nm = W.appendingPathComponent("folder-nofit"); try? fm.createDirectory(at: nm, withIntermediateDirectories: true)
        try! fm.copyItem(at: F.appendingPathComponent("two/Two (Track 1).bin"), to: nm.appendingPathComponent("Racing Base (Japan).bin"))
        try! fm.copyItem(at: nf.appendingPathComponent("Racing Base (Japan).cue"), to: nm.appendingPathComponent("Racing Base (Japan).cue"))
        c.clearAll(); c.add([nm.appendingPathComponent("Racing Base (Japan).cue")]); await waitForLookup()
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(c.jobs.first?.state == .done && exists(nm.appendingPathComponent("Racing Base (Japan).chd"))
              && c.jobs.first?.detail.contains("didn't fit") == true, "a folder patch that doesn't fit: converted without it", c.jobs.first?.detail ?? "")
        // PPF inside a zip in the folder, found by checksum
        let pf2 = W.appendingPathComponent("patches-folder-2"); try? fm.createDirectory(at: pf2, withIntermediateDirectories: true)
        _ = zip(pf2, "stuff.zip", [(px.appendingPathComponent("Base (PPF).ppf"), "random.ppf")])
        plib.folder = pf2
        let ppfGame = workspace("folder-ppf", from: F, ["patch/Base.cue", "patch/Base.bin"], into: W)
        c.clearAll(); c.add([ppfGame.appendingPathComponent("Base.cue")]); await waitForLookup()
        check(c.jobs.first?.patch?.lastPathComponent == "stuff.zip" && c.jobs.first?.patchMember == "random.ppf",
              "patches folder: PPF inside a zip found by checksum")
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(chdBin(ppfGame.appendingPathComponent("Base (Patched).chd")) == wantPatched, "…and applied", c.jobs.first?.detail ?? "")
        plib.folder = nil
        c.clearAll()

        // Patches box: patches added on their own go to the games they were made for
        func waitForMatching() async { while c.matchingPatches { try? await Task.sleep(for: .milliseconds(50)) } }
        let pb = W.appendingPathComponent("patch-box"); try? fm.createDirectory(at: pb, withIntermediateDirectories: true)
        try! fm.copyItem(at: px.appendingPathComponent("Base (BPS).bps"), to: pb.appendingPathComponent("unrelated name.bps"))
        try! fm.copyItem(at: px.appendingPathComponent("Two (Fixed).xdelta"), to: pb.appendingPathComponent("fix.xdelta"))
        try! fm.copyItem(at: px.appendingPathComponent("Base (English).xdelta"), to: pb.appendingPathComponent("racingbaseenglish.xdelta"))
        c.clearAll(); c.clearAddedPatches()
        c.addPatches([pb.appendingPathComponent("unrelated name.bps"), pb.appendingPathComponent("fix.xdelta")])
        check(c.addedPatches.count == 2 && c.jobs.isEmpty, "patches can be added before any game")
        let boxGame = workspace("box-bps", from: F, ["patch/Base.cue", "patch/Base.bin"], into: W)
        let boxTwo = workspace("box-two", from: F, ["two/Two.cue", "two/Two (Track 1).bin", "two/Two (Track 2).bin"], into: W)
        c.add([boxGame.appendingPathComponent("Base.cue"), boxTwo.appendingPathComponent("Two.cue")]); await waitForMatching()
        check(job(c.jobs, "Base.cue")?.patch?.lastPathComponent == "unrelated name.bps" && job(c.jobs, "Base.cue")?.patchFromFolder == false,
              "a game added later gets the BPS made for it (by checksum)", job(c.jobs, "Base.cue")?.patch?.lastPathComponent ?? "none")
        check(job(c.jobs, "Two.cue")?.patch == nil && c.gamesPatched(by: pb.appendingPathComponent("fix.xdelta").standardizedFileURL).isEmpty,
              "a patch that matches no game waits (with two games, it isn't guessed)")
        c.clearAll(); c.clearAddedPatches()
        // By name, among two games; then converted with it
        let boxName = W.appendingPathComponent("box-name"); try? fm.createDirectory(at: boxName, withIntermediateDirectories: true)
        for f in ["Racing Base (Japan).cue", "Racing Base (Japan).bin"] { try! fm.copyItem(at: nf.appendingPathComponent(f), to: boxName.appendingPathComponent(f)) }
        c.add([boxName.appendingPathComponent("Racing Base (Japan).cue"), boxTwo.appendingPathComponent("Two.cue")])
        // A folder of patches (no BPS here: this game's track is the one the BPS was made for, so it would win)
        let named = W.appendingPathComponent("patch-box-named"); try? fm.createDirectory(at: named, withIntermediateDirectories: true)
        for f in ["fix.xdelta", "racingbaseenglish.xdelta"] { try! fm.copyItem(at: pb.appendingPathComponent(f), to: named.appendingPathComponent(f)) }
        c.addPatches([named])
        await waitForMatching()
        check(c.addedPatches.count == 2, "a folder of patches adds each one")
        check(job(c.jobs, "Racing Base (Japan).cue")?.patch?.lastPathComponent == "racingbaseenglish.xdelta",
              "an xdelta goes to the game its name matches", job(c.jobs, "Racing Base (Japan).cue")?.patch?.lastPathComponent ?? "none")
        c.remove(job(c.jobs, "Two.cue")!.id)
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(chdBin(boxName.appendingPathComponent("Racing Base (English).chd")) == wantPatched, "…and is applied", c.jobs.first?.detail ?? "")
        c.clearAll(); c.clearAddedPatches()
        // One game and one patch: they go together, even if nothing matches by name
        c.add([boxTwo.appendingPathComponent("Two.cue")])
        c.add([pb.appendingPathComponent("fix.xdelta")])   // dropped on its own: joins the patches box
        await waitForMatching()
        check(c.addedPatches.map(\.lastPathComponent) == ["fix.xdelta"], "a patch dropped on its own joins the patches box")
        check(c.jobs.first?.patch?.lastPathComponent == "fix.xdelta", "one game and one patch go together")
        c.removeAddedPatch(c.addedPatches[0])
        check(c.addedPatches.isEmpty && c.jobs.first?.patch == nil, "removing a patch takes it off its game")
        c.clearAll()

        // MARK: Stacked patches, patching a CHD, and patches in the Library Report
        // Translation, then a fix on top
        let st = workspace("stack", from: F, ["patch/Base.cue", "patch/Base.bin", "patch/Base (English).xdelta", "patch/bugfix.ips"], into: W)
        c.clearAll(); c.add([st.appendingPathComponent("Base.cue")])
        if let id = c.jobs.first?.id {
            c.setPatch(st.appendingPathComponent("Base (English).xdelta"), for: id)
            c.addPatch(st.appendingPathComponent("bugfix.ips"), for: id)
        }
        check(c.jobs.first?.morePatches.map(\.lastPathComponent) == ["bugfix.ips"], "a second patch is added after the first")
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(chdBin(st.appendingPathComponent("Base (English).chd")) == sha1(F.appendingPathComponent("patch/target2.bin")),
              "stacked: translation then fix, named after the first", c.jobs.first?.detail ?? "")
        check(sha1(st.appendingPathComponent("Base.bin")) == sha1(F.appendingPathComponent("patch/Base.bin")), "stacked: original untouched")
        // Two tracks: xdelta changes track 2, then an IPS changes track 1 (a linked original: must be copied, not written through)
        let st2 = workspace("stack-two", from: F, ["two/Two.cue", "two/Two (Track 1).bin", "two/Two (Track 2).bin",
                                                   "patch/Two (Fixed).xdelta", "patch/track1fix.ips"], into: W)
        c.clearAll(); c.add([st2.appendingPathComponent("Two.cue")])
        if let id = c.jobs.first?.id {
            c.setPatch(st2.appendingPathComponent("Two (Fixed).xdelta"), for: id)
            c.addPatch(st2.appendingPathComponent("track1fix.ips"), for: id)
        }
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        let wantBoth = [F.appendingPathComponent("patch/two-track1-target.bin"), F.appendingPathComponent("patch/two-track2-target.bin")]
            .compactMap(sha1).joined(separator: ",")
        check(chdBin(st2.appendingPathComponent("Two (Fixed).chd")) == wantBoth, "stacked on two tracks: each patch changes its own track",
              c.jobs.first?.detail ?? "")
        check(sha1(st2.appendingPathComponent("Two (Track 1).bin")) == sha1(F.appendingPathComponent("two/Two (Track 1).bin"))
              && sha1(st2.appendingPathComponent("Two (Track 2).bin")) == sha1(F.appendingPathComponent("two/Two (Track 2).bin")),
              "stacked on two tracks: the original tracks are untouched")

        // Patching a CHD you already have
        let pc = W.appendingPathComponent("patch-chd"); try? fm.createDirectory(at: pc, withIntermediateDirectories: true)
        try! fm.copyItem(at: F.appendingPathComponent("chd/game.chd"), to: pc.appendingPathComponent("Base (Japan).chd"))   // game.bin = Base.bin
        try! fm.copyItem(at: px.appendingPathComponent("Base (English).xdelta"), to: pc.appendingPathComponent("Base (English).xdelta"))
        let chdBefore = sha1(pc.appendingPathComponent("Base (Japan).chd"))
        c.clearAll(); c.add([pc.appendingPathComponent("Base (Japan).chd")])
        check(c.jobs.first?.isExtraction == true && c.jobs.first?.patch == nil, "a CHD on its own is still extracted (no patch picked up)")
        if let id = c.jobs.first?.id { c.setPatch(pc.appendingPathComponent("Base (English).xdelta"), for: id) }
        check(c.jobs.first?.isExtraction == false, "…with a patch, it's patched instead")
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(chdBin(pc.appendingPathComponent("Base (English).chd")) == wantPatched, "a CHD is unpacked, patched and compressed again",
              c.jobs.first?.detail ?? "")
        check(sha1(pc.appendingPathComponent("Base (Japan).chd")) == chdBefore, "…and the original CHD is untouched")

        // Library Report: patches available
        let rl = W.appendingPathComponent("report-patches"); try? fm.createDirectory(at: rl, withIntermediateDirectories: true)
        try! fm.copyItem(at: px.appendingPathComponent("Base.bin"), to: rl.appendingPathComponent("Racing Base (Japan).bin"))
        try! "FILE \"Racing Base (Japan).bin\" BINARY\n  TRACK 01 MODE2/2352\n    INDEX 01 00:00:00\n"
            .write(to: rl.appendingPathComponent("Racing Base (Japan).cue"), atomically: true, encoding: .utf8)
        try! fm.copyItem(at: F.appendingPathComponent("chd/game.chd"), to: rl.appendingPathComponent("Speed Base (Japan).chd"))
        try! fm.copyItem(at: F.appendingPathComponent("chd/game.chd"), to: rl.appendingPathComponent("Done Base (Japan).chd"))
        try! fm.copyItem(at: F.appendingPathComponent("chd/game.chd"), to: rl.appendingPathComponent("Done Base (English).chd"))
        let rp = W.appendingPathComponent("report-patches-folder"); try? fm.createDirectory(at: rp, withIntermediateDirectories: true)
        for n in ["racingbaseenglish", "speedbaseenglish", "donebaseenglish"] {
            try! fm.copyItem(at: px.appendingPathComponent("Base (English).xdelta"), to: rp.appendingPathComponent("\(n).xdelta"))
        }
        let offers = LibraryReport.patchOffers(patchesFolder: rp, prefer: "English", outputDir: nil,
                                               unconverted: [rl.appendingPathComponent("Racing Base (Japan).cue")], leftovers: [],
                                               chds: ["Speed Base (Japan).chd", "Done Base (Japan).chd", "Done Base (English).chd"].map { rl.appendingPathComponent($0) })
        check(offers.map(\.name) == ["Racing Base (English)", "Speed Base (English)"],
              "report offers patches for a game and a CHD, not for ones already patched", "\(offers.map(\.name))")
        // What “Convert Patched Versions” does
        c.clearAll()
        for o in offers {
            c.add([o.game])
            if let job = c.jobs.last(where: { $0.url.standardizedFileURL == o.game.standardizedFileURL }) { c.setPatch(o.patch.url, member: o.patch.member, for: job.id) }
        }
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(chdBin(rl.appendingPathComponent("Racing Base (English).chd")) == wantPatched
              && chdBin(rl.appendingPathComponent("Speed Base (English).chd")) == wantPatched, "Convert Patched Versions makes both",
              c.jobs.map(\.detail).joined(separator: " | "))
        c.clearAll()

        // Dropped together with its game
        let dz = workspace("patch-drop", from: F, ["patch/Base.cue", "patch/Base.bin", "patch/Base (BPS).bps"], into: W)
        c.clearAll(); c.add([dz.appendingPathComponent("Base.cue"), dz.appendingPathComponent("Base (BPS).bps")])
        check(c.jobs.count == 1 && c.jobs.first?.patch?.lastPathComponent == "Base (BPS).bps", "a patch dropped with its game goes with it")
        c.clearAll()

        // MARK: GameCube and Wii
        section("GameCube and Wii (RVZ)")
        if has("dolphin-tool") {
        check(Converter.isNintendoDisc(F.appendingPathComponent("gc/GC Game (USA).iso"))
              && Converter.isNintendoDisc(F.appendingPathComponent("gc/wii-header.iso"))
              && !Converter.isNintendoDisc(F.appendingPathComponent("ps2.iso")) && !Converter.isNintendoDisc(F.appendingPathComponent("plain.iso")),
              "GameCube and Wii discs are recognised by their header (other ISOs aren't)")
        check(Converter.nintendoSystem(F.appendingPathComponent("gc/wii-header.iso")) == "Wii", "…and told apart")
        check(Converter.findTool("dolphin-tool") != nil, "dolphin-tool found")
        c.verify = true
        let gcw = workspace("gc", from: F, ["gc/GC Game (USA).iso"], into: W)
        jobs = await runBatch([gcw.appendingPathComponent("GC Game (USA).iso")])
        let rvz = gcw.appendingPathComponent("GC Game (USA).rvz")
        check(jobs.first?.state == .done && exists(rvz) && !exists(gcw.appendingPathComponent("GC Game (USA).chd")),
              "a GameCube ISO becomes an RVZ (not a CHD), verified", jobs.first?.detail ?? "")
        c.verify = false
        // Checking an RVZ against Redump: dolphin-tool works out the SHA-1 of the disc inside
        let gcSHA = sha1(gcw.appendingPathComponent("GC Game (USA).iso"))!
        let gcDisc = await Converter.discSHA1(rvz, dolphin: Converter.findTool("dolphin-tool")!)
        check(gcDisc == gcSHA, "an RVZ's disc SHA-1 is the original ISO's", gcDisc ?? "none")
        var gcIndex = RedumpIndex()
        gcIndex.roms[gcSHA] = [.init(game: "GC Game (USA)", name: "GC Game (USA).iso")]
        gcIndex.trackCount["GC Game (USA)"] = 1
        let noDAT = await CHDCheck.check(rvz, chdman: c.chdman!, index: gcIndex, started: { _ in }, progress: { _ in })
        if case .failure(let e) = noDAT { check(e.message.contains("GameCube and Wii"), "without the GameCube/Wii DATs, it says to turn them on", e.message) }
        else { check(false, "without the GameCube/Wii DATs, it says to turn them on") }
        gcIndex.system["GC Game (USA)"] = "gc"
        let rvzCheck = await CHDCheck.check(rvz, chdman: c.chdman!, index: gcIndex, started: { _ in }, progress: { _ in })
        if case .success(.match(let g)) = rvzCheck { check(g == "GC Game (USA)", "an RVZ matches Redump") }
        else { check(false, "an RVZ matches Redump", "\(rvzCheck)") }
        CHDCheck.shared.items = []; CHDCheck.shared.add([gcw])
        check(CHDCheck.shared.items.map(\.url.lastPathComponent).contains("GC Game (USA).rvz"), "Check Against Redump picks up RVZs in a folder")
        CHDCheck.shared.items = []
        try? fm.moveItem(at: gcw.appendingPathComponent("GC Game (USA).iso"), to: gcw.appendingPathComponent("original.iso"))
        jobs = await runBatch([rvz])
        check(sha1(gcw.appendingPathComponent("GC Game (USA).iso")) == sha1(F.appendingPathComponent("gc/GC Game (USA).iso")),
              "an RVZ extracts back to the identical ISO", jobs.first?.detail ?? "")
        // Clean Up counts an RVZ as the converted copy
        try? fm.removeItem(at: gcw.appendingPathComponent("GC Game (USA).iso"))
        try? fm.moveItem(at: gcw.appendingPathComponent("original.iso"), to: gcw.appendingPathComponent("GC Game (USA).iso"))
        check(Cleanup.findConverted(in: gcw, outputDir: nil, sevenZip: nil).first?.chds.first?.lastPathComponent == "GC Game (USA).rvz",
              "Clean Up Originals counts the RVZ as converted")
        // Patched
        let gcp = workspace("gc-patch", from: F, ["gc/GC Game (USA).iso", "gc/gcgameenglish.xdelta"], into: W)
        c.clearAll(); c.add([gcp.appendingPathComponent("GC Game (USA).iso")])
        if let id = c.jobs.first?.id { c.setPatch(gcp.appendingPathComponent("gcgameenglish.xdelta"), for: id) }
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        let prvz = gcp.appendingPathComponent("GC Game (English).rvz")
        check(exists(prvz), "a patched GameCube game becomes “GC Game (English).rvz”", c.jobs.first?.detail ?? "")
        jobs = await runBatch([prvz])
        check(sha1(gcp.appendingPathComponent("GC Game (English).iso")) == sha1(F.appendingPathComponent("gc/gc-patched.iso")), "…with the patch in it")
        c.clearAll()
        }

        // MARK: Making PBPs
        section("Making PBPs (PSP / PS Vita)")
        if has("psxpackager") {
        @MainActor func pbpBins(_ pbp: URL) -> [String] {
            let out = W.appendingPathComponent("pbp-out-\(UUID().uuidString)")
            try? fm.createDirectory(at: out, withIntermediateDirectories: true)
            let p = Process(); p.executableURL = c.psxpackager
            p.arguments = ["-i", pbp.path, "-o", out.path, "-x", "-v", "1"]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
            return ((try? fm.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension.lowercased() == "bin" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                .compactMap(sha1)
        }
        check(c.psxpackager != nil, "PSXPackager found")
        c.outputFormat = .pbp
        let d1 = sha1(F.appendingPathComponent("ps1/PS1 Game (Disc 1).bin")), d2 = sha1(F.appendingPathComponent("ps1/PS1 Game (Disc 2).bin"))
        // One disc
        let pb1 = workspace("pbp-single", from: F, ["ps1/PS1 Game (Disc 1).cue", "ps1/PS1 Game (Disc 1).bin"], into: W)
        jobs = await runBatch([pb1])
        check(pbpBins(pb1.appendingPathComponent("PS1 Game (Disc 1).pbp")) == [d1].compactMap { $0 }, "a disc becomes a PBP with the same data",
              jobs.first?.detail ?? "")
        // Damaged: a block that doesn't unpack stops PSXPackager ("Unknown block type 7"). Converting it says it's damaged.
        let madePBP = pb1.appendingPathComponent("PS1 Game (Disc 1).pbp")
        let whole = Converter.pbpDamage(madePBP)
        check(whole?.damaged == 0 && (whole?.blocks ?? 0) > 1, "a PBP's blocks all unpack", String(describing: whole))
        let damagedPBP = W.appendingPathComponent("pbp-damaged/Damaged Game.pbp")
        try? fm.createDirectory(at: damagedPBP.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: damagedPBP); try? fm.copyItem(at: madePBP, to: damagedPBP)
        if var b = try? [UInt8](Data(contentsOf: damagedPBP)) {
            func u32(_ at: Int) -> Int { (0..<4).reduce(0) { $0 | Int(b[at + $1]) << (8 * $1) } }
            let table = u32(36) + 0x4000   // DATA.PSAR's disc, its table of blocks
            // The first block Deflate made smaller: its first byte now says an invalid kind of Deflate block.
            func length(_ n: Int) -> Int { Int(b[table + n * 32 + 4]) | Int(b[table + n * 32 + 5]) << 8 }
            if let n = (0..<100).first(where: { length($0) != 0 && length($0) != 0x9300 }) {
                let at = u32(36) + 0x100000 + u32(table + n * 32)
                b[at] = 0xFF
            }
            try? Data(b).write(to: damagedPBP)
        }
        check(Converter.pbpDamage(damagedPBP).map { $0.damaged == 1 && $0.blocks == whole?.blocks } == true, "…and a damaged one is told",
              String(describing: Converter.pbpDamage(damagedPBP)))
        c.outputFormat = .chd
        jobs = await runBatch([damagedPBP])
        c.outputFormat = .pbp
        check(jobs.first?.state == .failed && jobs.first?.detail == Converter.damagedPBP(1, of: whole?.blocks ?? 0),
              "converting a damaged PBP says it's damaged (PSXPackager says only “Unknown block type 7”)", jobs.first?.detail ?? "")
        // A damaged table of contents: PSXPackager unpacks it to a .cue with no tracks, and says that went fine.
        let garbledPBP = W.appendingPathComponent("pbp-damaged/Garbled Game.pbp")
        try? fm.removeItem(at: garbledPBP); try? fm.copyItem(at: madePBP, to: garbledPBP)
        if var b = try? [UInt8](Data(contentsOf: garbledPBP)) {
            let psar = (0..<4).reduce(0) { $0 | Int(b[36 + $1]) << (8 * $1) }
            for k in 0..<0x400 { b[psar + 0x800 + k] = 0x99 }   // the TOC
            try? Data(b).write(to: garbledPBP)
        }
        c.outputFormat = .chd
        let garbledStart = Date()
        jobs = await runBatch([garbledPBP])
        c.outputFormat = .pbp
        check(jobs.first?.state == .failed && jobs.first?.detail == Converter.noTracksPBP && Date().timeIntervalSince(garbledStart) < 60,
              "a PBP with a damaged table of contents says so at once (chdman would spin until the stall stop)", jobs.first?.detail ?? "")
        // Two discs, one PBP
        let pb2 = workspace("pbp-multi", from: F, ["ps1/PS1 Game (Disc 1).cue", "ps1/PS1 Game (Disc 1).bin",
                                                   "ps1/PS1 Game (Disc 2).cue", "ps1/PS1 Game (Disc 2).bin"], into: W)
        jobs = await runBatch([pb2])
        check(pbpBins(pb2.appendingPathComponent("PS1 Game.pbp")) == [d1, d2].compactMap { $0 }, "two discs of a game go into one PBP",
              jobs.map(\.detail).joined(separator: " | "))
        check(jobs.allSatisfy { $0.state == .done } && jobs.contains { $0.detail.contains("with the other discs") }, "…and both are marked done")
        // Patched
        let pb3 = workspace("pbp-patched", from: F, ["ps1/PS1 Game (Disc 1).cue", "ps1/PS1 Game (Disc 1).bin", "ps1/psgameenglish.xdelta"], into: W)
        c.clearAll(); c.add([pb3.appendingPathComponent("PS1 Game (Disc 1).cue")])
        if let id = c.jobs.first?.id { c.setPatch(pb3.appendingPathComponent("psgameenglish.xdelta"), for: id) }
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(pbpBins(pb3.appendingPathComponent("PS1 Game (English).pbp")) == [sha1(F.appendingPathComponent("ps1/patched-disc1.bin"))].compactMap { $0 },
              "a patched game becomes a patched PBP, named “PS1 Game (English)”", c.jobs.first?.detail ?? "")
        check(sha1(pb3.appendingPathComponent("PS1 Game (Disc 1).bin")) == d1, "…and the original is untouched")
        // From a CHD, into a PSP folder
        c.pbpFolders = true
        let pb4 = workspace("pbp-chd", from: F, ["ps1/PS1 Game (Disc 1).chd"], into: W)
        c.clearAll(); c.add([pb4])   // a folder scan picks up CHDs when making PBPs
        check(c.jobs.count == 1, "making PBPs, a folder scan picks up CHDs")
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(pbpBins(pb4.appendingPathComponent("PS1 Game (Disc 1)/EBOOT.pbp")) == [d1].compactMap { $0 },
              "a CHD becomes PS1 Game (Disc 1)/EBOOT.PBP for a PSP", c.jobs.first?.detail ?? "")
        c.pbpFolders = false
        // Not a PlayStation game
        let pb5 = workspace("pbp-notps1", from: F, ["plain.iso"], into: W)
        jobs = await runBatch([pb5.appendingPathComponent("plain.iso")])
        check(jobs.first?.state == .failed && jobs.first?.detail.contains("PlayStation") == true && !exists(pb5.appendingPathComponent("plain.pbp")),
              "a disc that isn't a PlayStation game is refused", jobs.first?.detail ?? "")
        c.outputFormat = .chd
        c.clearAll()
        }

        // MARK: Systems
        section("Telling systems apart")
        /// A raw CD image whose first data sector starts with `header` (Mode 1, 2352-byte sectors), with its .cue.
        func rawDisc(_ dir: URL, _ name: String, header: [UInt8], mode2048: Bool = false) -> URL {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            var d = Data()
            for n in 0..<40 {
                var s = [UInt8](repeating: 0, count: mode2048 ? 2048 : 2352)
                let o = mode2048 ? 0 : 16
                if !mode2048 { s[1...10] = ArraySlice(repeating: 0xFF, count: 10); s[15] = 1 }
                if n == 0 { for (k, b) in header.enumerated() { s[o + k] = b } }
                d += Data(s)
            }
            try! d.write(to: dir.appendingPathComponent(name + ".bin"))
            let cue = dir.appendingPathComponent(name + ".cue")
            try! "FILE \"\(name).bin\" BINARY\n  TRACK 01 \(mode2048 ? "MODE1/2048" : "MODE1/2352")\n    INDEX 01 00:00:00\n".write(to: cue, atomically: true, encoding: .utf8)
            return cue
        }
        let sysDir = W.appendingPathComponent("systems")
        let saturn = rawDisc(sysDir, "Saturn Game", header: Array("SEGA SEGASATURN ".utf8))
        let segacd = rawDisc(sysDir, "Sega CD Game", header: Array("SEGADISCSYSTEM  ".utf8))
        let threeDO = rawDisc(sysDir, "3DO Game", header: [0x01, 0x5A, 0x5A, 0x5A, 0x5A, 0x5A, 0x01], mode2048: true)
        let wiiRVZ = Data([0x52, 0x56, 0x5A, 0x01]) + Data(count: 0x44) + Data([0, 0, 0, 2]) + Data(count: 64)
        try! wiiRVZ.write(to: sysDir.appendingPathComponent("Wii Game.rvz"))
        for (file, want) in [(F.appendingPathComponent("psp.iso"), "PSP"), (F.appendingPathComponent("ps2.iso"), "PlayStation 2"),
                             (F.appendingPathComponent("ps1.iso"), "PlayStation"), (F.appendingPathComponent("ps1/PS1 Game (Disc 1).cue"), "PlayStation"),
                             (F.appendingPathComponent("gc/GC Game (USA).iso"), "GameCube"), (sysDir.appendingPathComponent("Wii Game.rvz"), "Wii"),
                             (saturn, "Saturn"), (segacd, "Sega CD"), (threeDO, "3DO"), (F.appendingPathComponent("plain.iso"), "unknown")] {
            check((Systems.detect(file)?.folder ?? "unknown") == want, "\(file.lastPathComponent) → \(want)", Systems.detect(file)?.folder ?? "unknown")
        }
        var sysIndex = RedumpIndex(); sysIndex.system["Some Game (Japan)"] = "ss"
        check(Converter.system(of: F.appendingPathComponent("plain.iso"), redump: .match("Some Game (Japan)"), index: sysIndex)?.folder == "Saturn",
              "a Redump match's system comes first")
        check(Systems.fromFolderName("psx")?.id == "psx" && Systems.fromFolderName("PS1")?.id == "psx"
              && Systems.fromFolderName("Sony - PlayStation 2")?.id == "ps2" && Systems.fromFolderName("Games") == nil, "systems from folder names")

        // MARK: Folders per system, RetroArch playlists, copying to a device
        section("Folders per system, RetroArch playlists and copying")
        let org = workspace("organize", from: F, ["ps1/PS1 Game (Disc 1).cue", "ps1/PS1 Game (Disc 1).bin", "ps2.iso"], into: W)
        let ra = W.appendingPathComponent("retroarch"), device = W.appendingPathComponent("device")
        try? fm.createDirectory(at: ra, withIntermediateDirectories: true); try? fm.createDirectory(at: device, withIntermediateDirectories: true)
        // A playlist RetroArch already has, with a game and a setting of its own, must be kept.
        try! #"{"version":"1.5","default_core_name":"Beetle PSX","items":[{"path":"/Games/Other.chd","label":"Other Game"}]}"#
            .write(to: ra.appendingPathComponent("Sony - PlayStation.lpl"), atomically: true, encoding: .utf8)
        c.organizeBySystem = true; c.systemFolderStyle = .readable
        c.retroArchPlaylists = true; c.retroArchFolder = ra; c.copyDestination = device
        jobs = await runBatch([org.appendingPathComponent("PS1 Game (Disc 1).cue"), org.appendingPathComponent("ps2.iso")])
        let ps1CHD = org.appendingPathComponent("PlayStation/PS1 Game (Disc 1).chd"), ps2CHD = org.appendingPathComponent("PlayStation 2/ps2.chd")
        check(exists(ps1CHD) && exists(ps2CHD), "CHDs saved in PlayStation/ and PlayStation 2/", job(jobs, "ps2.iso")?.detail ?? "")
        let lpl = (try? JSONSerialization.jsonObject(with: Data(contentsOf: ra.appendingPathComponent("Sony - PlayStation.lpl")))) as? [String: Any]
        let items = lpl?["items"] as? [[String: Any]] ?? []
        check(items.contains { $0["path"] as? String == ps1CHD.standardizedFileURL.path && $0["label"] as? String == "PS1 Game (Disc 1)" && $0["db_name"] as? String == "Sony - PlayStation.lpl" },
              "added to RetroArch's “Sony - PlayStation” playlist", "\(items)")
        check(items.contains { $0["path"] as? String == "/Games/Other.chd" } && lpl?["default_core_name"] as? String == "Beetle PSX",
              "the playlist's other games and settings are kept")
        check(exists(ra.appendingPathComponent("Sony - PlayStation 2.lpl")), "a PS2 game goes in the PS2 playlist")
        check(totalSize([device.appendingPathComponent("PlayStation/PS1 Game (Disc 1).chd")]) == totalSize([ps1CHD])
              && exists(device.appendingPathComponent("PlayStation 2/ps2.chd")), "copied to the device, in the same system folders")
        check(job(jobs, "ps2.iso")?.detail.contains("copied to") == true, "the list says it was copied", job(jobs, "ps2.iso")?.detail ?? "")
        check(Cleanup.scanSources(in: org, outputDir: nil, sevenZip: nil).converted.count == 2, "Clean Up Originals finds CHDs in system folders")
        jobs = await runBatch([org.appendingPathComponent("ps2.iso")])
        check(job(jobs, "ps2.iso")?.detail.contains("already on") == true, "a game already on the device isn't copied again", job(jobs, "ps2.iso")?.detail ?? "")
        c.copyDestination = W.appendingPathComponent("unplugged-card"); c.overwrite = true
        jobs = await runBatch([org.appendingPathComponent("ps2.iso")])
        check(job(jobs, "ps2.iso")?.state == .done && job(jobs, "ps2.iso")?.detail.contains("isn't connected") == true,
              "a device that isn't connected: converted, not copied", job(jobs, "ps2.iso")?.detail ?? "")
        c.copyDestination = device; try? fm.removeItem(at: device.appendingPathComponent("PlayStation 2"))
        DiskSpace.override = { url in url.path.hasPrefix(device.path) ? 1_000 : nil }
        jobs = await runBatch([org.appendingPathComponent("ps2.iso")])
        check(job(jobs, "ps2.iso")?.detail.contains("not enough space") == true && !exists(device.appendingPathComponent("PlayStation 2/ps2.chd")),
              "not enough space on the device: not copied", job(jobs, "ps2.iso")?.detail ?? "")
        DiskSpace.override = nil; c.overwrite = false
        c.systemFolderStyle = .esde
        let orgE = workspace("organize-esde", from: F, ["ps2.iso"], into: W)
        jobs = await runBatch([orgE.appendingPathComponent("ps2.iso")])
        check(exists(orgE.appendingPathComponent("ps2/ps2.chd")), "ES-DE style folder names (ps2/)")
        c.organizeBySystem = false; c.systemFolderStyle = .readable; c.retroArchPlaylists = false; c.retroArchFolder = nil; c.copyDestination = nil
        // A whole library into RetroArch: system from the folder name, discs through their .m3u
        let ralib = W.appendingPathComponent("ra-library")
        for d in ["PlayStation", "Unsorted"] { try? fm.createDirectory(at: ralib.appendingPathComponent(d), withIntermediateDirectories: true) }
        fakeCHD(ralib.appendingPathComponent("PlayStation/Solo (USA).chd"), data: 11)
        fakeCHD(ralib.appendingPathComponent("PlayStation/Two (Disc 1).chd"), data: 12)
        fakeCHD(ralib.appendingPathComponent("PlayStation/Two (Disc 2).chd"), data: 13)
        try! "Two (Disc 1).chd\nTwo (Disc 2).chd\n".write(to: ralib.appendingPathComponent("PlayStation/Two.m3u"), atomically: true, encoding: .utf8)
        fakeCHD(ralib.appendingPathComponent("Unsorted/Mystery.chd"), data: 14)
        let (bySystem, unknownGames) = RetroArch.library(ralib, index: db.index, checked: [:])
        let psx = (bySystem.first { $0.key.id == "psx" }?.value ?? []).map(\.label).sorted()
        check(psx == ["Solo (USA)", "Two"] && unknownGames.map(\.lastPathComponent) == ["Mystery.chd"],
              "library: system from the folder, a multi-disc game through its .m3u, unknown ones left out", "\(psx) / \(unknownGames)")

        // A multi-disc game converted disc by disc: its .m3u goes into RetroArch in place of the discs, and to the device
        let md = workspace("multidisc", from: F, ["ps1/PS1 Game (Disc 1).cue", "ps1/PS1 Game (Disc 1).bin",
                                                  "ps1/PS1 Game (Disc 2).cue", "ps1/PS1 Game (Disc 2).bin"], into: W)
        let ra2 = W.appendingPathComponent("retroarch-multidisc"), device2 = W.appendingPathComponent("device-multidisc")
        try? fm.createDirectory(at: device2, withIntermediateDirectories: true)
        c.organizeBySystem = true; c.retroArchPlaylists = true; c.retroArchFolder = ra2; c.copyDestination = device2
        jobs = await runBatch([md])
        let mdM3U = md.appendingPathComponent("PlayStation/PS1 Game.m3u")
        check(((try? String(contentsOf: mdM3U, encoding: .utf8)) ?? "") == "PS1 Game (Disc 1).chd\nPS1 Game (Disc 2).chd\n",
              "the batch writes PS1 Game.m3u next to the discs, in the system folder")
        let mdItems = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: ra2.appendingPathComponent("Sony - PlayStation.lpl")))) as? [String: Any])?["items"] as? [[String: Any]] ?? []
        check(mdItems.count == 1 && mdItems.first?["path"] as? String == mdM3U.standardizedFileURL.path && mdItems.first?["label"] as? String == "PS1 Game",
              "RetroArch lists the game once, through its .m3u", "\(mdItems.map { $0["label"] ?? "" })")
        check(exists(device2.appendingPathComponent("PlayStation/PS1 Game.m3u")) && exists(device2.appendingPathComponent("PlayStation/PS1 Game (Disc 2).chd")),
              "the .m3u is copied to the device with the discs")
        check(c.log.hasSuffix("— All done —\n"), "the batch is over only once that's done (the converterator command then exits)",
              String(c.log.suffix(200)))
        c.organizeBySystem = false; c.retroArchPlaylists = false; c.retroArchFolder = nil; c.copyDestination = nil

        // MARK: Sorting a library into system folders
        section("Sorting a library into system folders")
        let chdman = c.chdman!
        for (file, want) in [(F.appendingPathComponent("ps1/PS1 Game (Disc 1).chd"), "PlayStation"), (F.appendingPathComponent("chd/ps2.chd"), "PlayStation 2"),
                             (F.appendingPathComponent("chd/gd.chd"), "Dreamcast"), (F.appendingPathComponent("chd/game.chd"), "unknown")] {
            check((Systems.detectCHD(file, chdman: chdman)?.folder ?? "unknown") == want, "CHD \(file.lastPathComponent) → \(want)",
                  Systems.detectCHD(file, chdman: chdman)?.folder ?? "unknown")
        }
        let lib2 = W.appendingPathComponent("sort-library")
        try? fm.createDirectory(at: lib2.appendingPathComponent("Saturn"), withIntermediateDirectories: true)
        try! fm.copyItem(at: F.appendingPathComponent("ps1/PS1 Game (Disc 1).chd"), to: lib2.appendingPathComponent("Star (Disc 1).chd"))
        try! fm.copyItem(at: F.appendingPathComponent("ps1/PS1 Game (Disc 1).chd"), to: lib2.appendingPathComponent("Star (Disc 2).chd"))
        try! "Star (Disc 1).chd\nStar (Disc 2).chd\n".write(to: lib2.appendingPathComponent("Star.m3u"), atomically: true, encoding: .utf8)
        try! fm.copyItem(at: F.appendingPathComponent("chd/ps2.chd"), to: lib2.appendingPathComponent("ps2 game.chd"))
        try! fm.copyItem(at: F.appendingPathComponent("chd/game.chd"), to: lib2.appendingPathComponent("mystery.chd"))
        try! fm.copyItem(at: F.appendingPathComponent("chd/game.chd"), to: lib2.appendingPathComponent("Saturn/already sorted.chd"))
        try! wiiRVZ.write(to: lib2.appendingPathComponent("wii game.rvz"))
        try! fm.copyItem(at: F.appendingPathComponent("chd/gd.chd"), to: lib2.appendingPathComponent("dc game.chd"))
        RedumpCache.store(lib2.appendingPathComponent("dc game.chd"), .match("Sea Adventure (USA)"))
        try! Data("SBI\0".utf8).write(to: lib2.appendingPathComponent("dc game.sbi"))
        var lib2Index = RedumpIndex(); lib2Index.system["Sea Adventure (USA)"] = "dc"
        ConversionLog.record(source: W.appendingPathComponent("somewhere/dc game.gdi"), chds: [lib2.appendingPathComponent("dc game.chd")])
        let ra3 = W.appendingPathComponent("retroarch-sort"); try? fm.createDirectory(at: ra3, withIntermediateDirectories: true)
        try! #"{"items":[{"path":"\#(lib2.appendingPathComponent("ps2 game.chd").standardizedFileURL.path)","label":"ps2 game"}]}"#
            .write(to: ra3.appendingPathComponent("Sony - PlayStation 2.lpl"), atomically: true, encoding: .utf8)
        let plan = Organize.plan(folder: lib2, style: .readable, index: lib2Index, checked: RedumpCache.all(), chdman: chdman)
        let planned = Dictionary(uniqueKeysWithValues: plan.moves.map { ($0.from.lastPathComponent, $0.toDir.lastPathComponent) })
        check(planned == ["Star (Disc 1).chd": "PlayStation", "Star (Disc 2).chd": "PlayStation", "ps2 game.chd": "PlayStation 2",
                          "wii game.rvz": "Wii", "dc game.chd": "Dreamcast"], "each game's system worked out (from the CHD, the RVZ header, or Redump)", "\(planned)")
        check(plan.unknown.map(\.lastPathComponent) == ["mystery.chd"], "a game whose system can't be told stays", "\(plan.unknown.map(\.lastPathComponent))")
        check(plan.playlists.map(\.from.lastPathComponent) == ["Star.m3u"] && plan.renameable == 1, "the .m3u moves with its discs; one can take its Redump name")
        let outcome = Organize.apply(plan, folder: lib2, rename: true, retroArchFolder: ra3)
        check(outcome.moved == 5 && outcome.renamed == 1, "moved 5, renamed 1", "\(outcome)")
        check(exists(lib2.appendingPathComponent("PlayStation/Star (Disc 2).chd")) && exists(lib2.appendingPathComponent("PlayStation/Star.m3u"))
              && exists(lib2.appendingPathComponent("Dreamcast/Sea Adventure (USA).chd")) && exists(lib2.appendingPathComponent("Wii/wii game.rvz"))
              && exists(lib2.appendingPathComponent("Saturn/already sorted.chd")) && exists(lib2.appendingPathComponent("mystery.chd")),
              "files are in their system folders (already-sorted and unknown ones untouched)",
              ((fm.enumerator(atPath: lib2.path)?.allObjects as? [String]) ?? []).sorted().joined(separator: ", "))
        check(RedumpCache.lookup(lib2.appendingPathComponent("Dreamcast/Sea Adventure (USA).chd"))?.isMatch == true
              && ConversionLog.load()[W.appendingPathComponent("somewhere/dc game.gdi").standardizedFileURL.path]?.first?.hasSuffix("Dreamcast/Sea Adventure (USA).chd") == true,
              "the Redump result and Clean Up Originals' record follow the move")
        let ra3Items = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: ra3.appendingPathComponent("Sony - PlayStation 2.lpl")))) as? [String: Any])?["items"] as? [[String: Any]] ?? []
        check(ra3Items.first?["path"] as? String == lib2.appendingPathComponent("PlayStation 2/ps2 game.chd").standardizedFileURL.path && outcome.playlistEntries == 1,
              "RetroArch playlists point at the new places", "\(ra3Items)")
        check(exists(lib2.appendingPathComponent("Dreamcast/Sea Adventure (USA).sbi")) && !exists(lib2.appendingPathComponent("dc game.sbi")),
              "a game's .sbi moves and is renamed with it")
        let again = Organize.plan(folder: lib2, style: .readable, index: lib2Index, checked: RedumpCache.all(), chdman: chdman)
        check(again.moves.isEmpty, "a second run finds nothing to move")
        // Undo Last Sort
        check(Organize.lastSort()?.moves.count == 7, "the sort is recorded (5 games, a .sbi, an .m3u)", "\(Organize.lastSort()?.moves.count ?? -1)")
        let undone = Organize.undoLast(retroArchFolder: ra3)
        let afterUndo = ((fm.enumerator(atPath: lib2.path)?.allObjects as? [String]) ?? []).sorted()
        check(undone.restored == 7 && undone.skipped == 0
              && afterUndo == ["Saturn", "Saturn/already sorted.chd", "Star (Disc 1).chd", "Star (Disc 2).chd", "Star.m3u",
                               "dc game.chd", "dc game.sbi", "mystery.chd", "ps2 game.chd", "wii game.rvz"],
              "Undo Last Sort puts every file back with its old name, and removes the folders it made", "\(undone) \(afterUndo)")
        check(((try? String(contentsOf: lib2.appendingPathComponent("Star.m3u"), encoding: .utf8)) ?? "") == "Star (Disc 1).chd\nStar (Disc 2).chd\n",
              "the .m3u is back as it was")
        check(RedumpCache.lookup(lib2.appendingPathComponent("dc game.chd"))?.isMatch == true
              && ConversionLog.load()[W.appendingPathComponent("somewhere/dc game.gdi").standardizedFileURL.path]?.first?.hasSuffix("sort-library/dc game.chd") == true,
              "the Redump result and Clean Up Originals' record go back too")
        let ra3Back = ((try? JSONSerialization.jsonObject(with: Data(contentsOf: ra3.appendingPathComponent("Sony - PlayStation 2.lpl")))) as? [String: Any])?["items"] as? [[String: Any]] ?? []
        check(ra3Back.first?["path"] as? String == lib2.appendingPathComponent("ps2 game.chd").standardizedFileURL.path, "RetroArch playlists point back", "\(ra3Back)")
        check(Organize.lastSort() == nil, "there's nothing left to undo")

        // MARK: LibCrypt
        section("LibCrypt .sbi files")
        let sbiGame = workspace("sbi", from: F, ["ps1/PS1 Game (Disc 1).cue", "ps1/PS1 Game (Disc 1).bin"], into: W)
        try! Data("SBI\0libcrypt".utf8).write(to: sbiGame.appendingPathComponent("PS1 Game (Disc 1).sbi"))
        let sbiOut = W.appendingPathComponent("sbi-out"), sbiBack = W.appendingPathComponent("sbi-back")
        c.outputDir = sbiOut
        jobs = await runBatch([sbiGame.appendingPathComponent("PS1 Game (Disc 1).cue")])
        check(sha1(sbiOut.appendingPathComponent("PS1 Game (Disc 1).sbi")) == sha1(sbiGame.appendingPathComponent("PS1 Game (Disc 1).sbi"))
              && jobs.first?.detail.contains("with its .sbi") == true, "the .sbi goes next to the CHD, with the same name", jobs.first?.detail ?? "")
        check(Cleanup.scanSources(in: sbiGame, outputDir: sbiOut, sevenZip: nil).converted.first?.files.contains { $0.pathExtension == "sbi" } == true,
              "Clean Up Originals counts the .sbi as one of the originals")
        c.outputDir = sbiBack
        jobs = await runBatch([sbiOut.appendingPathComponent("PS1 Game (Disc 1).chd")])
        check(exists(sbiBack.appendingPathComponent("PS1 Game (Disc 1).sbi")), "extracting the CHD brings the .sbi back next to the .cue", jobs.first?.detail ?? "")
        let sbiECM = workspace("sbi-ecm", from: F, ["ecm/ECM Game.cue", "ecm/ECM Game.bin.ecm"], into: W)
        try! Data("SBI\0".utf8).write(to: sbiECM.appendingPathComponent("ECM Game.sbi"))
        c.outputDir = sbiOut
        jobs = await runBatch([sbiECM.appendingPathComponent("ECM Game.cue")])
        check(exists(sbiOut.appendingPathComponent("ECM Game.sbi")), "an ECM game's .sbi too", jobs.first?.detail ?? "")

        // Redump's set of .sbi files
        let sbiZipDir = W.appendingPathComponent("sbi-zip"); try? fm.createDirectory(at: sbiZipDir, withIntermediateDirectories: true)
        try! Data("SBI\0".utf8).write(to: sbiZipDir.appendingPathComponent("A Game (Europe).sbi"))
        try! Data("not one".utf8).write(to: sbiZipDir.appendingPathComponent("readme.txt"))
        let sbiZip = W.appendingPathComponent("sbi.zip")
        makeZip(sbiZipDir, sbiZip)
        let setName = "Sony - PlayStation - SBI Subchannels (1) (2026-06-15 11-49-57).zip"
        do { try LibCrypt.install(zip: sbiZip, name: setName) } catch { check(false, "Redump's set installs", "\(error)") }
        check(LibCrypt.known().keys.sorted() == ["a game (europe)"] && LibCrypt.downloadedName == setName,
              "Redump's set of .sbi files is unpacked (and nothing else), and its name kept", "\(LibCrypt.known().keys.sorted())")
        let notSBI = W.appendingPathComponent("not-sbi.zip")
        makeZip(F.appendingPathComponent("cd/game.cue"), notSBI)
        check((try? LibCrypt.install(zip: notSBI, name: "x.zip")) == nil && LibCrypt.downloadedName == setName,
              "a download without .sbi files is refused, and the set already there stays")

        let redumpSBI = Data("SBI\0".utf8) + Data([0x00, 0x03, 0x25, 0x01] + [UInt8](repeating: 0x41, count: 10))
        try! redumpSBI.write(to: LibCrypt.folder.appendingPathComponent("PS1 Game (Disc 2).sbi"))
        check(LibCrypt.file(for: "ps1 game (disc 2)", in: LibCrypt.known()) != nil, "Redump's names are matched whatever their case")
        check(Converter.libCrypt(for: url("/x/PS1 Game (Disc 2).cue"), original: nil, redumpGame: nil, system: Systems.byID("dc"),
                                 known: LibCrypt.known()) == nil, "only PlayStation games get one")
        let fromRedump = workspace("sbi-redump", from: F, ["ps1/PS1 Game (Disc 2).cue", "ps1/PS1 Game (Disc 2).bin"], into: W)
        jobs = await runBatch([fromRedump.appendingPathComponent("PS1 Game (Disc 2).cue")])
        check((try? Data(contentsOf: sbiOut.appendingPathComponent("PS1 Game (Disc 2).sbi"))) == redumpSBI
              && jobs.first?.detail.contains("with its .sbi") == true, "a LibCrypt game without a .sbi gets Redump's, next to its CHD", jobs.first?.detail ?? "")

        // Made from a CloneCD .sub: two sectors' positions changed, as LibCrypt does
        let ccdDir = W.appendingPathComponent("sbi-ccd"); try? fm.createDirectory(at: ccdDir, withIntermediateDirectories: true)
        func qSub(_ s: Int) -> [UInt8] {
            let data: [UInt8] = [0x41, 0x01, 0x01] + LibCrypt.msf(s) + [0] + LibCrypt.msf(s + 150)
            let crc = LibCrypt.qCRC(data[0..<10])
            return data + [UInt8(crc >> 8), UInt8(crc & 0xFF)]
        }
        var cleanSub: [UInt8] = [], lcSub: [UInt8] = [], lcExpected: [UInt8] = Array("SBI\0".utf8)
        for s in 0..<400 {
            let q = qSub(s)
            var changed = q
            if s == 200 || s == 202 {
                changed[9] ^= 0x01; changed[5] ^= 0x10
                lcExpected += LibCrypt.msf(s + 150) + [1] + Array(changed[0..<10])
            }
            cleanSub += [UInt8](repeating: 0, count: 12) + q + [UInt8](repeating: 0, count: 72)
            lcSub += [UInt8](repeating: 0, count: 12) + changed + [UInt8](repeating: 0, count: 72)
        }
        for (name, sub) in [("LC Game", lcSub), ("Clean Game", cleanSub)] {
            try! "[CloneCD]\nVersion=3\n[Disc]\nSessions=1\n[TRACK 1]\nMODE=2\nINDEX 1=0\n".write(to: ccdDir.appendingPathComponent(name + ".ccd"), atomically: true, encoding: .utf8)
            try! Data(count: 400 * 2352).write(to: ccdDir.appendingPathComponent(name + ".img"))
            try! Data(sub).write(to: ccdDir.appendingPathComponent(name + ".sub"))
        }
        check(LibCrypt.fromCloneCD(ccdDir.appendingPathComponent("LC Game.ccd")).map([UInt8].init) == lcExpected,
              "a .sbi is made from a CloneCD .sub: each changed sector's address and Q data", "\(LibCrypt.fromCloneCD(ccdDir.appendingPathComponent("LC Game.ccd"))?.count ?? -1) bytes")
        check(LibCrypt.fromCloneCD(ccdDir.appendingPathComponent("Clean Game.ccd")) == nil, "none when no sector is changed")
        jobs = await runBatch([ccdDir.appendingPathComponent("LC Game.ccd")])
        check((try? Data(contentsOf: sbiOut.appendingPathComponent("LC Game.sbi"))).map([UInt8].init) == lcExpected,
              "converting the CloneCD image puts that .sbi next to its CHD", jobs.first?.detail ?? "")

        // The Library lists LibCrypt games whose CHD has no .sbi
        let lcLib = W.appendingPathComponent("sbi-library"); try? fm.createDirectory(at: lcLib, withIntermediateDirectories: true)
        try! Data(count: 4096).write(to: lcLib.appendingPathComponent("A Game (Europe).chd"))
        try! Data(count: 4096).write(to: lcLib.appendingPathComponent("Other Game (Europe).chd"))
        var lcReport = LibraryReport.build(folder: lcLib, outputDir: nil, sevenZip: nil, log: [:], redump: RedumpIndex(), libCrypt: LibCrypt.known()) { _ in }
        check(lcReport.libCryptListed && lcReport.missingSBI.map(\.chd.lastPathComponent) == ["A Game (Europe).chd"],
              "the Library lists a LibCrypt game whose CHD has no .sbi", "\(lcReport.missingSBI.map(\.chd.lastPathComponent))")
        try! Data("SBI\0".utf8).write(to: lcLib.appendingPathComponent("A Game (Europe).sbi"))
        lcReport = LibraryReport.build(folder: lcLib, outputDir: nil, sevenZip: nil, log: [:], redump: RedumpIndex(), libCrypt: LibCrypt.known()) { _ in }
        check(lcReport.missingSBI.isEmpty, "…and not once it has one")
        lcReport = LibraryReport.build(folder: lcLib, outputDir: nil, sevenZip: nil, log: [:], redump: RedumpIndex()) { _ in }
        check(!lcReport.libCryptListed, "without Redump's set, it offers to download it")
        try? fm.removeItem(at: LibCrypt.folder)
        c.outputDir = nil

        // MARK: Extra copies
        section("Extra copies")
        let ex = W.appendingPathComponent("extra"); try? fm.createDirectory(at: ex.appendingPathComponent("PlayStation"), withIntermediateDirectories: true)
        fakeCHD(ex.appendingPathComponent("game copy 2.chd"), data: 21); fakeCHD(ex.appendingPathComponent("gm.chd"), data: 21)
        check(LibraryReport.keeper(of: [ex.appendingPathComponent("game copy 2.chd"), ex.appendingPathComponent("gm.chd")],
                                   redumpNames: [], checked: [:], datStamp: "").lastPathComponent == "gm.chd", "otherwise the shortest name stays")
        fakeCHD(ex.appendingPathComponent("Real Game (USA).chd"), data: 21)
        check(LibraryReport.keeper(of: [ex.appendingPathComponent("gm.chd"), ex.appendingPathComponent("Real Game (USA).chd")],
                                   redumpNames: ["Real Game (USA)"], checked: [:], datStamp: "").lastPathComponent == "Real Game (USA).chd",
              "the copy named as in Redump stays")
        fakeCHD(ex.appendingPathComponent("PlayStation/x.chd"), data: 21)
        check(LibraryReport.keeper(of: [ex.appendingPathComponent("gm.chd"), ex.appendingPathComponent("PlayStation/x.chd")],
                                   redumpNames: [], checked: [:], datStamp: "").path.hasSuffix("PlayStation/x.chd"), "one in a folder per system beats a shorter name")
        try! "game copy 2.chd\n".write(to: ex.appendingPathComponent("set.m3u"), atomically: true, encoding: .utf8)
        check(LibraryReport.keeper(of: [ex.appendingPathComponent("Real Game (USA).chd"), ex.appendingPathComponent("game copy 2.chd")],
                                   redumpNames: ["Real Game (USA)"], checked: [:], datStamp: "").lastPathComponent == "game copy 2.chd",
              "the copy a playlist lists stays, whatever its name")

        // MARK: Collection against Redump
        section("Collection against Redump")
        let col = W.appendingPathComponent("collection"); try? fm.createDirectory(at: col.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try! fm.copyItem(at: F.appendingPathComponent("chd/game.chd"), to: col.appendingPathComponent("Alpha (USA).chd"))
        try! "FILE \"x.bin\" BINARY\n".write(to: col.appendingPathComponent("sub/Beta (Europe).cue"), atomically: true, encoding: .utf8)
        try! Data().write(to: col.appendingPathComponent("Gamma (Japan).zip"))
        try! fm.copyItem(at: F.appendingPathComponent("chd/game.chd"), to: col.appendingPathComponent("mystery.chd"))
        try! Data().write(to: col.appendingPathComponent("Epsilon (USA).txt"))   // not a game file
        RedumpCache.store(col.appendingPathComponent("mystery.chd"), .match("Delta (USA)"))
        var colIndex = RedumpIndex()
        for (g, sys) in [("Alpha (USA)", "psx"), ("Beta (Europe)", "psx"), ("Delta (USA)", "psx"), ("Epsilon (USA)", "psx"),
                         ("Gamma (Japan)", "ss"), ("Zeta (USA)", "ss"), ("Only (USA)", "dc"), ("Hand Added (USA)", "")] {
            colIndex.trackCount[g] = 1
            if !sys.isEmpty { colIndex.system[g] = sys }
            colIndex.roms[String(repeating: "0", count: 30) + String(format: "%010d", colIndex.roms.count)] = [.init(game: g, name: g + ".bin")]
        }
        try! Data().write(to: col.appendingPathComponent("hand added (usa).iso"))
        let colReport = LibraryReport.build(folder: col, outputDir: nil, sevenZip: nil, log: [:], redump: colIndex, checked: RedumpCache.all()) { _ in }
        let comp = colReport.completeness
        check(comp.map(\.name) == ["DATs you added", "Sega Saturn", "Sony PlayStation"], "systems you have games for are listed (not Dreamcast)", "\(comp.map(\.name))")
        let psxSet = comp.first { $0.id == "psx" }
        check(psxSet?.have.count == 3 && psxSet?.total == 4 && psxSet?.missing == ["Epsilon (USA)"],
              "PlayStation: 3 of 4, by Redump name or remembered match; Epsilon missing", "\(psxSet.map { "\($0.have.keys.sorted()) missing \($0.missing)" } ?? "none")")
        check(psxSet?.have["Delta (USA)"]?.lastPathComponent == "mystery.chd" && psxSet?.have["Beta (Europe)"]?.lastPathComponent == "Beta (Europe).cue",
              "a remembered match counts whatever the file's name; originals in subfolders count")
        check(comp.first { $0.id == "ss" }.map { $0.have.count == 1 && $0.total == 2 } == true, "Saturn: 1 of 2 (a zip named as in Redump counts)")
        check(comp.first { $0.id == "" }?.have.count == 1, "names match whatever their capitals")
        let colCSV = colReport.collectionCSV()
        check(colCSV.contains("Sony PlayStation,Epsilon (USA),Missing,\n") && colCSV.contains("Sega Saturn,Gamma (Japan),Have,/") && colCSV.contains("/collection/Gamma (Japan).zip\n"),
              "the have/missing list saves as CSV", colCSV)
        check(colReport.csv().contains("Redump collection,Sony PlayStation,,have 3 of 4,"), "the report's CSV has each system's count")
        check(LibraryReport.completeness(files: [], index: RedumpIndex(), checked: [:]).isEmpty, "no DATs, no list")

        // MARK: Damaged files
        section("Damaged files")
        if has("dolphin-tool") {
        let dmg = workspace("damage", from: F, ["chd/game.chd", "chd/bad.chd"], into: W)
        let dolphin = Converter.findTool("dolphin-tool")!
        // A GameCube disc of random data: dolphin-tool stores it uncompressed, so damage to it reads without error
        var randomISO = FileHandle(forReadingAtPath: "/dev/urandom")!.readData(ofLength: 4 << 20)
        randomISO.replaceSubrange(0..<6, with: Data("GTEST2".utf8)); randomISO.replaceSubrange(0x1C..<0x20, with: Data([0xC2, 0x33, 0x9F, 0x3D]))
        let randISO = W.appendingPathComponent("random.iso"); try! randomISO.write(to: randISO)
        func dolphinRVZ(_ iso: URL, _ out: URL) {
            let p = Process(); p.executableURL = dolphin
            p.arguments = ["convert", "-i", iso.path, "-o", out.path, "-f", "rvz", "-c", "zstd", "-l", "5", "-b", "131072"]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
            try? p.run(); p.waitUntilExit()
        }
        let randRVZ = dmg.appendingPathComponent("random.rvz")
        dolphinRVZ(randISO, randRVZ)
        let rvzData = try! Data(contentsOf: randRVZ)
        try! rvzData.prefix(rvzData.count * 6 / 10).write(to: dmg.appendingPathComponent("cut.rvz"))
        let dc = DamageCheck.shared
        dc.clear(); dc.recheck = false
        dc.add([dmg])
        check(dc.items.map(\.url.lastPathComponent) == ["bad.chd", "cut.rvz", "game.chd", "random.rvz"], "CHDs and RVZs in a folder are added",
              "\(dc.items.map(\.url.lastPathComponent))")
        dc.start(); while dc.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        func dItem(_ n: String) -> DamageCheck.Item? { dc.items.first { $0.url.lastPathComponent == n } }
        func dWhy(_ n: String) -> String { dItem(n).map { "\($0.state) \($0.why ?? "")" } ?? "missing" }
        check(dItem("game.chd")?.state == .ok && dItem("random.rvz")?.state == .ok, "undamaged CHD and RVZ pass", "\(dWhy("game.chd")); \(dWhy("random.rvz"))")
        check(dItem("bad.chd")?.state == .damaged, "a damaged CHD is found", dWhy("bad.chd"))
        check(dItem("cut.rvz")?.state == .damaged, "an RVZ cut short is found", dWhy("cut.rvz"))
        check(DamageRecord.entry(for: randRVZ, in: DamageRecord.all())?.sha1 == sha1(randISO), "the RVZ's disc SHA-1 is remembered")
        check(dc.message.hasPrefix("2 damaged, 2 undamaged."), "summary", dc.message)
        // A second check skips files found undamaged recently, and reads damaged ones again
        dc.clear(); dc.add([dmg]); dc.start(); while dc.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        check(dItem("game.chd")?.remembered != nil && dItem("bad.chd")?.remembered == nil && dItem("bad.chd")?.state == .damaged,
              "files found undamaged recently aren't read again; damaged ones are", dc.message)
        // Damage dolphin-tool can't see: the data changes but the file's size and date don't
        let attrs = try! fm.attributesOfItem(atPath: randRVZ.path)
        let fh = try! FileHandle(forWritingTo: randRVZ); try! fh.seek(toOffset: 300_000); fh.write(Data(repeating: 0x58, count: 16)); try! fh.close()
        try! fm.setAttributes([.modificationDate: attrs[.modificationDate]!], ofItemAtPath: randRVZ.path)
        dc.recheck = true
        dc.clear(); dc.add([randRVZ]); dc.start(); while dc.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        check(dItem("random.rvz")?.state == .damaged && dItem("random.rvz")?.why?.contains("changed since") == true,
              "an RVZ whose disc data changed since its last check is found", dWhy("random.rvz"))
        dc.clear(); dc.add([randRVZ]); dc.start(); while dc.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
        check(dItem("random.rvz")?.state == .damaged, "…and still found on the next check")
        dc.recheck = false
        // Against Redump: an RVZ that matched before is compared with Redump's SHA-1
        let good = await DamageCheck.check(dmg.appendingPathComponent("random.rvz"), chdman: c.chdman!, dolphin: dolphin, previous: nil,
                                           redump: ("Rand (USA)", ["0000000000000000000000000000000000000000"]), started: { _ in }, progress: { _ in })
        if case .damaged(let why) = good { check(why.contains("Rand (USA)"), "an RVZ that no longer matches its Redump game is damaged", why) }
        else { check(false, "an RVZ that no longer matches its Redump game is damaged", "\(good)") }
        // The Library Report shows it
        let dmgReport = LibraryReport.build(folder: dmg, outputDir: nil, sevenZip: nil, log: [:], redump: RedumpIndex(), checked: [:],
                                            damageChecks: DamageRecord.all()) { _ in }
        check(dmgReport.damageCheckable.count == 4 && dmgReport.damageChecked == 4
              && dmgReport.damaged.map(\.url.lastPathComponent).sorted() == ["bad.chd", "cut.rvz", "random.rvz"],
              "the Library Report counts checked and damaged files", "\(dmgReport.damageChecked) \(dmgReport.damaged.map(\.url.lastPathComponent))")
        check(dmgReport.csv().contains("Damaged,bad.chd,"), "…and lists them in its CSV")
        // A result follows its file when it's renamed
        DamageRecord.move(dmg.appendingPathComponent("game.chd"), to: dmg.appendingPathComponent("Game (USA).chd"))
        try! fm.moveItem(at: dmg.appendingPathComponent("game.chd"), to: dmg.appendingPathComponent("Game (USA).chd"))
        check(DamageRecord.entry(for: dmg.appendingPathComponent("Game (USA).chd"), in: DamageRecord.all())?.damaged == false, "a result follows a renamed file")
        dc.clear()
        }

        // MARK: Watch folder
        section("Watch folder")
        let wf = WatchFolder.shared, watched = W.appendingPathComponent("watched")
        try? fm.createDirectory(at: watched.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try! fm.copyItem(at: F.appendingPathComponent("plain.iso"), to: watched.appendingPathComponent("old.iso"))
        c.clearAll(); c.clearAddedPatches()
        wf.interval = 3600; wf.settle = 0; wf.autoStart = false
        wf.folder = watched; wf.enabled = true
        check(wf.isWatching, "watching")
        try! fm.copyItem(at: F.appendingPathComponent("ps1.iso"), to: watched.appendingPathComponent("sub/new.iso"))
        try! fm.copyItem(at: F.appendingPathComponent("patch/Base (English).xdelta"), to: watched.appendingPathComponent("Base (English).xdelta"))
        try! "FILE \"half.bin\" BINARY\n  TRACK 01 MODE2/2352\n    INDEX 01 00:00:00\n".write(to: watched.appendingPathComponent("half.cue"), atomically: true, encoding: .utf8)
        wf.look()
        check(c.jobs.isEmpty, "a new file isn't added until it's stopped changing")
        wf.look()
        check(c.jobs.map(\.url.lastPathComponent) == ["new.iso"], "a new game (in a subfolder) is added; one already there isn't", "\(c.jobs.map(\.url.lastPathComponent))")
        check(c.addedPatches.map(\.lastPathComponent) == ["Base (English).xdelta"], "a new patch goes into the patches box")
        try! fm.copyItem(at: F.appendingPathComponent("cd/game.bin"), to: watched.appendingPathComponent("half.bin"))
        wf.look(); wf.look()
        check(c.jobs.contains { $0.url.lastPathComponent == "half.cue" } && c.jobs.first { $0.url.lastPathComponent == "half.cue" }?.state == .queued,
              "a .cue waits for its .bin to arrive")
        wf.enabled = false
        check(!wf.isWatching, "stops watching when turned off")
        c.clearAll(); c.clearAddedPatches(); wf.folder = nil

        // MARK: CSO / ZSO
        section("CSO and ZSO (maxcso)")
        check(Converter.findTool("maxcso") != nil, "maxcso found")
        c.outputFormat = .cso; c.verify = true
        let cso = workspace("cso", from: F, ["psp.iso", "ps2.iso", "cd/game.cue", "cd/game.bin"], into: W)
        let csoCHD = workspace("cso-chd", from: F, ["chd/ps2.chd"], into: W)
        c.clearAll(); c.add([cso])
        check(Set(c.jobs.map(\.url.lastPathComponent)) == ["psp.iso", "ps2.iso", "game.cue"], "making CSO/ZSO, a folder scan picks up the games")
        jobs = await runBatch([cso.appendingPathComponent("psp.iso"), cso.appendingPathComponent("ps2.iso"), cso.appendingPathComponent("game.cue"),
                               csoCHD.appendingPathComponent("ps2.chd")])
        var unpackNote = ""
        func unpacked(_ f: URL) -> String? {
            let out = W.appendingPathComponent("cso-check-\(UUID().uuidString).iso")
            defer { try? fm.removeItem(at: out) }
            let p = Process(); p.executableURL = Converter.findTool("maxcso"); p.arguments = ["--decompress", f.path, "-o", out.path]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
            do { try p.run() } catch { unpackNote = "couldn't run maxcso: \(error)"; return nil }
            let said = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            unpackNote = "maxcso exit \(p.terminationStatus), \(Int(totalSize([out]))) bytes: \(said.suffix(300))"
            return sha1(out)
        }
        check(job(jobs, "psp.iso")?.state == .done && unpacked(cso.appendingPathComponent("psp.cso")) == sha1(F.appendingPathComponent("psp.iso")),
              "a PSP ISO becomes a CSO holding the same ISO", (job(jobs, "psp.iso")?.detail ?? "") + " / " + unpackNote)
        check(job(jobs, "ps2.iso")?.state == .done && unpacked(cso.appendingPathComponent("ps2.zso")) == sha1(F.appendingPathComponent("ps2.iso"))
              && job(jobs, "ps2.iso")?.detail.contains("verified") == true, "a PS2 ISO becomes a ZSO (for OPL), verified", (job(jobs, "ps2.iso")?.detail ?? "") + " / " + unpackNote)
        check(job(jobs, "ps2.chd")?.state == .done && unpacked(csoCHD.appendingPathComponent("ps2.zso")) == sha1(F.appendingPathComponent("ps2.iso")),
              "a DVD CHD is unpacked and becomes a ZSO", job(jobs, "ps2.chd")?.detail ?? "")
        check(job(jobs, "game.cue")?.state == .failed && job(jobs, "game.cue")?.detail.contains("CD image") == true,
              "a CD image (BIN/CUE) is refused with a reason", job(jobs, "game.cue")?.detail ?? "")
        c.csoFormat = .cso
        let cso2 = workspace("cso-always", from: F, ["ps2.iso"], into: W)
        jobs = await runBatch([cso2.appendingPathComponent("ps2.iso")])
        check(exists(cso2.appendingPathComponent("ps2.cso")), "“Always CSO” makes a CSO even for a PS2 game")
        c.csoFormat = .automatic; c.outputFormat = .chd; c.verify = false
        c.clearAll()

        // MARK: Tools' output
        section("Reading what tools print")
        do {
            // A tool that prints a lot and exits at once: every line must be read before its result is used.
            let sh = url("/bin/sh"), script = "i=0; while [ $i -lt 3000 ]; do echo \"line $i\"; i=$((i+1)); done; printf 'last, no newline'"
            var short: [String] = []
            for _ in 0..<25 {
                let (status, lines) = await ToolRun.run(sh, ["-c", script], watchdog: false) { _ in }
                if status != 0 || lines.count != 3001 || lines.last != "last, no newline" { short.append("\(lines.count) lines, status \(status)") }
            }
            check(short.isEmpty, "all of a tool's output is read before it's used, every time (25 runs)", short.joined(separator: "; "))
            var seen: [String] = [], misses = 0
            for _ in 0..<10 {
                seen = []
                _ = await c.run(sh, ["-c", script]) { seen.append($0) }
                if seen.count != 3001 || seen.last != "last, no newline" { misses += 1 }
            }
            check(misses == 0, "…for conversions too (10 runs)", "\(misses) runs short, last \(seen.count) lines")
        }

        // MARK: Encrypted PBPs, and what tools complain about
        section("Encrypted PBPs, and the tool's own complaint")
        do {
            // A PBP's skeleton: the header, then DATA.PSAR at 0x100 with one disc, or a multi-disc table pointing at two.
            func pbp(_ name: String, discHeaders: [String]) -> URL {
                var b = [UInt8](repeating: 0, count: 0x100 + 0x400 + 0x1000 * discHeaders.count)
                b[0..<4] = [0, 0x50, 0x42, 0x50]; b[4] = 0; b[6] = 1
                for k in 0..<8 { b[8 + k * 4] = k == 7 ? 0x00 : 0x28; b[9 + k * 4] = k == 7 ? 0x01 : 0 }   // DATA.PSAR at 0x100
                func put(_ s: [UInt8], at o: Int) { b.replaceSubrange(o..<o + s.count, with: s) }
                func disc(_ header: String, at o: Int) {
                    put(Array("PSISOIMG0000".utf8), at: o)
                    put(header == "PGD" ? [0, 0x50, 0x47, 0x44, 1, 0, 0, 0] : Array(header.utf8), at: o + 0x400)
                }
                if discHeaders.count == 1 { disc(discHeaders[0], at: 0x100) }
                else {
                    put(Array("PSTITLEIMG000000".utf8), at: 0x100)
                    for (k, h) in discHeaders.enumerated() {
                        let rel = 0x400 + 0x1000 * k
                        put([UInt8(rel & 0xFF), UInt8(rel >> 8 & 0xFF), 0, 0], at: 0x100 + 0x200 + k * 4)
                        disc(h, at: 0x100 + rel)
                    }
                }
                let u = W.appendingPathComponent("pbp-kinds/\(name).PBP")
                try? fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data(b).write(to: u)
                return u
            }
            let store = pbp("Store Game", discHeaders: ["PGD"]), made = pbp("Made Game", discHeaders: ["SLUS_000.01"])
            let storeTwo = pbp("Store Two", discHeaders: ["SLUS_000.01", "PGD"]), madeTwo = pbp("Made Two", discHeaders: ["SLUS_000.01", "SLUS_000.02"])
            check(Converter.pbpIsEncrypted(store) && !Converter.pbpIsEncrypted(made), "an encrypted PBP is told from one made by PSXPackager or popstation")
            check(Converter.pbpIsEncrypted(storeTwo) && !Converter.pbpIsEncrypted(madeTwo), "…multi-disc ones too")
            let short = W.appendingPathComponent("pbp-kinds/Short.PBP")
            try? Data([0, 0x50, 0x42, 0x50, 0, 0]).write(to: short)
            check(!Converter.pbpIsEncrypted(short) && !Converter.pbpIsEncrypted(F.appendingPathComponent("cd/game.cue")),
                  "a cut-off PBP, or another file, isn't taken for an encrypted one")
            check(Converter.pbpDamage(short) == nil && Converter.pbpDamage(made) == nil && Converter.pbpDamage(F.appendingPathComponent("cd/game.cue")) == nil,
                  "a PBP without its tables of blocks, or another file, isn't checked for damage")
            check(Converter.damagedPBP(1, of: 9) == "It's damaged (1 of its 9 blocks of disc data is corrupt), so PSXPackager can't read it"
                  && Converter.damagedPBP(3, of: 15) == "It's damaged (3 of its 15 blocks of disc data are corrupt), so PSXPackager can't read it",
                  "a damaged PBP: how many of its blocks are corrupt")
            c.clearAll(); c.add([store, made])
            let turned = c.jobs.first { $0.url.lastPathComponent == "Store Game.PBP" }, kept = c.jobs.first { $0.url.lastPathComponent == "Made Game.PBP" }
            check(turned?.state == .failed && turned?.detail == Converter.encryptedPBP && kept?.state == .queued,
                  "an encrypted PBP is turned down as it's added, saying why (PSXPackager would say only “Invalid TOC!”)",
                  "\(turned?.detail ?? "none") / \(String(describing: kept?.state))")
            c.clearAll()

            // "— see log" (there's no log in the command): the tool's own complaint instead.
            let chdman = ["  [chdman] chdman - MAME Compressed Hunks of Data (CHD) manager 0.289",
                          "  [chdman] Error: file already exists", "  [chdman] Fatal error occurred: 1"]
            check(Converter.reason("chdman failed (exit 1) — see log", toolLines: chdman, game: "Game")
                  == "chdman failed (exit 1), saying “Error: file already exists”", "a failure says what the tool complained of")
            check(Converter.reason("PSXPackager failed (exit 1) — see log",
                                   toolLines: ["  [psxpackager] Processing /games/Armored Core.PBP", "  [psxpackager] Invalid TOC!",
                                               "  [psxpackager] Arithmetic operation resulted in an overflow."], game: "Armored Core")
                  == "PSXPackager failed (exit 1), saying “Invalid TOC!”", "…its first complaint")
            check(Converter.reason("chdman failed (exit 1) — see log",
                                   toolLines: ["  [chdman] Compressing /games/Mission Failed (Track 1).bin", "  [chdman] Warning: unusual pregap"],
                                   game: "Mission Failed") == "chdman failed (exit 1)",
                  "…not the game's own name (“Mission Failed”) or a warning; with nothing to quote, just the reason")
            check(Converter.reason("Can't find the file", toolLines: chdman, game: "Game") == "Can't find the file",
                  "a reason without “see log” is left as it is")
            check(Converter.complaint(in: ["Extracting Disc 1 - 0%1%76%", "Index was outside the bounds of the array."], game: "")
                  == "Index was outside the bounds of the array.", "…and .NET's way of crashing (PSXPackager is a .NET app)")
            let long = String(repeating: "x", count: 300)
            check(Converter.complaint(in: ["Error: " + long], game: "")?.count == 201, "a long complaint is cut to 200 characters")
        }

        // MARK: What differs on Linux
        section("SHA-1, Deflate, LZ4, the Trash and disks (the parts that differ on Linux)")
        do {
            func hex(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }
            check(hex(PortableSHA1.hash(data: Data())) == "da39a3ee5e6b4b0d3255bfef95601890afd80709"
                  && hex(PortableSHA1.hash(data: Data("abc".utf8))) == "a9993e364706816aba3e25717850c26c9cd0d89d"
                  && hex(PortableSHA1.hash(data: Data(repeating: 0x61, count: 1_000_000))) == "34aa973cd4c4daa4f61eeb2bdbad27316534016f",
                  "SHA-1 in Swift gives the standard answers")
            var pieces = PortableSHA1()
            for chunk in stride(from: 0, to: 1_000_000, by: 7_777) { pieces.update(data: Data(repeating: 0x61, count: min(7_777, 1_000_000 - chunk))) }
            check(hex(pieces.finalize()) == "34aa973cd4c4daa4f61eeb2bdbad27316534016f", "…fed in uneven pieces too")
            #if canImport(CryptoKit)
            let sizes = [1, 55, 56, 57, 63, 64, 65, 119, 120, 128, 1000, 70_001]
            check(sizes.allSatisfy { n in
                let d = Data((0..<n).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ n) })
                return hex(PortableSHA1.hash(data: d)) == hex(Array(Insecure.SHA1.hash(data: d)))
            }, "…and the same as CryptoKit's, at every padding length")
            #endif
            // LZ4: "abcd", then 8 bytes from 4 back, then "!"
            check(LZ4.decode([0x44, 0x61, 0x62, 0x63, 0x64, 0x04, 0x00, 0x10, 0x21], limit: 100).map { String(decoding: $0, as: UTF8.self) } == "abcdabcdabcd!",
                  "an LZ4 block unpacks")
            check(LZ4.decode([0x44, 0x61, 0x62, 0x63, 0x64, 0x09, 0x00], limit: 100) == nil, "…and a bad one is refused")
            // Deflate (raw), from Python's zlib: "hello hello hello hello world"
            let deflated: [UInt8] = [0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0xc8, 0xc0, 0x20, 0xcb, 0xf3, 0x8b, 0x72, 0x52, 0x00]
            check(Inflate.decode(deflated, limit: 100).map { String(decoding: $0, as: UTF8.self) } == "hello hello hello hello world",
                  "a Deflate stream unpacks", Inflate.decode(deflated, limit: 100).map { String(decoding: $0, as: UTF8.self) } ?? "nil")
            #if canImport(Compression)
            // Against Apple's: data that compresses well and badly, so stored, fixed and dynamic blocks all come up
            var text = Data()
            for i in 0..<3000 { text.append(contentsOf: Array("line \(i % 97) of a sample disc's text, more or less ".utf8)) }
            var noise = Data(count: 20_000); for i in 0..<noise.count { noise[i] = UInt8(truncatingIfNeeded: (i &* 2_654_435_761) >> 13) }
            func apple(_ d: Data, _ algorithm: compression_algorithm) -> [UInt8] {
                var out = [UInt8](repeating: 0, count: d.count + 4096)
                let n = out.withUnsafeMutableBufferPointer { o in d.withUnsafeBytes { i in
                    compression_encode_buffer(o.baseAddress!, o.count, i.bindMemory(to: UInt8.self).baseAddress!, d.count, nil, algorithm) } }
                return Array(out.prefix(n))
            }
            for (name, d) in [("text", text), ("noise", noise), ("mixed", text.prefix(30_000) + noise)] {
                check(Inflate.decode(apple(d, COMPRESSION_ZLIB), limit: d.count) == Array(d), "Deflate in Swift unpacks what Apple's packed (\(name))")
                check(LZ4.decode(apple(d, COMPRESSION_LZ4_RAW), limit: d.count) == Array(d), "LZ4 in Swift unpacks what Apple's packed (\(name))")
            }
            #endif
            check((DiskSpace.free(at: W) ?? 0) > 0 && !DiskSpace.volumeName(W).isEmpty && !DiskSpace.isNetwork(W),
                  "free space, the disk's name, and that it's not a network drive")
            #if os(Linux)
            let junk = W.appendingPathComponent("trash me.txt"); try? Data("x".utf8).write(to: junk)
            let trashHome = URL(fileURLWithPath: ProcessInfo.processInfo.environment["XDG_DATA_HOME"] ?? NSHomeDirectory() + "/.local/share").appendingPathComponent("Trash")
            do { try Platform.trash(junk) } catch { check(false, "a file goes to the Trash", "\(error)") }
            let info = (try? String(contentsOf: trashHome.appendingPathComponent("info/trash me.txt.trashinfo"), encoding: .utf8)) ?? ""
            check(!exists(junk) && exists(trashHome.appendingPathComponent("files/trash me.txt")) && info.contains("Path=") && info.contains("trash%20me.txt"),
                  "a file goes to the desktop's Trash, with a note of where it was", info)
            #endif
        }

        // MARK: Open PS2 Loader
        section("Open PS2 Loader covers, and FAT32's 4 GB limit")
        do {
            check(OPL.gameID(systemCNF: "BOOT2 = cdrom0:\\SLUS_200.62;1\r\nVER = 1.00\r\n") == "SLUS_200.62", "a PS2 disc's ID, from its SYSTEM.CNF")
            check(OPL.gameID(systemCNF: "BOOT2=cdrom0:\\SCES_500.51;1") == "SCES_500.51", "…written without spaces too")
            check(OPL.gameID(systemCNF: "BOOT = cdrom:\\SLUS_000.01;1") == nil, "a PlayStation disc has no PS2 ID")
            check(OPL.gameID(F.appendingPathComponent("ps2.iso")) == "SLUS_123.45", "read from a PS2 ISO")
            let zso = cso.appendingPathComponent("ps2.zso"), pspCSO = cso.appendingPathComponent("psp.cso")
            check(OPL.gameID(zso) == "SLUS_123.45", "…and from inside a ZSO")
            let isoBytes = (try? Data(contentsOf: F.appendingPathComponent("ps2.iso"))) ?? Data()
            let zsoBytes = DiscReader(zso).map { Data($0.read(0, isoBytes.count + 10)) } ?? Data()
            check(!isoBytes.isEmpty && zsoBytes == isoBytes, "a ZSO reads back as its whole ISO", "\(zsoBytes.count) of \(isoBytes.count) bytes")
            let pspBytes = (try? Data(contentsOf: F.appendingPathComponent("psp.iso"))) ?? Data()
            let csoBytes = DiscReader(pspCSO).map { Data($0.read(0, pspBytes.count)) } ?? Data()
            check(!pspBytes.isEmpty && csoBytes == pspBytes, "…and a CSO too", "\(csoBytes.count) of \(pspBytes.count) bytes")
            check(OPL.title(url("/x/DVD/SLUS_200.62.Gran Turismo 4.iso")) == "Gran Turismo 4" && OPL.title(url("/x/DVD/Gran Turismo 4 (USA).zso")) == "Gran Turismo 4 (USA)",
                  "a game's title, without the ID old OPL file names start with")

            let drive = W.appendingPathComponent("opl"), dvd = drive.appendingPathComponent("DVD")
            try? fm.createDirectory(at: dvd, withIntermediateDirectories: true)
            try? fm.createDirectory(at: drive.appendingPathComponent("CD"), withIntermediateDirectories: true)
            try? fm.copyItem(at: zso, to: dvd.appendingPathComponent("Ps2 Game (USA).zso"))
            try? fm.copyItem(at: F.appendingPathComponent("ps2.iso"), to: dvd.appendingPathComponent("SLUS_123.45.Ps2 Game.iso"))
            try? fm.copyItem(at: F.appendingPathComponent("ps1.iso"), to: drive.appendingPathComponent("CD/Not PS2.iso"))
            #if canImport(AppKit)
            let bigRep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 280, pixelsHigh: 400, bitsPerSample: 8, samplesPerPixel: 4,
                                          hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            let coverPNG = bigRep.representation(using: .png, properties: [:])!
            let fetch: FrontendMedia.Fetch = { u in u.path.hasSuffix("/Sony_-_PlayStation_2/master/Named_Boxarts/Ps2 Game (USA).png") ? coverPNG : nil }
            var o = await OPL.add(folder: dvd, fetch: fetch)   // (its DVD folder chosen: the drive's top folder is used)
            let art = drive.appendingPathComponent("ART/SLUS_123.45_COV.jpg")
            check(o.games == 3 && o.downloaded == 1 && o.alreadyHad == 1 && o.noID == ["Not PS2.iso"] && exists(art),
                  "each game's cover goes in ART, named by its disc ID; a second copy of a game shares it, and a disc without an ID is reported",
                  FrontendMedia.describe(o, frontend: .opl))
            let props = CGImageSourceCreateWithURL(art as CFURL, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
            let isJPEG = (try? Data(contentsOf: art))?.starts(with: [0xFF, 0xD8]) == true
            check(isJPEG && props?[kCGImagePropertyPixelWidth] as? Int == 140 && props?[kCGImagePropertyPixelHeight] as? Int == 200,
                  "as a 140 × 200 JPEG, the size OPL shows", "\(String(describing: props?[kCGImagePropertyPixelWidth])) × \(String(describing: props?[kCGImagePropertyPixelHeight]))")
            o = await OPL.add(folder: drive, fetch: fetch)
            check(o.downloaded == 0 && o.alreadyHad == 2, "covers already there are kept", FrontendMedia.describe(o, frontend: .opl))
            let none = await FrontendMedia.add(folder: cso, frontend: .opl, esdeMedia: nil, index: RedumpIndex(), checked: [:], fetch: fetch)
            check(FrontendMedia.describe(none, frontend: .opl).hasPrefix("No games found"), "a folder without DVD or CD in it says what to choose")
            #endif

            // FAT32
            check(!DiskSpace.isFAT(W), "this computer's own disk isn't FAT32")
            check(DiskSpace.fatProblem(url("/x/a.zso"), size: 4.2e9, place: "USB") == nil
                  && DiskSpace.fatProblem(url("/x/a.zso"), size: 4.4e9, place: "USB")?.contains("exFAT") == true, "FAT32 holds files up to 4.29 GB")
            let fat = W.appendingPathComponent("fat"), card = W.appendingPathComponent("fat-card")
            try? fm.createDirectory(at: fat, withIntermediateDirectories: true); try? fm.createDirectory(at: card, withIntermediateDirectories: true)
            let big = fat.appendingPathComponent("Big Game.zso"), small = fat.appendingPathComponent("Small Game.zso")
            fm.createFile(atPath: big.path, contents: nil)
            if let h = try? FileHandle(forWritingTo: big) { try? h.truncate(atOffset: 4_400_000_000); try? h.close() }   // (sparse: takes no space)
            try! Data(count: 1000).write(to: small)
            DiskSpace.fatOverride = { $0.path.contains("fat-card") }
            c.copyDestination = card
            let bigNote = await c.copyToDevice([big], id: nil)
            check(bigNote?.contains("FAT32") == true && !exists(card.appendingPathComponent("Big Game.zso")),
                  "a game over 4.29 GB isn't copied to a FAT32 card, and the log says why", bigNote ?? "nil")
            _ = await c.copyToDevice([small], id: nil)
            check(exists(card.appendingPathComponent("Small Game.zso")), "a smaller one is")

            // OPL's split format ("ul"): 1 GiB pieces at the drive's top level, listed in ul.cfg
            check(OPL.ulCRC("Gran Turismo 4") == 0xC45A5E1D && OPL.ulCRC("God of War II") == 0xBA7BEEF8
                  && OPL.ulCRC("Final Fantasy XII (USA) abcdefgh") == 0x97774C19,
                  "a split game's checksum is OPL's (values from its own C code, up to 32 characters)",
                  String(format: "%08X", OPL.ulCRC("Gran Turismo 4")))
            check(OPL.pieceName(name: "Gran Turismo 4", id: "SCUS_973.28", part: 10) == "ul.C45A5E1D.SCUS_973.28.0a",
                  "pieces are named as OPL looks for them")
            check(OPL.splitName("Pokémon Café", id: "X") == "Pokemon Cafe", "names in ul.cfg are plain ASCII")
            check(OPL.splitName("Metal Gear Solid 3 - Snake Eater (USA) (Rev 1)", id: "X") == "Metal Gear Solid 3 - Snake Eater",
                  "…and up to 32 characters, losing brackets first", OPL.splitName("Metal Gear Solid 3 - Snake Eater (USA) (Rev 1)", id: "X"))
            let splitDrive = W.appendingPathComponent("opl-split")
            try? fm.createDirectory(at: splitDrive, withIntermediateDirectories: true)
            let piece = 100_000
            let first = try? OPL.writeSplit(zso, to: splitDrive, id: "SLUS_123.45", name: "Ps2 Game (USA)", pieceSize: UInt64(piece))
            let firstPieces = first.map { OPL.pieces(of: $0, in: splitDrive) } ?? []
            var joined = Data()
            for f in firstPieces { joined.append((try? Data(contentsOf: f)) ?? Data()) }
            check(first?.parts == (isoBytes.count + piece - 1) / piece && joined == isoBytes
                  && firstPieces.dropLast().allSatisfy { DiscImages.fileSize($0) == UInt64(piece) },
                  "a ZSO is unpacked into pieces that join up to its ISO", "\(first?.parts ?? 0) pieces, \(joined.count) of \(isoBytes.count) bytes")
            let cfg = [UInt8]((try? Data(contentsOf: splitDrive.appendingPathComponent("ul.cfg"))) ?? Data())
            check(cfg.count == 64 && String(decoding: cfg[0..<14], as: UTF8.self) == "Ps2 Game (USA)" && cfg[14] == 0
                  && String(decoding: cfg[32..<46], as: UTF8.self) == "ul.SLUS_123.45" && Int(cfg[47]) == first?.parts
                  && cfg[48] == first?.media && cfg[53] == 0x08,
                  "ul.cfg lists it in OPL's 64 bytes: name, ul. and ID, pieces, disc type")
            check(OPL.splitGames(in: splitDrive) == [first].compactMap { $0 } && OPL.hasSplit(id: "SLUS_123.45", size: UInt64(isoBytes.count), in: splitDrive),
                  "…and reads back")
            _ = try? OPL.writeSplit(F.appendingPathComponent("ps2.iso"), to: splitDrive, id: "SLUS_999.99", name: "Other Game", pieceSize: UInt64(piece))
            let again = try? OPL.writeSplit(F.appendingPathComponent("ps2.iso"), to: splitDrive, id: "SLUS_123.45", name: "Renamed Game", pieceSize: UInt64(piece))
            check(OPL.splitGames(in: splitDrive).map(\.id) == ["SLUS_999.99", "SLUS_123.45"] && !firstPieces.contains(where: exists)
                  && again.map { OPL.pieces(of: $0, in: splitDrive).allSatisfy(exists) } == true,
                  "the same disc again replaces its pieces and entry, keeping other games'")
            check(((try? fm.contentsOfDirectory(atPath: splitDrive.path)) ?? []).allSatisfy { !$0.hasPrefix(".converterator-partial") },
                  "no temporary pieces are left")
            #if canImport(AppKit)
            let splitFetch: FrontendMedia.Fetch = { u in u.path.hasSuffix("/Named_Boxarts/Renamed Game.png") ? coverPNG : nil }
            o = await OPL.add(folder: splitDrive, fetch: splitFetch)
            check(o.games == 2 && o.downloaded == 1 && o.notFound == ["Other Game"] && exists(splitDrive.appendingPathComponent("ART/SLUS_123.45_COV.jpg")),
                  "Download Artwork gives split games their covers too", FrontendMedia.describe(o, frontend: .opl))
            #endif

            // Copying a game too big for FAT32 to an OPL drive splits it (here: a sparse 4.4 GB ISO, its split
            // copy already there as sparse pieces, so nothing big is written)
            let fatOPL = W.appendingPathComponent("fat-opl"), fatDVD = fatOPL.appendingPathComponent("DVD")
            try? fm.createDirectory(at: fatDVD, withIntermediateDirectories: true)
            let bigISO = fat.appendingPathComponent("Big PS2 Game.iso"), mystery = fat.appendingPathComponent("Mystery.iso")
            try? fm.copyItem(at: F.appendingPathComponent("ps2.iso"), to: bigISO)
            fm.createFile(atPath: mystery.path, contents: nil)
            for f in [bigISO, mystery] { if let h = try? FileHandle(forWritingTo: f) { try? h.truncate(atOffset: 4_400_000_000); try? h.close() } }
            let bigGame = OPL.SplitGame(name: "Big PS2 Game", id: "SLUS_123.45", parts: 5, media: OPL.dvdMedia)
            for (k, p) in OPL.pieces(of: bigGame, in: fatOPL).enumerated() {
                fm.createFile(atPath: p.path, contents: nil)
                if let h = try? FileHandle(forWritingTo: p) { try? h.truncate(atOffset: k < 4 ? OPL.pieceSize : 4_400_000_000 - 4 * OPL.pieceSize); try? h.close() }
            }
            try? OPL.record(bigGame).write(to: fatOPL.appendingPathComponent("ul.cfg"))
            DiskSpace.fatOverride = { $0.path.contains("fat-card") || $0.path.contains("fat-opl") }
            c.copyDestination = fatDVD
            let splitNote = await c.copyToDevice([bigISO], id: nil)
            check(splitNote?.contains("already on") == true, "a PS2 game too big for FAT32 counts as on an OPL drive when it's there in pieces", splitNote ?? "nil")
            let mysteryNote = await c.copyToDevice([mystery], id: nil)
            check(mysteryNote?.contains("FAT32") == true && c.log.contains("disc ID couldn't be read") && !exists(fatDVD.appendingPathComponent("Mystery.iso")),
                  "one whose disc ID can't be read isn't copied, saying why", mysteryNote ?? "nil")
            DiskSpace.fatOverride = nil; c.copyDestination = nil
            try? fm.removeItem(at: fat); try? fm.removeItem(at: fatOPL); try? fm.removeItem(at: splitDrive)
        }

        // MARK: Network drives
        section("Games on a network drive")
        do {
            check(!DiskSpace.isNetwork(W), "this Mac's own disk isn't a network drive")
            let nas = workspace("nas-share", from: F, ["cd/game.cue", "cd/game.bin"], into: W)
            DiskSpace.networkOverride = { $0.path.contains("/nas-share") }
            c.verify = true; c.log = ""
            var jobs = await runBatch([nas.appendingPathComponent("game.cue")])
            var j = job(jobs, "nas-share/game.cue")
            check(j?.state == .done && j?.detail.contains("verified") == true && exists(nas.appendingPathComponent("game.chd"))
                  && c.log.contains("to this Mac to convert it here") && c.log.contains("copied game.chd to"),
                  "a game on a network drive is copied here, converted and verified here, and its CHD copied back", j?.detail ?? "nil")
            check(((try? fm.contentsOfDirectory(atPath: nas.path)) ?? []).allSatisfy { !$0.hasPrefix(".converterator-partial") }
                  && !tempFolders().contains { $0.hasPrefix("converterator-here-") }, "nothing temporary is left, there or here")
            let local = workspace("local-for-nas", from: F, ["cd/game.cue", "cd/game.bin"], into: W)
            let nasOut = W.appendingPathComponent("nas-share-out")
            c.outputDir = nasOut; c.log = ""
            jobs = await runBatch([local.appendingPathComponent("game.cue")])
            check(exists(nasOut.appendingPathComponent("game.chd")) && c.log.contains("copied game.chd to") && !c.log.contains("to this Mac to convert"),
                  "a CHD saved to a network drive is made here first, then copied there", job(jobs, "game.cue")?.detail ?? "nil")
            c.outputDir = nil
            // No room on this Mac: read and written where it is
            let tmpPath = fm.temporaryDirectory.standardizedFileURL.path
            DiskSpace.override = { u in u.path.contains("converterator-here-") || u.standardizedFileURL.path == tmpPath ? 1_000 : nil }
            c.overwrite = true; c.log = ""
            jobs = await runBatch([nas.appendingPathComponent("game.cue")])
            j = job(jobs, "nas-share/game.cue")
            check(j?.state == .done && c.log.contains("so it's read from there") && c.log.contains("written straight to"),
                  "without room on this Mac, it's converted on the network drive as before", c.log)
            DiskSpace.override = nil; DiskSpace.networkOverride = nil
            c.overwrite = false; c.verify = false
        }

        // MARK: Saving to a FAT32 card
        section("Saving to a FAT32 card")
        do {
            let card = W.appendingPathComponent("fat-save"), realLimit = DiskSpace.fatLimit
            let wasSorting = c.organizeBySystem
            try? fm.createDirectory(at: card, withIntermediateDirectories: true)
            DiskSpace.fatOverride = { $0.path.contains("/fat-save") }
            c.organizeBySystem = false; c.outputFormat = .chd; c.verify = true; c.outputDir = card
            check(DiskSpace.fatMessage("Big.chd", size: 5e9, at: card).contains("Big.chd is 5") == true
                  && DiskSpace.fatMessage("Big.chd", size: nil, at: card).contains("came out over 4.29 GB"), "the message says how big, or that it reached the limit")
            // (The sample discs stand in for big games: the limit is lowered to 500 KB.)
            DiskSpace.fatLimit = 500_000
            let games = workspace("fat-games", from: F, ["plain.iso"], into: W)
            let noise = games.appendingPathComponent("Noisy Game.iso")
            try! Data((0..<(1 << 20)).map { _ in UInt8.random(in: 0...255) }).write(to: noise)
            c.log = ""
            var jobs = await runBatch([games.appendingPathComponent("plain.iso")])
            check(job(jobs, "plain.iso")?.state == .done && exists(card.appendingPathComponent("plain.chd")) && c.log.contains("copied plain.chd to"),
                  "a game that might come out too big is made on this Mac first, and goes to the card when it fits", job(jobs, "plain.iso")?.detail ?? "nil")
            jobs = await runBatch([noise])
            let noisy = job(jobs, "Noisy Game.iso")
            check(noisy?.state == .failed && noisy?.detail.contains("formatted FAT32") == true && noisy?.detail.contains("Noisy Game.chd is") == true
                  && !exists(card.appendingPathComponent("Noisy Game.chd")),
                  "one that doesn't fit fails before anything is written to the card, saying how big it came out", noisy?.detail ?? "nil")
            check(((try? fm.contentsOfDirectory(atPath: card.path)) ?? []).allSatisfy { !$0.hasPrefix(".converterator-partial") }
                  && !tempFolders().contains { $0.hasPrefix("converterator-here-") }, "nothing half-made is left on the card or this Mac")
            // Extracting: the size is known first
            DiskSpace.fatLimit = 100_000
            let dvdCHD = workspace("fat-chd", from: F, ["chd/ps2.chd"], into: W).appendingPathComponent("ps2.chd")
            jobs = await runBatch([dvdCHD])
            check(job(jobs, "ps2.chd")?.state == .failed && job(jobs, "ps2.chd")?.detail.contains("ps2.iso is") == true
                  && !exists(card.appendingPathComponent("ps2.iso")), "a DVD CHD isn't extracted to an ISO too big for the card", job(jobs, "ps2.chd")?.detail ?? "nil")
            let rvzDir = W.appendingPathComponent("fat-rvz"), rvz = rvzDir.appendingPathComponent("GC Game.rvz")
            try? fm.createDirectory(at: rvzDir, withIntermediateDirectories: true)
            _ = await c.dolphinConvert(F.appendingPathComponent("gc/GC Game (USA).iso"), to: rvz, rvz: true)
            check(Converter.dolphinDiscSize(rvz) == Double(DiscImages.fileSize(F.appendingPathComponent("gc/GC Game (USA).iso"))),
                  "an RVZ's header gives its disc's size", "\(Converter.dolphinDiscSize(rvz) ?? 0)")
            jobs = await runBatch([rvz])
            check(job(jobs, "GC Game.rvz")?.state == .failed && job(jobs, "GC Game.rvz")?.detail.contains("formatted FAT32") == true
                  && !exists(card.appendingPathComponent("GC Game.iso")), "nor an RVZ to an ISO too big for it", job(jobs, "GC Game.rvz")?.detail ?? "nil")
            // A tool that stopped at the limit
            DiskSpace.fatLimit = realLimit
            let stopped = card.appendingPathComponent("stopped.chd"), elsewhere = W.appendingPathComponent("stopped.chd")
            for f in [stopped, elsewhere] {
                fm.createFile(atPath: f.path, contents: nil)
                if let h = try? FileHandle(forWritingTo: f) { try? h.truncate(atOffset: 4_294_967_295); try? h.close() }   // (sparse)
            }
            check(DiskSpace.reachedFATLimit(stopped) && !DiskSpace.reachedFATLimit(elsewhere) && !DiskSpace.reachedFATLimit(card.appendingPathComponent("plain.chd")),
                  "a file that stopped at 4 GB on a FAT32 card is told from other failures")
            DiskSpace.fatOverride = nil; c.outputDir = nil; c.verify = false; c.organizeBySystem = wasSorting
            for d in [card, games, rvzDir, dvdCHD.deletingLastPathComponent()] { try? fm.removeItem(at: d) }
            try? fm.removeItem(at: elsewhere)
        }

        // MARK: Other disc image formats
        section("CloneCD, Alcohol, DiscJuggler, Nero and cdrdao images")
        do {
            let di = W.appendingPathComponent("images"); try? fm.createDirectory(at: di, withIntermediateDirectories: true)
            let chdman = Converter.findTool("chdman")!
            func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
            func le32(_ v: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
            func le64(_ v: Int) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }
            // (Joins byte arrays; long chains of + are too slow for older compilers to type-check.)
            func cat(_ parts: [UInt8]...) -> [UInt8] { parts.flatMap { $0 } }
            func zeros(_ n: Int) -> [UInt8] { [UInt8](repeating: 0, count: n) }
            let data = try! Data(contentsOf: F.appendingPathComponent("cd/game.bin"))   // "Good Game (USA)" in the test DAT
            let n = data.count / 2352
            let audio = Data((0..<(2352 * 300)).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 5) })
            let silence = Data(count: 2352 * 150)
            func extracted(_ chd: URL) -> [String: Data] {
                let out = W.appendingPathComponent("images-x/\(UUID().uuidString)"); try? fm.createDirectory(at: out, withIntermediateDirectories: true)
                let p = Process(); p.executableURL = chdman; p.arguments = ["extractcd", "-i", chd.path, "-o", out.appendingPathComponent("x.cue").path, "-sb"]
                p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
                try? p.run(); p.waitUntilExit()
                var r: [String: Data] = [:]
                for f in (try? fm.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)) ?? [] { r[f.lastPathComponent] = try? Data(contentsOf: f) }
                return r
            }
            let index = RedumpDB.load(F.appendingPathComponent("redump.dat")) ?? RedumpIndex()

            // CloneCD: one data track, then an audio track with its pregap in the .img
            let ccd = di.appendingPathComponent("Clone Game.ccd")
            try? (data + silence + audio).write(to: di.appendingPathComponent("Clone Game.img"))
            try? "[CloneCD]\r\nVersion=3\r\n[Disc]\r\nTocEntries=5\r\nSessions=1\r\n[TRACK 1]\r\nMODE=2\r\nINDEX 1=0\r\n[TRACK 2]\r\nMODE=0\r\nINDEX 0=\(n)\r\nINDEX 1=\(n + 150)\r\n"
                .write(to: ccd, atomically: true, encoding: .utf8)
            let ccdTracks = (try? DiscImages.tracks(ccd)) ?? []
            check(DiscImages.cueSheet(ccdTracks, trackName: { "T\($0).bin" })
                  == "FILE \"T1.bin\" BINARY\n  TRACK 01 MODE2/2352\n    INDEX 01 00:00:00\nFILE \"T2.bin\" BINARY\n  TRACK 02 AUDIO\n    INDEX 00 00:00:00\n    INDEX 01 00:02:00\n",
                  "CloneCD: tracks and the audio track's pregap read from the .ccd", ccdTracks.map { "\($0)" }.joined(separator: "\n"))
            let ccdCue = try? DiscImages.rewrite(ccd, name: "Clone Game", into: W.appendingPathComponent("images-x/ccd-cue"))
            let ccdT1 = W.appendingPathComponent("images-x/ccd-cue/Clone Game (Track 1).bin")
            check(ccdCue != nil && RedumpResult.check(tracks: [ccdT1], index: index) { _ in }.isMatch,
                  "CloneCD: rewritten in Redump's layout, so its data track matches Redump")
            c.clearAll(); c.add([di.appendingPathComponent("Clone Game.img")])
            check(c.jobs.map(\.url.lastPathComponent) == ["Clone Game.ccd"], "adding the .img adds its .ccd")
            jobs = await runBatch([ccd])
            let ccdOut = extracted(di.appendingPathComponent("Clone Game.chd"))
            check(job(jobs, "Clone Game.ccd")?.state == .done && ccdOut["x (Track 1).bin"] == data && ccdOut["x (Track 2).bin"] == silence + audio,
                  "CloneCD becomes a CHD holding the same tracks", job(jobs, "Clone Game.ccd")?.detail ?? "")
            check(Set(Converter.sourceFiles(for: ccd).map(\.lastPathComponent)) == ["Clone Game.ccd", "Clone Game.img"],
                  "its originals are the .ccd and .img (for Move to Trash and Clean Up)")
            try? "[CloneCD]\nVersion=3\n[Disc]\nSessions=2\n[TRACK 1]\nMODE=2\nINDEX 1=0\n".write(to: di.appendingPathComponent("Two Sessions.ccd"), atomically: true, encoding: .utf8)
            try? data.write(to: di.appendingPathComponent("Two Sessions.img"))
            jobs = await runBatch([di.appendingPathComponent("Two Sessions.ccd")])
            check(job(jobs, "Two Sessions.ccd")?.state == .failed && job(jobs, "Two Sessions.ccd")?.detail.contains("sessions") == true,
                  "a multi-session CloneCD image is refused with a reason", job(jobs, "Two Sessions.ccd")?.detail ?? "")

            // Alcohol: sectors with 96 bytes of subchannel after each; the audio track's pregap isn't stored
            let sub = Data(repeating: 0xEE, count: 96)
            var mdf = Data()
            for s in 0..<n { mdf += data[(s * 2352)..<((s + 1) * 2352)] + sub }
            for s in 0..<300 { mdf += audio[(s * 2352)..<((s + 1) * 2352)] + sub }
            try? mdf.write(to: di.appendingPathComponent("Alcohol Game.mdf"))
            var mds = [UInt8](repeating: 0, count: 0x58)
            mds.replaceSubrange(0..<16, with: Array("MEDIA DESCRIPTOR".utf8)); mds[0x10] = 1; mds[0x11] = 5
            mds.replaceSubrange(0x14..<0x16, with: le16(1)); mds.replaceSubrange(0x50..<0x54, with: le32(0x58))
            let blocksAt = 0x58 + 0x18, extrasAt = blocksAt + 3 * 0x50, footerAt = extrasAt + 3 * 8, nameAt = footerAt + 16
            mds += cat(le32(-150), le32(n + 450), le16(1), [3, 1], le16(1), le16(2), le32(0), le32(blocksAt))
            var lead = [UInt8](repeating: 0, count: 0x50); lead[4] = 0xA0; mds += lead
            func block(_ mode: UInt8, _ point: UInt8, _ extra: Int, _ plba: Int, _ offset: Int) -> [UInt8] {
                var b = [UInt8](repeating: 0, count: 0x50)
                b[0] = mode; b[1] = 8; b[4] = point
                b.replaceSubrange(0x0C..<0x10, with: le32(extra)); b.replaceSubrange(0x10..<0x12, with: le16(2448))
                b.replaceSubrange(0x24..<0x28, with: le32(plba)); b.replaceSubrange(0x28..<0x30, with: le64(offset))
                b.replaceSubrange(0x30..<0x34, with: le32(1)); b.replaceSubrange(0x34..<0x38, with: le32(footerAt))
                return b
            }
            mds += cat(block(0xEC, 1, extrasAt + 8, 0, 0), block(0xA9, 2, extrasAt + 16, n + 150, n * 2448))
            mds += cat(le32(0), le32(0), le32(0), le32(n), le32(150), le32(300))
            mds += cat(le32(nameAt), [0], zeros(11), Array("*.mdf".utf8), [0])
            let mdsURL = di.appendingPathComponent("Alcohol Game.mds")
            try? Data(mds).write(to: mdsURL)
            let mdsTracks = (try? DiscImages.tracks(mdsURL)) ?? []
            check(DiscImages.cueSheet(mdsTracks, trackName: { "T\($0).bin" })
                  == "FILE \"T1.bin\" BINARY\n  TRACK 01 MODE2/2352\n    INDEX 01 00:00:00\nFILE \"T2.bin\" BINARY\n  TRACK 02 AUDIO\n    PREGAP 00:02:00\n    INDEX 01 00:00:00\n",
                  "Alcohol: tracks read from the .mds (the lead-in entry skipped, the unstored pregap kept as PREGAP)",
                  mdsTracks.map { "\($0)" }.joined(separator: "\n"))
            c.clearAll(); c.add([di.appendingPathComponent("Alcohol Game.mdf")])
            check(c.jobs.map(\.url.lastPathComponent) == ["Alcohol Game.mds"], "adding the .mdf adds its .mds")
            jobs = await runBatch([mdsURL])
            let mdsOut = extracted(di.appendingPathComponent("Alcohol Game.chd"))
            check(job(jobs, "Alcohol Game.mds")?.state == .done && mdsOut["x (Track 1).bin"] == data && mdsOut["x (Track 2).bin"] == audio,
                  "Alcohol becomes a CHD holding the same tracks, without the subchannel data", job(jobs, "Alcohol Game.mds")?.detail ?? "")
            let cut = di.appendingPathComponent("Cut Short.mds")
            try? Data(mds).write(to: cut); try? mdf.prefix(2448 * 10).write(to: di.appendingPathComponent("Cut Short.mdf"))
            jobs = await runBatch([cut])
            check(job(jobs, "Cut Short.mds")?.state == .failed && job(jobs, "Cut Short.mds")?.detail.contains("shorter") == true,
                  "an incomplete .mdf fails with a reason", job(jobs, "Cut Short.mds")?.detail ?? "")

            // DiscJuggler: two sessions (an audio track, then a Mode 2 data track in 2336-byte sectors), pregaps stored
            let mode2 = Data((0..<(2336 * 550)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 1) })
            let session1 = silence + audio
            func header() -> [UInt8] { cat([0xFF, 0xFF, 0, 0, 1, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFF, 0x64, 5, 0x2A, 2, 0], zeros(29), le16(0x98)) }
            func track(_ mode: Int, _ number: Int, _ session: Int, _ start: Int, _ length: Int, _ readMode: Int) -> [UInt8] {
                cat(header(), le16(2), le32(150), le32(length - 150), le32(0), [0, 0], le32(mode), le32(0), le32(session), le32(number),
                    le32(start), le32(length), zeros(16), le32(readMode), le32(mode == 0 ? 0 : 4), zeros(9 + 12 + 4 + 99))
            }
            func sessionBlock(_ tracks: Int) -> [UInt8] { cat([0, UInt8(tracks)], zeros(7), [1, 0, 0, 0, 0xFF, 0xFF]) }
            var descriptor: [UInt8] = cat([2], sessionBlock(1), track(0, 0, 0, 0, 450, 2), sessionBlock(1), track(2, 1, 1, 11850, 550, 1), sessionBlock(0))
            descriptor += cat(header(), le32(12400), [0], zeros(0x5F - 0x35 - 8), le32(0x80000006))
            descriptor += le32(descriptor.count + 4)
            let cdi = di.appendingPathComponent("Juggler Game.cdi")
            try? (session1 + mode2 + Data(descriptor)).write(to: cdi)
            let cdiTracks = (try? DiscImages.tracks(cdi)) ?? []
            check(DiscImages.cueSheet(cdiTracks, trackName: { "T\($0).bin" })
                  == "FILE \"T1.bin\" BINARY\n  TRACK 01 AUDIO\n    INDEX 01 00:00:00\nFILE \"T2.bin\" BINARY\n  TRACK 02 MODE2/2336\n    PREGAP 02:34:00\n    INDEX 01 00:00:00\n",
                  "DiscJuggler: tracks read from the descriptor; the gap between sessions kept as PREGAP so the data stays at its address",
                  cdiTracks.map { "\($0)" }.joined(separator: "\n"))
            jobs = await runBatch([cdi])
            let info = tags(di.appendingPathComponent("Juggler Game.chd"))
            let cdiOut = extracted(di.appendingPathComponent("Juggler Game.chd"))
            check(job(jobs, "Juggler Game.cdi")?.state == .done && info.contains("FRAMES:300 PREGAP:0") && info.contains("FRAMES:400 PREGAP:11550")
                  && cdiOut["x (Track 1).bin"] == audio && cdiOut["x (Track 2).bin"].map { $0.suffix(2336 * 400) } == mode2.suffix(2336 * 400),
                  "DiscJuggler becomes a CHD with each track's data, and the data track at the same address (11,850)",
                  (job(jobs, "Juggler Game.cdi")?.detail ?? "") + "\n" + info)

            // Nero and cdrdao: chdman reads them itself
            try? data.write(to: di.appendingPathComponent("toc game.bin"))
            try? "CD_ROM_XA\n\nTRACK MODE2_RAW\nDATAFILE \"toc game.bin\" \(DiscImages.msf(n))\n".write(to: di.appendingPathComponent("Toc Game.toc"), atomically: true, encoding: .utf8)
            check(Converter.sourceFiles(for: di.appendingPathComponent("Toc Game.toc")).map(\.lastPathComponent) == ["Toc Game.toc", "toc game.bin"],
                  "a .toc's data files are its originals")
            // A .toc saved in Latin-1 (not valid UTF-8) is still read
            let latin = di.appendingPathComponent("Latin.toc")
            try? "CD_ROM\nTRACK MODE1\nDATAFILE \"Pokémon Café.bin\"\n".data(using: .isoLatin1)?.write(to: latin)
            check(DiscImages.dataFileNames(latin) == ["Pokémon Café.bin"], "a Latin-1 .toc's file names are read",
                  DiscImages.dataFileNames(latin).joined(separator: ", "))
            try? FileManager.default.removeItem(at: latin)
            jobs = await runBatch([di.appendingPathComponent("Toc Game.toc")])
            check(job(jobs, "Toc Game.toc")?.state == .done && extracted(di.appendingPathComponent("Toc Game.chd")).values.contains(data),
                  "a cdrdao .toc becomes a CHD", job(jobs, "Toc Game.toc")?.detail ?? "")
            try? Data(repeating: 1, count: 4096).write(to: di.appendingPathComponent("Old Nero.nrg"))
            c.clearAll(); c.add([di])
            check(Set(c.jobs.map { $0.url.pathExtension }) == ["ccd", "mds", "cdi", "toc", "nrg"], "a folder scan picks up all five formats (and not the .img, .mdf or .bin)",
                  c.jobs.map(\.url.lastPathComponent).joined(separator: ", "))
            c.clearAll()
        }

        // MARK: Device profiles, the running total, covers
        section("Device profiles, the running total and covers")
        do {
            let saved = (c.outputFormat, c.organizeBySystem, c.systemFolderStyle, c.makeM3U, c.verify, c.retroArchPlaylists, c.csoFormat, c.pbpFolders)
            for p in DeviceProfile.allCases {
                p.apply(to: c)
                check(DeviceProfile.current(c) == p, "“\(p.label)” sets its options, and they're shown as that profile",
                      "\(String(describing: DeviceProfile.current(c)))")
            }
            DeviceProfile.steamDeck.apply(to: c)
            check(c.outputFormat == .chd && c.systemFolderStyle == .esde && c.organizeBySystem && ArtworkDownload.shared.frontend == .esde,
                  "Steam Deck: CHD, ES-DE folder names, and Download Artwork for ES-DE")
            DeviceProfile.ps2.apply(to: c)
            check(c.outputFormat == .cso && c.csoFormat == .zso && ArtworkDownload.shared.frontend == .opl, "PS2: ZSO, and Download Artwork for Open PS2 Loader")
            c.verify = false
            check(DeviceProfile.current(c) == nil, "changing an option afterwards shows no profile")
            (c.outputFormat, c.organizeBySystem, c.systemFolderStyle, c.makeM3U, c.verify, c.retroArchPlaylists, c.csoFormat, c.pbpFolders) = saved

            // The running total
            let before = LifetimeStats.load() ?? LifetimeStats()
            let st = workspace("stats", from: F, ["cd/game.cue", "cd/game.bin"], into: W)
            jobs = await runBatch([st.appendingPathComponent("game.cue")])
            let after = LifetimeStats.load() ?? LifetimeStats()
            check(job(jobs, "stats/game.cue")?.state == .done && after.games == before.games + 1 && after.bytesIn > before.bytesIn && after.bytesOut > before.bytesOut,
                  "a converted game is added to the running total (\(after.games) so far)", after.sentence)
            jobs = await runBatch([st.appendingPathComponent("game.cue")])
            check((LifetimeStats.load() ?? LifetimeStats()).games == after.games, "a game whose CHD was already there isn't counted again")
            check(after.sentence.hasPrefix("Converterator has converted \(after.games) game"), "the Overview's sentence", after.sentence)

            #if os(macOS)
            // Covers
            let store = CoverStore.shared
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            let png = rep.representation(using: .png, properties: [:])!
            final class Count: @unchecked Sendable { let lock = NSLock(); var n = 0; func add() { lock.lock(); n += 1; lock.unlock() } ; var value: Int { lock.lock(); defer { lock.unlock() }; return n } }
            let fetched = Count()
            store.fetch = { u in fetched.add(); return u.lastPathComponent == "Armored%20Core%20(USA).png" || u.path.hasSuffix("Armored Core (USA).png") ? png : nil }
            let psx = Systems.byID("psx")!
            store.enabled = false
            check(store.image(system: psx, name: "Armored Core (USA)") == nil && store.isIdle && fetched.value == 0, "with covers off, nothing is downloaded")
            store.enabled = true
            _ = store.image(system: psx, name: "Armored Core (USA)")
            _ = store.image(system: psx, name: "Nothing Here (USA)")
            for _ in 0..<50 where !store.isIdle || fetched.value == 0 { try? await Task.sleep(for: .milliseconds(100)) }
            try? await Task.sleep(for: .milliseconds(200))
            check(store.image(system: psx, name: "Armored Core (USA)") != nil
                  && exists(CoverStore.file(CoverStore.key(psx, "Armored Core (USA)"))), "with covers on, a cover is downloaded once and kept in the app's Covers folder")
            let n = fetched.value
            _ = store.image(system: psx, name: "Nothing Here (USA)")
            try? await Task.sleep(for: .milliseconds(300))
            check(fetched.value == n && exists(CoverStore.missesFile), "a game with no cover isn't asked for again", "\(n) → \(fetched.value)")
            store.enabled = false
            store.fetch = FrontendMedia.download
            #endif
        }

        // MARK: Find Patches on romhacking.net
        section("Find Patches on romhacking.net, and checking for updates at launch")
        #if os(macOS)
        do {
            check(PatchFinder.searchTitle(url("/x/Racing Lagoon (Japan) (Disc 1).cue")) == "Racing Lagoon", "searches by the game's title, without its tags")
            check(PatchFinder.searchURL(title: "Tengai Makyou: Zero & More", kind: .translations).absoluteString
                  == "https://www.romhacking.net/?page=translations&title=Tengai%20Makyou:%20Zero%20%26%20More&search=Go",
                  "the search address for translations", PatchFinder.searchURL(title: "Tengai Makyou: Zero & More", kind: .translations).absoluteString)
            check(PatchFinder.searchURL(title: "Racing Lagoon", kind: .hacks).absoluteString.contains("page=hacks"), "and for hacks")
            let dl = W.appendingPathComponent("downloads"); try? fm.createDirectory(at: dl, withIntermediateDirectories: true)
            try? Data("old".utf8).write(to: dl.appendingPathComponent("old.ips"))
            let finder = PatchFinder.shared
            finder.downloads = dl
            let pf = workspace("patchfinder", from: F, ["cd/game.cue", "cd/game.bin"], into: W)
            c.clearAll(); c.add([pf.appendingPathComponent("game.cue")])
            let id = c.jobs[0].id
            finder.start(for: id, name: "game.cue")
            check(finder.waitingFor?.id == id && finder.newPatches().isEmpty, "a patch already in Downloads isn't offered")
            try? Data("x".utf8).write(to: dl.appendingPathComponent("notes.txt"))
            try? Data("half".utf8).write(to: dl.appendingPathComponent("game english.xdelta.crdownload"))
            try? Data("PATCH".utf8).write(to: dl.appendingPathComponent("game english.ips"))
            let first = finder.newPatches()
            let second = finder.newPatches()
            check(first.isEmpty && second.map(\.lastPathComponent) == ["game english.ips"],
                  "a new patch is offered once its download has finished (not a partial download, not other files)",
                  "\(first.map(\.lastPathComponent)) then \(second.map(\.lastPathComponent))")
            check(finder.newPatches().isEmpty, "and only once")
            finder.use(dl.appendingPathComponent("game english.ips"), for: id)
            check(c.jobs[0].patch?.lastPathComponent == "game english.ips" && finder.waitingFor == nil, "Use This Patch attaches it to the game and stops looking")
            c.clearAll()
            check(UpdateChecker.checkAtLaunch, "checking for updates when the app opens is on unless turned off")
            UpdateChecker.checkAtLaunch = false
            check(!UpdateChecker.checkAtLaunch, "and can be turned off")
            UpdateChecker.checkAtLaunch = true
        }
        #else
        print("  – Mac only")
        #endif

        // MARK: Xbox XISO
        section("Xbox XISO")
        do {
            let xb = W.appendingPathComponent("xbox"); try? fm.createDirectory(at: xb, withIntermediateDirectories: true)
            func bytes(_ n: Int, _ seed: UInt8) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed)) } }
            var files: [String: [UInt8]] = ["default.xbe": bytes(70_000, 1), "Media/Movie.xmv": bytes(5_000, 2),
                                            "Media/Sub/Deep.bin": bytes(2048, 3), "empty.txt": [], "Saves/": []]
            for i in 0..<150 { files["Levels/level\(i).dat"] = bytes(100 + i, UInt8(i)) }   // a folder table of several sectors
            var expected: [String: String] = [:]
            for (path, data) in files where !path.hasSuffix("/") {
                expected[path] = Insecure.SHA1.hash(data: Data(data)).map { String(format: "%02x", $0) }.joined()
            }
            let dump = xb.appendingPathComponent("Halo (USA).iso")
            makeXbox(dump, redump: true, files: files)
            check(XISO.gameOffset(dump) == XISO.redumpOffset && Systems.detect(dump)?.id == "xbox", "a Redump Xbox dump is recognised")
            let original = try? XISO.Image(dump).fileHashes()
            check(original == expected, "its files are read through the folder tree (\(expected.count) files, one folder over several sectors)",
                  "\(original?.count ?? -1) read")
            c.outputFormat = .xiso; c.verify = true
            let other = workspace("xbox-other", from: F, ["psp.iso"], into: W)
            c.clearAll(); c.add([xb, other])
            check(c.jobs.map(\.url.lastPathComponent) == ["Halo (USA).iso"], "making XISOs, a folder scan picks up only Xbox discs",
                  c.jobs.map(\.url.lastPathComponent).joined(separator: ", "))
            jobs = await runBatch([dump, other.appendingPathComponent("psp.iso")])
            let xiso = xb.appendingPathComponent("Halo (USA).xiso.iso")
            check(job(jobs, "Halo (USA).iso")?.state == .done && job(jobs, "Halo (USA).iso")?.detail.contains("verified") == true,
                  "a Redump dump becomes an XISO, verified", job(jobs, "Halo (USA).iso")?.detail ?? "")
            check(exists(xiso), "next to the original it's named .xiso.iso, so the original stays")
            check(XISO.gameOffset(xiso) == 0 && (try? XISO.Image(xiso).fileHashes()) == expected, "the XISO holds exactly the same files")
            let size = totalSize([xiso])
            check(size < 1_000_000 && Int(size) % 0x10000 == 0, "it's packed (\(Int(size)) bytes, from \(Int(totalSize([dump])))) and a multiple of 64 KB")
            let head = Systems.read(xiso, at: 0x10000, 0x20) ?? []
            check(Array(head.prefix(20)) == XISO.magic && XISO.le32(head, 0x14) == 33, "its volume descriptor is at sector 32, with the root folder right after")
            check(job(jobs, "psp.iso")?.state == .failed && job(jobs, "psp.iso")?.detail.contains("Xbox") == true,
                  "an ISO that isn't an Xbox game is refused with a reason", job(jobs, "psp.iso")?.detail ?? "")
            // Packing an XISO again keeps every file
            let again = xb.appendingPathComponent("again.iso")
            let r = try? XISO.rewrite(xiso, to: again)
            check(r?.files == expected.count && (try? XISO.Image(again).fileHashes()) == expected && totalSize([again]) <= size,
                  "an XISO can be packed again without losing anything")
            // A dump cut short fails with a reason, and leaves nothing behind
            let cut = xb.appendingPathComponent("Cut (USA).iso")
            try? fm.copyItem(at: dump, to: cut)
            let h = try! FileHandle(forWritingTo: cut); try! h.truncate(atOffset: XISO.redumpOffset + 60 * 2048); try! h.close()
            jobs = await runBatch([cut])
            check(job(jobs, "Cut (USA).iso")?.state == .failed && job(jobs, "Cut (USA).iso")?.detail.contains("cut short") == true
                  && !exists(xb.appendingPathComponent("Cut (USA).xiso.iso"))
                  && ((try? fm.contentsOfDirectory(atPath: xb.path)) ?? []).allSatisfy { !$0.hasPrefix(".converterator-partial") },
                  "a dump cut short fails with a reason and leaves no partial file", job(jobs, "Cut (USA).iso")?.detail ?? "")
            // Saving into a folder per system gives the plain name
            let style = c.systemFolderStyle
            c.organizeBySystem = true; c.systemFolderStyle = .esde
            jobs = await runBatch([dump])
            check(exists(xb.appendingPathComponent("xbox/Halo (USA).iso")), "sorted into a folder per system, it's xbox/Halo (USA).iso")
            c.organizeBySystem = false; c.systemFolderStyle = style
            c.outputFormat = .chd; c.verify = false
            c.clearAll()
        }


        // MARK: Box art and game lists
        section("Box art and game lists")
        do {
            let lib = W.appendingPathComponent("frontends/roms")
            let psx = lib.appendingPathComponent("psx"), sat = lib.appendingPathComponent("saturn/Sub"), loose = lib.appendingPathComponent("loose")
            for d in [psx, sat, loose] { try? fm.createDirectory(at: d, withIntermediateDirectories: true) }
            for f in ["Armored Core (USA).chd", "Final Fantasy VII (USA) (Disc 1).chd", "Final Fantasy VII (USA) (Disc 2).chd",
                      "Racing Lagoon (English).chd", "Mystery Disc.chd"] { fm.createFile(atPath: psx.appendingPathComponent(f).path, contents: Data("x".utf8)) }
            try? "Final Fantasy VII (USA) (Disc 1).chd\nFinal Fantasy VII (USA) (Disc 2).chd\n".write(to: psx.appendingPathComponent("Final Fantasy VII (USA).m3u"), atomically: true, encoding: .utf8)
            fm.createFile(atPath: sat.appendingPathComponent("Panzer Dragoon (Europe).chd").path, contents: Data("x".utf8))
            fm.createFile(atPath: loose.appendingPathComponent("Somewhere.chd").path, contents: Data("x".utf8))
            // A gamelist a scraper wrote, with its own name for one game
            try? "<?xml version=\"1.0\"?>\n<gameList>\n  <game>\n    <path>./Armored Core (USA).chd</path>\n    <name>Armored Core (scraped)</name>\n    <rating>0.8</rating>\n  </game>\n</gameList>\n"
                .write(to: psx.appendingPathComponent("gamelist.xml"), atomically: true, encoding: .utf8)

            let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])
            let base = "https://raw.githubusercontent.com/libretro-thumbnails/"
            let served: [String: Data] = [
                base + "Sony_-_PlayStation/master/Named_Boxarts/Armored%20Core%20(USA).png": png,
                base + "Sony_-_PlayStation/master/Named_Boxarts/Final%20Fantasy%20VII%20(USA).png": png,
                // In the collection a disc's picture is often a link to the game's
                base + "Sony_-_PlayStation/master/Named_Boxarts/Final%20Fantasy%20VII%20(USA)%20(Disc%201).png": Data("Final Fantasy VII (USA).png".utf8),
                base + "Sony_-_PlayStation/master/Named_Boxarts/Racing%20Lagoon%20(Japan).png": png,
                base + "Sega_-_Saturn/master/Named_Boxarts/Panzer%20Dragoon%20(Europe).png": png,
            ]
            final class Log: @unchecked Sendable { let lock = NSLock(); var urls: [String] = []
                func add(_ s: String) { lock.lock(); urls.append(s); lock.unlock() } }
            let log = Log()
            let fetch: FrontendMedia.Fetch = { u in log.add(u.absoluteString); return served[u.absoluteString] }
            let idx = RedumpIndex(), none: [String: RedumpCache.Entry] = [:]

            check(FrontendMedia.coverURL(system: Systems.byID("psx")!, name: "A/B: C? #1").absoluteString
                  == base + "Sony_-_PlayStation/master/Named_Boxarts/A_B_%20C_%20%231.png", "a cover's address uses libretro's name for it (&*/:`<>?\\|\" become _)")
            let (found, unplaced) = FrontendMedia.games(in: lib, index: idx, checked: none)
            check(found.count == 7 && unplaced.map(\.lastPathComponent) == ["Somewhere.chd"], "games are found in their system folders; one elsewhere isn't placed",
                  "\(found.count): " + found.map(\.file.lastPathComponent).joined(separator: ", "))
            check(found.first { $0.file.lastPathComponent == "Final Fantasy VII (USA) (Disc 2).chd" }?.hidden == true
                  && found.first { $0.file.lastPathComponent == "Final Fantasy VII (USA).m3u" }?.hidden == false, "discs an .m3u lists are hidden, the .m3u isn't")

            var o = await FrontendMedia.add(folder: lib, frontend: .batocera, esdeMedia: nil, index: idx, checked: none, fetch: fetch)
            check(o.downloaded == 6 && o.notFound == ["Mystery Disc.chd"] && o.unplaced.count == 1,
                  "Batocera: covers downloaded (a disc's linked picture followed, a translation finds the Japanese cover)", FrontendMedia.describe(o, frontend: .batocera))
            check(exists(psx.appendingPathComponent("images/Armored Core (USA).png")) && exists(psx.appendingPathComponent("images/Racing Lagoon (English).png"))
                  && exists(lib.appendingPathComponent("saturn/images/Sub/Panzer Dragoon (Europe).png"))
                  && (try? Data(contentsOf: psx.appendingPathComponent("images/Final Fantasy VII (USA) (Disc 1).png"))) == png,
                  "covers go in each system folder's images folder, keeping subfolders")
            check(log.urls.filter { $0.contains("Final%20Fantasy%20VII%20(USA).png") }.count == 1, "each picture is fetched only once")
            let gl = (try? String(contentsOf: psx.appendingPathComponent("gamelist.xml"), encoding: .utf8)) ?? ""
            check(gl.contains("<name>Armored Core (scraped)</name>") && gl.contains("<rating>0.8</rating>")
                  && gl.contains("<image>./images/Armored Core (USA).png</image>"), "an entry already in gamelist.xml keeps its name and gets the cover", gl)
            check(gl.contains("<name>Racing Lagoon</name>") && gl.contains("<thumbnail>./images/Racing Lagoon (English).png</thumbnail>")
                  && gl.contains("<path>./Final Fantasy VII (USA) (Disc 2).chd</path>") && gl.contains("<hidden>true</hidden>")
                  && gl.contains("<name>Final Fantasy VII (USA)</name>") && gl.contains("<name>Mystery Disc</name>"),
                  "new games are added with their names, covers, and discs hidden")
            check(exists(lib.appendingPathComponent("saturn/gamelist.xml")) && !exists(loose.appendingPathComponent("gamelist.xml")), "one gamelist.xml per system folder")
            let before = log.urls.count
            o = await FrontendMedia.add(folder: lib, frontend: .batocera, esdeMedia: nil, index: idx, checked: none, fetch: fetch)
            check(o.downloaded == 0 && o.alreadyHad == 6 && o.listed == 0 && log.urls.count - before == 1,
                  "done again, covers already there aren't downloaded and gamelists aren't changed", FrontendMedia.describe(o, frontend: .batocera))

            // ES-DE: its own folder (with gamelists next to downloaded_media), and an EmuDeck card's
            let esde = W.appendingPathComponent("frontends/ES-DE")
            try? fm.createDirectory(at: esde.appendingPathComponent("downloaded_media"), withIntermediateDirectories: true)
            try? fm.createDirectory(at: esde.appendingPathComponent("gamelists"), withIntermediateDirectories: true)
            o = await FrontendMedia.add(folder: lib, frontend: .esde, esdeMedia: esde.appendingPathComponent("downloaded_media"), index: idx, checked: none, fetch: fetch)
            check(o.downloaded == 6 && exists(esde.appendingPathComponent("downloaded_media/psx/covers/Armored Core (USA).png"))
                  && exists(esde.appendingPathComponent("downloaded_media/saturn/covers/Sub/Panzer Dragoon (Europe).png")),
                  "ES-DE: covers go in downloaded_media/<system>/covers", FrontendMedia.describe(o, frontend: .esde))
            let egl = (try? String(contentsOf: esde.appendingPathComponent("gamelists/psx/gamelist.xml"), encoding: .utf8)) ?? ""
            check(egl.contains("<name>Armored Core</name>") && !egl.contains("<image>"), "ES-DE's own gamelists get names (ES-DE finds covers itself)", egl)
            let card = W.appendingPathComponent("frontends/card/Emulation")
            try? fm.createDirectory(at: card.appendingPathComponent("roms/psx"), withIntermediateDirectories: true)
            try? fm.createDirectory(at: card.appendingPathComponent("tools"), withIntermediateDirectories: true)
            check(FrontendMedia.esdeMediaFolder(for: card.appendingPathComponent("roms"), chosen: nil)?.standardizedFileURL.path
                  == card.appendingPathComponent("tools/downloaded_media").standardizedFileURL.path, "on an EmuDeck card, ES-DE's media is Emulation/tools/downloaded_media")
            let stopped = await FrontendMedia.add(folder: lib, frontend: .batocera, esdeMedia: nil, index: idx, checked: none, fetch: fetch, cancelled: { true })
            check(stopped.cancelled && stopped.downloaded == 0, "Stop stops it")
            try? "not xml <<<".write(to: lib.appendingPathComponent("saturn/gamelist.xml"), atomically: true, encoding: .utf8)
            fm.createFile(atPath: lib.appendingPathComponent("saturn/Nights (USA).chd").path, contents: Data("x".utf8))
            o = await FrontendMedia.add(folder: lib, frontend: .batocera, esdeMedia: nil, index: idx, checked: none, fetch: fetch)
            check((try? String(contentsOf: lib.appendingPathComponent("saturn/gamelist.xml"), encoding: .utf8)) == "not xml <<<" && !o.errors.isEmpty,
                  "a gamelist.xml that can't be read is left alone, with a message", o.errors.joined())
        }

        // MARK: Shortcuts actions
        section("Shortcuts actions")
        #if os(macOS)
        do {
            let sc = workspace("shortcuts", from: F, ["cd/game.cue", "cd/game.bin", "chd/game.chd"], into: W)
            try? fm.moveItem(at: sc.appendingPathComponent("game.chd"), to: sc.appendingPathComponent("existing.chd"))
            c.clearAll()
            var convert = ConvertGamesIntent()
            convert.files = [IntentFile(fileURL: sc.appendingPathComponent("game.cue"), filename: "game.cue")]
            convert.wait = true
            do { _ = try await convert.perform() } catch { check(false, "Convert Games ran", "\(error)") }
            check(exists(sc.appendingPathComponent("game.chd")) && c.jobs.first?.state == .done, "Convert Games converts and waits until done",
                  c.jobs.first?.detail ?? "")
            var damage = CheckForDamageIntent()
            damage.files = [IntentFile(fileURL: sc, filename: "shortcuts")]
            damage.recheck = true
            do { _ = try await damage.perform() } catch { check(false, "Check Games for Damage ran", "\(error)") }
            check(DamageCheck.shared.items.count == 2 && DamageCheck.shared.items.allSatisfy { $0.state == .ok },
                  "Check Games for Damage checks every CHD in a folder", DamageCheck.shared.items.map { "\($0.url.lastPathComponent): \($0.state)" }.joined(separator: ", "))
            var report = LibraryReportIntent()
            report.folder = IntentFile(fileURL: sc, filename: "shortcuts")
            report.format = .csv
            var ran = false
            do { _ = try await report.perform(); ran = true } catch { check(false, "Make Library Report ran", "\(error)") }
            check(ran, "Make Library Report makes a report")
            var bad = CheckForDamageIntent()
            bad.files = [IntentFile(data: Data("x".utf8), filename: "copy.chd")]
            bad.recheck = false
            var refused = ""
            do { _ = try await bad.perform() } catch let e as ShortcutProblem { refused = e.message } catch {}
            check(refused.contains("from a drive"), "a file without a place on disk is refused with a reason", refused)
            c.clearAll(); DamageCheck.shared.clear()
        }
        #else
        print("  – Mac only")
        #endif

        // MARK: Pause and the saved queue
        section("Pause, Resume and the saved queue")
        let pz = W.appendingPathComponent("pause"); try? fm.createDirectory(at: pz, withIntermediateDirectories: true)
        for n in 1...3 {
            try! fm.copyItem(at: F.appendingPathComponent("cd/game.bin"), to: pz.appendingPathComponent("p\(n).bin"))
            try! "FILE \"p\(n).bin\" BINARY\n  TRACK 01 MODE2/2352\n    INDEX 01 00:00:00\n"
                .write(to: pz.appendingPathComponent("p\(n).cue"), atomically: true, encoding: .utf8)
        }
        c.clearAll(); c.add([pz]); c.start()
        while !c.jobs.contains(where: { $0.state == .working }) { try? await Task.sleep(for: .milliseconds(10)) }
        c.pause()
        while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(c.isPaused && c.batchDoneCount == 1 && c.batchQueuedCount == 2, "Pause stops after the current file",
              "paused \(c.isPaused), done \(c.batchDoneCount), waiting \(c.batchQueuedCount)")
        let saved = Converter.loadQueue(from: Converter.queueFile)
        check(saved.count == 3 && saved.filter { $0.state == .queued }.count == 2, "the list is saved as it changes")
        c.start()
        while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(!c.isPaused && c.batchDoneCount == 3 && c.batchJobs.count == 3, "Resume finishes the same batch")

        let slow = workspace("slow", from: F, ["slow/slow.cue", "slow/slow.bin"], into: W)
        c.clearAll(); c.add([slow.appendingPathComponent("slow.cue")]); c.start()
        while c.jobs.first?.progress ?? 0 < 0.01 && c.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
        c.pause(now: true)
        while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(c.isPaused && c.jobs.first?.state == .queued && !exists(slow.appendingPathComponent("slow.chd")),
              "Pause Now puts the file back and deletes its unfinished CHD", c.jobs.first?.detail ?? "")
        c.cancel()
        check(!c.isPaused && c.batchEnd != nil, "Cancel ends a paused batch")

        // A list saved while a file was converting comes back with that file waiting again.
        let qf = W.appendingPathComponent("queue-test.json")
        let fake = [Converter.SavedJob(path: "/a.cue", state: "done", detail: "a.chd", weight: 1, bytesIn: 0, bytesOut: 0, outputs: []),
                    Converter.SavedJob(path: "/b.cue", state: "working", detail: "Compressing — 40%", weight: 1, bytesIn: 0, bytesOut: 0, outputs: [])]
        try! JSONEncoder().encode(fake).write(to: qf)
        let back = Converter.loadQueue(from: qf)
        check(back.map(\.state) == [.done, .queued] && back[1].detail.contains("interrupted"), "an interrupted file is waiting again after a restart")

        // A file that's gone (drive unplugged) fails with a clear message
        let gone = W.appendingPathComponent("gone/away.iso")
        c.clearAll(); c.jobs = [Job(url: gone)]; c.start()
        while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(c.jobs.first?.detail.contains("Can't find the file") == true, "missing file says to connect the drive", c.jobs.first?.detail ?? "")

        // MARK: Free space
        section("Free space")
        check(Converter.logicalSize("Logical size: 1,411,200 bytes") == 1_411_200, "reads chdman's logical size")
        DiskSpace.override = { _ in 1_000_000 }   // pretend every disk has 1 MB free
        let full = workspace("full", from: F, ["cd/game.cue", "cd/game.bin"], into: W)
        c.clearAll(); c.add([full.appendingPathComponent("game.cue")])
        check(c.batchSpaceWarning()?.contains("may need up to") == true, "warns before starting a batch that may not fit")
        c.start(); while c.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
        check(c.jobs.first?.state == .failed && c.jobs.first?.detail.contains("Not enough free space") == true,
              "a file that won't fit fails before starting", c.jobs.first?.detail ?? "")
        check(!exists(full.appendingPathComponent("game.chd")), "nothing written")
        let tight = await CHDCheck.check(F.appendingPathComponent("chd/game.chd"), chdman: c.chdman!, index: db.index,
                                         started: { _ in }, progress: { _ in })
        if case .failure(let e) = tight { check(e.message.contains("to unpack it"), "CHD check warns when there's no room to unpack") }
        else { check(false, "CHD check warns when there's no room to unpack") }
        DiskSpace.override = nil
        check(c.batchSpaceWarning() == nil, "no warning when there's room")
        c.clearAll()

        // MARK: Diagnostic info
        section("Diagnostic info")
        #if os(macOS)
        check(Diagnostics.versionPart("chdman 0.289, built from the unmodified source of MAME 0.289:") == "chdman 0.289"
              && Diagnostics.versionPart("7-Zip 26.06 by Igor Pavlov (https://www.7-zip.org), the official") == "7-Zip 26.06"
              && Diagnostics.versionPart("dolphin-tool from Dolphin 2609b, built from the unmodified source:") == "dolphin-tool from Dolphin 2609b"
              && Diagnostics.versionPart("PSXPackager v1.8.0 by RupertAvery (https://github.com/RupertAvery/PSXPackager), the") == "PSXPackager v1.8.0",
              "tool versions read from their SOURCE.txt")
        c.append("converted \(NSHomeDirectory())/Games/Test.cue")
        let diag = Diagnostics.report()
        check(diag.hasPrefix("Converterator ") && diag.contains("\nmacOS ") && diag.contains("chdman: ") && diag.contains("7-Zip: ")
              && diag.contains("Settings\n") && diag.contains("Recent log (last") && !diag.contains("macOS Version"), "the report has versions, tools, settings and the log")
        check(!diag.contains(NSHomeDirectory()) && diag.contains("~/Games/Test.cue"), "your home folder is shortened to ~")

        // MARK: Updater
        section("Updater checks")
        let zip = repo.appendingPathComponent("dist/Converterator.zip")
        let installed = url("/Applications/Converterator.app")
        if exists(zip), exists(installed), let team = UpdateChecker.teamID(ofCodeAt: installed) {
            check(UpdateChecker.validSignature(installed, teamID: team) && !UpdateChecker.validSignature(installed, teamID: "ABCDE12345"),
                  "signature check accepts the right team only")
            let target = W.appendingPathComponent("upd/Converterator.app")
            try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.copyItem(at: installed, to: target)
            let version = { (NSDictionary(contentsOf: target.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String) ?? "?" }
            let before = version()
            // The version inside the zip, from its Info.plist
            let unzip = Process(); unzip.executableURL = url("/usr/bin/unzip")
            unzip.arguments = ["-p", zip.path, "Converterator.app/Contents/Info.plist"]
            let pipe = Pipe(); unzip.standardOutput = pipe; try? unzip.run()
            let plist = pipe.fileHandleForReading.readDataToEndOfFile(); unzip.waitUntilExit()
            let zipVersion = ((try? PropertyListSerialization.propertyList(from: plist, format: nil)) as? [String: Any])?["CFBundleShortVersionString"] as? String ?? "?"
            do { try UpdateChecker.installUpdate(zip: zip, expectedVersion: "0.0.1", teamID: team, replacing: target); check(false, "wrong version refused") }
            catch { check(version() == before, "wrong version refused, app untouched") }
            do { try UpdateChecker.installUpdate(zip: zip, expectedVersion: zipVersion, teamID: team, replacing: target)
                 check(version() == zipVersion, "signed release installs over a copy", "now \(version())") }
            catch { check(false, "signed release installs over a copy", error.localizedDescription) }
        } else {
            print("  – skipped (needs dist/Converterator.zip from notarize.sh and a signed app in /Applications)")
        }
        #else
        print("  – Mac only")
        #endif

        // MARK: Network
        if network {
            section("redump.org download")
            do {
                let name = try await RedumpDB.fetch(slug: "psx", haveName: nil, haveFile: false)
                let idx = RedumpDB.load(RedumpDB.storedDAT("psx"))
                check((idx?.gameCount ?? 0) > 1000, "PlayStation DAT downloaded and read", "\(name ?? "nil"), \(idx?.gameCount ?? 0) games")
                let again = try await RedumpDB.fetch(slug: "psx", haveName: name, haveFile: true)
                check(again == nil, "not downloaded again when unchanged")
            } catch { check(false, "download from redump.org", "\(error)") }
            section("Redump's LibCrypt files")
            do {
                _ = try await LibCrypt.fetch(force: true)
                check(LibCrypt.known().count > 200 && LibCrypt.file(for: "Ape Escape (Europe)", in: LibCrypt.known()) != nil,
                      "Redump's .sbi files downloaded", "\(LibCrypt.known().count) files, \(LibCrypt.downloadedName ?? "no name")")
                let again = try await LibCrypt.fetch()
                check(again == nil, "not downloaded again when unchanged")
            } catch { check(false, "download Redump's LibCrypt files", "\(error)") }
            section("libretro cover download")
            let sonic = FrontendMedia.Game(file: url("/x/segacd/Sonic CD (USA).chd"), system: Systems.byID("mcd")!, systemFolder: url("/x/segacd"),
                                           lookup: "Sonic CD (USA)", name: "Sonic CD", hidden: false)
            let art = await FrontendMedia.cover(for: sonic, fetch: FrontendMedia.download)
            check(art.map(FrontendMedia.isPNG) == true, "a real cover downloaded from libretro's collection", "\(art?.count ?? 0) bytes")
        }

        print("\n\(passes) passed, \(failures) failed")
        if !skippedSections.isEmpty {
            print("(\(skippedSections.count) section\(skippedSections.count == 1 ? "" : "s") skipped on this computer, for want of: \(Set(skippedSections).sorted().joined(separator: "; ")))")
        }
        exit(failures == 0 ? 0 : 1)
    }
}
