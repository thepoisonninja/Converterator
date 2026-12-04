// Converterator — The conversion queue: adding files, running PSXPackager and chdman, archives, ISO type, track files.
import Foundation
#if canImport(Combine)
import Combine
#endif
#if canImport(Compression)
import Compression
#endif

@MainActor
final class Converter: ObservableObject {
    static let shared = Converter()

    @Published var jobs: [Job] = [] {
        didSet { saveQueueIfChanged() }
    }
    @Published var log: String = ""
    @Published var isRunning = false
    /// A batch stopped with Pause: not running, but its remaining files are still waiting.
    @Published private(set) var isPaused = false
    /// Files put back in the list from last time (shown once, until dismissed).
    @Published var restoredCount = 0
    @Published var outputDir: URL? {
        didSet { AppDefaults.store.set(outputDir?.path, forKey: "outputDir") }
    }
    @Published var overwrite: Bool {
        didSet { AppDefaults.store.set(overwrite, forKey: "overwrite") }
    }
    @Published var makeM3U: Bool {
        didSet { AppDefaults.store.set(makeM3U, forKey: "makeM3U") }
    }

    @Published var verify: Bool {
        didSet { AppDefaults.store.set(verify, forKey: "verify") }
    }
    /// Start converting straight away when files arrive from Finder's "Convert with Converterator".
    @Published var startFromFinder: Bool {
        didSet { AppDefaults.store.set(startFromFinder, forKey: "startFromFinder") }
    }
    /// What to make: CHDs (the usual), or PBPs for a PSP or PS Vita (PlayStation games only).
    @Published var outputFormat: OutputFormat {
        didSet { AppDefaults.store.set(outputFormat.rawValue, forKey: "outputFormat") }
    }
    /// For a PSP: each PBP goes in a folder named after the game, as EBOOT.PBP.
    @Published var pbpFolders: Bool {
        didSet { AppDefaults.store.set(pbpFolders, forKey: "pbpFolders") }
    }
    /// Add converted games to RetroArch's playlists (one per system).
    @Published var retroArchPlaylists: Bool {
        didSet { AppDefaults.store.set(retroArchPlaylists, forKey: "retroArchPlaylists") }
    }
    /// Where RetroArch's playlists are; nil means RetroArch's usual folder.
    @Published var retroArchFolder: URL? {
        didSet { AppDefaults.store.set(retroArchFolder?.path, forKey: "retroArchFolder") }
    }
    var retroArchPlaylistFolder: URL { retroArchFolder ?? RetroArch.defaultFolder }

    func addToRetroArch(made: [URL], playlist: URL?, system: GameSystem?) {
        guard retroArchPlaylists, !made.isEmpty else { return }
        guard let system else { append("  not added to a RetroArch playlist: couldn't tell which system it's for"); return }
        do {
            let file = try RetroArch.add(RetroArch.entries(made: made, playlist: playlist), system: system, folder: retroArchPlaylistFolder)
            append("  added to RetroArch's “\(file.deletingPathExtension().lastPathComponent)” playlist")
        } catch {
            append("  couldn't update the RetroArch playlist: \(error.localizedDescription)")
        }
    }

    /// A folder (an SD card, a Steam Deck share…) finished games are also copied to. Nil: off.
    @Published var copyDestination: URL? {
        didSet { AppDefaults.store.set(copyDestination?.path, forKey: "copyDestination") }
    }

    /// Make: CSO / ZSO: which of the two.
    @Published var csoFormat: CSOFormat {
        didSet { AppDefaults.store.set(csoFormat.rawValue, forKey: "csoFormat") }
    }

    /// Save each game in a folder named for its console ("PlayStation/…" or "psx/…").
    @Published var organizeBySystem: Bool {
        didSet { AppDefaults.store.set(organizeBySystem, forKey: "organizeBySystem") }
    }
    /// Readable folder names ("PlayStation") or the ones ES-DE, Batocera and RetroBat use ("psx").
    @Published var systemFolderStyle: SystemFolderStyle {
        didSet { AppDefaults.store.set(systemFolderStyle.rawValue, forKey: "systemFolderStyle") }
    }
    func systemFolderName(_ s: GameSystem) -> String { systemFolderStyle == .esde ? s.esde : s.folder }

    /// The console a game is for: its Redump match's system, or what the disc itself shows.
    func system(of disc: URL, redump: RedumpResult?) -> GameSystem? {
        Converter.system(of: disc, redump: redump, index: RedumpDB.shared.index)
    }
    nonisolated static func system(of disc: URL, redump: RedumpResult?, index: RedumpIndex) -> GameSystem? {
        switch redump {
        case .match(let game), .partial(let game, _, _):
            if let id = index.system[game], let s = Systems.byID(id) { return s }
        default: break
        }
        return Systems.detect(disc)
    }

    @Published var isoMode: ISOMode {
        didSet { AppDefaults.store.set(isoMode.rawValue, forKey: "isoMode") }
    }

    @Published private(set) var psxpackager: URL? = Converter.findTool("psxpackager")
    @Published private(set) var chdman: URL? = Converter.findTool("chdman")

    /// Looks for the tools again, e.g. after chdman was installed while the app was open.
    func recheckTools() {
        let p = Converter.findTool("psxpackager"), c = Converter.findTool("chdman")
        if p != psxpackager { psxpackager = p }
        if c != chdman { chdman = c }
    }

    static var homebrewInstalled: Bool {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].contains { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private var currentProcess: Process?
    /// For tools run through ToolRun, so Cancel can stop them.
    func setCurrentProcess(_ p: Process) { currentProcess = p }
    /// Keeps the Mac from idle-sleeping while a batch runs.
    private var activity: NSObjectProtocol?
    /// Move source files to the Trash after a successful conversion.
    /// Deliberately not remembered between launches, so it's never on by surprise.
    @Published var trashSources = false

    private(set) var cancelRequested = false
    private var pauseRequested = false
    private var pauseNow = false
    private var pausedAt: Date?

    init() {
        let d = AppDefaults.store
        if let p = d.string(forKey: "outputDir"), FileManager.default.fileExists(atPath: p) {
            outputDir = URL(fileURLWithPath: p, isDirectory: true)
        }
        overwrite = d.bool(forKey: "overwrite")
        makeM3U = d.object(forKey: "makeM3U") as? Bool ?? true
        verify = d.bool(forKey: "verify")
        isoMode = ISOMode(rawValue: d.string(forKey: "isoMode") ?? "") ?? .automatic
        organizeBySystem = d.bool(forKey: "organizeBySystem")
        csoFormat = CSOFormat(rawValue: d.string(forKey: "csoFormat") ?? "") ?? .automatic
        retroArchPlaylists = d.bool(forKey: "retroArchPlaylists")
        retroArchFolder = d.string(forKey: "retroArchFolder").map { URL(fileURLWithPath: $0, isDirectory: true) }
        copyDestination = d.string(forKey: "copyDestination").map { URL(fileURLWithPath: $0, isDirectory: true) }
        systemFolderStyle = SystemFolderStyle(rawValue: d.string(forKey: "systemFolderStyle") ?? "") ?? .readable
        startFromFinder = d.object(forKey: "startFromFinder") as? Bool ?? true
        outputFormat = OutputFormat(rawValue: d.string(forKey: "outputFormat") ?? "") ?? .chd
        pbpFolders = d.bool(forKey: "pbpFolders")
        restoreQueue()
    }

    /// chdman is needed for everything; PSXPackager only for .pbp files (checked per job).
    var toolsReady: Bool { chdman != nil }
    var hasQueued: Bool { jobs.contains { $0.state == .queued } }

    // MARK: Tools

    /// CPU architecture of the running app slice, matching the bundled tool suffixes.
    nonisolated static let arch: String = {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }()

    /// Where the app's bundled tools are: its Resources folder, for the app and for the converterator command
    /// inside it (Contents/MacOS/converterator-cli), even when that's run through a symlink, as Homebrew
    /// installs it (Bundle.main is then the symlink's folder, not the app).
    nonisolated static let bundledToolFolders: [URL] = {
        var folders: [URL] = []
        if let res = Bundle.main.resourceURL { folders.append(res) }
        if let exe = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let macOS = exe.deletingLastPathComponent()
            if macOS.lastPathComponent == "MacOS", macOS.deletingLastPathComponent().lastPathComponent == "Contents" {
                let res = macOS.deletingLastPathComponent().appendingPathComponent("Resources")
                if !folders.contains(where: { $0.standardizedFileURL == res.standardizedFileURL }) { folders.append(res) }
            }
        }
        return folders
    }()

    nonisolated static func findTool(_ name: String) -> URL? {
        var candidates: [String] = []
        // The tests point this at the tools build.sh downloaded into vendor/.
        if let dirs = ProcessInfo.processInfo.environment["CONVERTERATOR_TOOLS_DIRS"] {
            candidates += dirs.split(separator: ":").map { "\($0)/\(name)" }
        }
        for res in bundledToolFolders {
            // Universal builds bundle one copy per architecture, e.g. psxpackager/psxpackager-x86_64.
            candidates.append(res.appendingPathComponent("psxpackager/\(name)-\(arch)").path)
            candidates.append(res.appendingPathComponent("psxpackager/\(name)").path)
            // chdman is bundled (universal) in its own folder with MAME's licenses: chdman/chdman.
            candidates.append(res.appendingPathComponent("\(name)/\(name)").path)
            candidates.append(res.appendingPathComponent(name).path)
        }
        candidates += ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)",
                       NSHomeDirectory() + "/bin/\(name)", NSHomeDirectory() + "/.local/bin/\(name)"]
        #if os(Linux)
        // Linux: wherever the PATH says (chdman comes with the mame-tools package, in /usr/bin), and next to this program.
        candidates += (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":").map { "\($0)/\(name)" }
        candidates += ["/usr/bin/\(name)", "/usr/games/\(name)",
                       URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent(name).path]
        #endif
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
    }

    nonisolated static let toolEnvironment: [String: String] = {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        // PSXPackager is a self-contained .NET app (the runtime is inside it); nothing to point it at.
        env["DOTNET_CLI_TELEMETRY_OPTOUT"] = "1"
        return env
    }()

    // MARK: Queue

    /// Inputs found when scanning folders. .pbp goes through PSXPackager first; the rest go straight to chdman.
    nonisolated static let inputExtensions: Set<String> = ["pbp", "cue", "gdi", "iso", "gcm", "wbfs", "ciso", "gcz", "wia",
                                                           "ccd", "mds", "cdi", "nrg", "toc"]
    /// .chd files are extracted back to BIN/CUE, GDI or ISO. Only when added one by one: a folder scan
    /// never picks them up, so re-adding a converted folder doesn't unpack every CHD in it.
    nonisolated static let extractExtensions: Set<String> = ["chd", "rvz"]

    func add(_ urls: [URL]) {
        let fm = FileManager.default
        var found: [URL] = []
        var droppedPatches: [URL] = []
        func consider(_ f: URL) {
            let ext = f.pathExtension.lowercased()
            if PatchFormat.of(f) != nil || Patcher.isPatchZip(f) {
                droppedPatches.append(f)
            } else if Converter.archiveExtensions.contains(ext) && Converter.isLaterPart(f) {
                // Part 2, 3… of a multi-part archive: the first part opens them all.
                if let first = Converter.firstPart(of: f) { found.append(first) }
                else { append("Skipped \(f.lastPathComponent): the archive's first part isn't next to it.") }
            } else if Converter.inputExtensions.contains(ext) || Converter.extractExtensions.contains(ext)
                || Converter.archiveExtensions.contains(ext) {
                found.append(f)
            } else if ext == "ecm" {
                // An ECM-compressed track goes through the .cue that lists it, if there is one.
                found.append(ECM.sheet(for: f) ?? f)
            } else if ext == "mdf" || ext == "img" {
                // An Alcohol .mdf or CloneCD .img goes through its .mds or .ccd (same name).
                let sheet = f.deletingPathExtension().appendingPathExtension(ext == "mdf" ? "mds" : "ccd")
                if fm.fileExists(atPath: sheet.path) { found.append(sheet) }
                else { append("Skipped \(f.lastPathComponent): no matching .\(sheet.pathExtension) file next to it.") }
            } else if ext == "bin" {
                // A dropped .bin means its .cue sheet (same name); folder scans pick up the .cue directly.
                let cue = f.deletingPathExtension().appendingPathExtension("cue")
                if fm.fileExists(atPath: cue.path) { found.append(cue) }
                else { append("Skipped \(f.lastPathComponent): no matching .cue file next to it.") }
            }
        }
        for url in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let e = fm.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                while let f = e?.nextObject() as? URL {
                    let ext = f.pathExtension.lowercased()
                    if outputFormat == .xiso {
                        // Only Xbox discs (and archives, which may hold one): not every ISO and CHD in the folder.
                        if ext == "iso" && XISO.gameOffset(f) != nil { found.append(f) }
                        else if Converter.archiveExtensions.contains(ext), !Converter.isLaterPart(f), archiveHasDiscImage(f) { found.append(f) }
                    } else if Converter.inputExtensions.contains(ext) || (ext == "chd" && outputFormat != .chd) {
                        found.append(f)   // (CHDs too when making PBPs: they're the games then)
                    } else if Converter.archiveExtensions.contains(ext), !Converter.isLaterPart(f), archiveHasDiscImage(f) {
                        found.append(f)   // only archives with a disc image inside, not zipped cartridge games
                    } else if ext == "ecm", ECM.sheet(for: f) == nil {
                        found.append(f)   // a lone Game.bin.ecm (with a .cue, the .cue is found instead)
                    }
                }
            } else {
                consider(url)
            }
        }
        let existing = Set(jobs.map { $0.url.standardizedFileURL })
        var seen = Set<URL>()
        let new = found.map { $0.standardizedFileURL }
            .filter { !existing.contains($0) && seen.insert($0).inserted }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        let newJobs = new.map { url -> Job in
            var job = Job(url: url)
            job.weight = max(totalSize(Converter.sourceFiles(for: url)), 1)
            // Flag a .cue/.gdi with missing tracks now, rather than partway through a batch.
            let missing = Converter.missingTracks(for: url)
            if !missing.isEmpty { job.state = .failed; job.detail = Converter.describeMissing(missing); job.timed = false }
            else if Converter.cueHasNoTracks(url) { job.state = .failed; job.detail = Converter.noTracksCue; job.timed = false }
            else if url.pathExtension.lowercased() == "pbp", Converter.pbpIsEncrypted(url) {
                job.state = .failed; job.detail = Converter.encryptedPBP; job.timed = false
            }
            // A patch next to it with the same name (Game.xdelta beside Game.cue) is used automatically.
            if !job.isCHD, let p = Patcher.findPatch(for: url) { job.patch = p }
            return job
        }
        jobs += newJobs
        // A patch dropped together with one game goes with that game.
        if !droppedPatches.isEmpty, newJobs.count == 1, let i = jobs.firstIndex(where: { $0.id == newJobs[0].id }) {
            // Several patches dropped with one game are applied in name order.
            let ordered = droppedPatches.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            jobs[i].patch = ordered[0]
            jobs[i].morePatches = Array(ordered.dropFirst())
        } else if !droppedPatches.isEmpty {
            // Otherwise they join the patches box, and each goes to the game it was made for.
            addPatches(droppedPatches)
        }
        // Patches added earlier find their games among the new ones.
        if !addedPatches.isEmpty {
            matchAddedPatches(to: newJobs.filter { $0.patch == nil && !$0.isExtraction && $0.state == .queued }.map { ($0.id, $0.url) })
        }
        // Games still without a patch: look in the patches folder, if one is set up.
        PatchLibrary.shared.lookUp(newJobs.filter { $0.patch == nil && !$0.isCHD && $0.state == .queued }.map { ($0.id, $0.url) })
        // Files added mid-run join the current batch.
        if isRunning || isPaused { batchIDs += newJobs.filter { $0.state == .queued }.map(\.id) }
        if found.isEmpty && droppedPatches.isEmpty && !urls.isEmpty { append("No disc images (.cue, .gdi, .iso, .pbp, .ecm, .ccd, .mds, .cdi, .nrg, .toc), .chd files or archives found in what was added.") }
    }

    /// Sets or clears the patch for a file in the list (not while it's converting).
    func setPatch(_ patch: URL?, member: String? = nil, for id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].state != .working else { return }
        jobs[i].patch = patch
        jobs[i].patchMember = patch == nil ? nil : member
        jobs[i].patchFromFolder = false
        jobs[i].morePatches = []
        // Patching a finished or failed file means doing it again.
        if jobs[i].state != .queued { jobs[i].state = .queued; jobs[i].detail = "Waiting"; jobs[i].progress = nil; jobs[i].fraction = 0 }
        savedSignature = ""; saveQueueIfChanged()
    }

    /// Adds a patch to apply after the ones a file already has.
    func addPatch(_ patch: URL, for id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].state != .working else { return }
        guard jobs[i].patch != nil else { setPatch(patch, for: id); return }
        jobs[i].morePatches.append(patch)
        jobs[i].patchFromFolder = false   // chosen now, so it must fit
        if jobs[i].state != .queued { jobs[i].state = .queued; jobs[i].detail = "Waiting"; jobs[i].progress = nil; jobs[i].fraction = 0 }
        savedSignature = ""; saveQueueIfChanged()
    }

    // MARK: Patches box

    /// Patches added in the main window's patches box (or dropped without a game). Each goes to the waiting
    /// game it was made for, found the way the patches folder finds them (BPS and PPF by checksum, xdelta
    /// and IPS by name), including games added later. One patch and one game: it goes to that game.
    @Published private(set) var addedPatches: [URL] = []
    /// Matches still running (patches and games can be added while one is), shown as "looking".
    @Published private var matchesRunning = 0
    var matchingPatches: Bool { matchesRunning > 0 }

    func addPatches(_ urls: [URL]) {
        let fm = FileManager.default
        var found: [URL] = []
        func consider(_ f: URL) { if PatchFormat.of(f) != nil || Patcher.isPatchZip(f) { found.append(f.standardizedFileURL) } }
        for u in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                let e = fm.enumerator(at: u, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                while let f = e?.nextObject() as? URL { consider(f) }
            } else { consider(u) }
        }
        var seen = Set(addedPatches)
        let new = found.filter { seen.insert($0).inserted }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard !new.isEmpty else {
            if found.isEmpty { append("No IPS, BPS, PPF or xdelta patches (or zips of them) in what was added.") }
            return
        }
        addedPatches += new
        append("Added \(new.count == 1 ? new[0].lastPathComponent : "\(new.count) patches"): each goes to the game it was made for.")
        matchAddedPatches(to: jobs.filter { $0.state == .queued && !$0.isExtraction && ($0.patch == nil || $0.patchFromFolder) }
            .map { ($0.id, $0.url) })
    }

    /// Takes a patch out of the box, and off any waiting game it was given to.
    func removeAddedPatch(_ patch: URL) {
        addedPatches.removeAll { $0 == patch }
        for j in jobs where j.state == .queued && j.patch == patch { setPatch(nil, for: j.id) }
    }

    func clearAddedPatches() { for p in addedPatches { removeAddedPatch(p) } }

    /// The waiting games each added patch went to.
    func gamesPatched(by patch: URL) -> [Job] { jobs.filter { $0.patch == patch || $0.morePatches.contains(patch) } }

    /// Finds, in the background, which added patch each of these games needs, and gives it to them.
    func matchAddedPatches(to games: [(UUID, URL)]) {
        let patches = addedPatches
        guard !patches.isEmpty else { return }
        guard !games.isEmpty else { pairLonePatch(); return }
        matchesRunning += 1
        let prefer = PatchLibrary.preferredLanguage
        Task.detached {
            let entries = PatchLibrary.index(files: patches)
            var found: [(UUID, PatchLibrary.Entry)] = []
            for (id, game) in games {
                if let e = PatchLibrary.match(game: game, entries: entries, prefer: prefer) { found.append((id, e)) }
            }
            let results = found
            await MainActor.run {
                for (id, e) in results {
                    // A patch you added wins over one the patches folder found.
                    guard let j = self.jobs.first(where: { $0.id == id }), j.state == .queued,
                          j.patch == nil || j.patchFromFolder else { continue }
                    self.setPatch(e.url, member: e.member, for: id)
                    self.append("Patch for \(j.url.lastPathComponent): \(e.member.map { "\(e.url.lastPathComponent) → \($0)" } ?? e.url.lastPathComponent)")
                }
                self.pairLonePatch()
                self.matchesRunning -= 1
            }
        }
    }

    /// One patch left over and one game without a patch: they go together.
    private func pairLonePatch() {
        let unused = addedPatches.filter { gamesPatched(by: $0).isEmpty }
        let games = jobs.filter { !$0.isExtraction }
        if unused.count == 1, games.count == 1, games[0].state == .queued, games[0].patch == nil {
            setPatch(unused[0], for: games[0].id)
            append("Patch for \(games[0].url.lastPathComponent): \(unused[0].lastPathComponent) (the only game in the list)")
        }
    }

    /// A patch the patches folder found for a waiting game that has none yet.
    func setFolderPatch(_ patch: URL, member: String?, for id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].state == .queued, jobs[i].patch == nil else { return }
        jobs[i].patch = patch
        jobs[i].patchMember = member
        jobs[i].patchFromFolder = true
        append("Found a patch for \(jobs[i].url.lastPathComponent) in your patches folder: \(member.map { "\(patch.lastPathComponent) → \($0)" } ?? patch.lastPathComponent)")
    }

    func clearFinished() { jobs.removeAll { $0.state == .done || $0.state == .failed } }
    func clearAll() { if !isRunning { jobs.removeAll() } }
    func remove(_ id: UUID) {
        if let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].state != .working { jobs.remove(at: i) }
    }
    /// Adds a game newly converted (not extracted, and not one whose output was already there) to the running total.
    private func recordStats(_ j: Job) {
        guard j.state == .done, !j.isExtraction, j.bytesIn > 0, j.bytesOut > 0, !j.detail.contains("already existed") else { return }
        LifetimeStats.record(bytesIn: j.bytesIn, bytesOut: j.bytesOut)
    }

    /// Puts one failed file back in the list to try again.
    func retry(_ id: UUID) {
        guard let i = jobs.firstIndex(where: { $0.id == id }), jobs[i].state == .failed else { return }
        jobs[i].state = .queued; jobs[i].detail = "Waiting"; jobs[i].progress = nil; jobs[i].fraction = 0
        jobs[i].bytesIn = 0; jobs[i].bytesOut = 0; jobs[i].outputs = []
    }

    func retryFailed() {
        for i in jobs.indices where jobs[i].state == .failed {
            jobs[i].state = .queued; jobs[i].detail = "Waiting"; jobs[i].progress = nil; jobs[i].fraction = 0
            jobs[i].bytesIn = 0; jobs[i].bytesOut = 0; jobs[i].outputs = []
        }
    }

    // MARK: Saved queue

    /// What's kept of a job between launches.
    struct SavedJob: Codable {
        let path: String
        let state: String
        let detail: String
        let weight: Double
        let bytesIn: Double
        let bytesOut: Double
        let outputs: [String]
        var patch: String? = nil
        var patchMember: String? = nil
        var patchFromFolder: Bool? = nil
        var morePatches: [String]? = nil
    }

    nonisolated static var queueFile: URL { AppPaths.dataDir.appendingPathComponent("queue.json") }
    /// Off for the command-line tool: it neither picks up the app's saved list nor replaces it.
    nonisolated(unsafe) static var keepsQueue = true
    private var savedSignature = ""

    /// Saves the list whenever a file is added, removed, or changes state (not on every progress tick).
    private func saveQueueIfChanged() {
        guard Converter.keepsQueue else { return }
        let signature = jobs.map { "\($0.id)\($0.state)\($0.patch?.path ?? "")\($0.morePatches.count)" }.joined(separator: ",")
        guard signature != savedSignature else { return }
        savedSignature = signature
        let saved = jobs.map { j in
            SavedJob(path: j.url.path, state: "\(j.state)", detail: j.detail, weight: j.weight,
                     bytesIn: j.bytesIn, bytesOut: j.bytesOut, outputs: j.outputs.map(\.path), patch: j.patch?.path,
                     patchMember: j.patchMember, patchFromFolder: j.patchFromFolder, morePatches: j.morePatches.map(\.path))
        }
        try? FileManager.default.createDirectory(at: AppPaths.dataDir, withIntermediateDirectories: true)
        try? JSONEncoder().encode(saved).write(to: Converter.queueFile, options: .atomic)
    }

    /// Jobs from a saved list. One that was converting when the app quit (or crashed) is waiting again.
    nonisolated static func loadQueue(from file: URL) -> [Job] {
        guard let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode([SavedJob].self, from: data) else { return [] }
        return saved.map { s in
            var j = Job(url: URL(fileURLWithPath: s.path))
            switch s.state {
            case "done": j.state = .done; j.detail = s.detail
            case "failed": j.state = .failed; j.detail = s.detail
            default: j.state = .queued; j.detail = s.state == "working" ? "Waiting (interrupted last time)" : "Waiting"
            }
            j.weight = s.weight; j.bytesIn = s.bytesIn; j.bytesOut = s.bytesOut
            j.outputs = s.outputs.map { URL(fileURLWithPath: $0) }
            j.patch = s.patch.map { URL(fileURLWithPath: $0) }
            j.patchMember = s.patchMember
            j.patchFromFolder = s.patchFromFolder ?? false
            j.morePatches = (s.morePatches ?? []).map { URL(fileURLWithPath: $0) }
            j.timed = j.state == .queued
            return j
        }
    }

    private func restoreQueue() {
        guard Converter.keepsQueue else { return }
        let restored = Converter.loadQueue(from: Converter.queueFile)
        guard !restored.isEmpty else { return }
        jobs = restored
        restoredCount = restored.filter { $0.state == .queued }.count
    }

    // MARK: Batch progress

    /// The jobs in the current (or most recent) Convert run.
    @Published private(set) var batchIDs: [UUID] = []

    var batchJobs: [Job] {
        let ids = Set(batchIDs)
        return jobs.filter { ids.contains($0.id) }
    }
    /// How far through a job is, 0…1.
    private static func done(_ j: Job) -> Double {
        switch j.state {
        case .done, .failed: return 1
        case .working: return min(max(j.fraction, 0), 1)
        case .queued: return 0
        }
    }
    /// Batch progress weighted by file size, so a 700 MB disc counts more than a 50 MB one.
    var batchProgress: Double {
        let b = batchJobs
        let total = b.reduce(0.0) { $0 + $1.weight }
        guard total > 0 else { return 0 }
        return b.reduce(0.0) { $0 + $1.weight * Converter.done($1) } / total
    }

    @Published private(set) var batchStart: Date?
    @Published private(set) var batchEnd: Date?

    /// Seconds left in the batch, from the average speed so far. Nil until there's enough to go on.
    func batchTimeRemaining(now: Date = Date()) -> TimeInterval? {
        guard isRunning, let start = batchStart else { return nil }
        let b = batchJobs
        let worked = b.filter(\.timed).reduce(0.0) { $0 + $1.weight * Converter.done($1) }
        let left = b.reduce(0.0) { $0 + $1.weight * (1 - Converter.done($1)) }
        return Converter.estimateRemaining(elapsed: now.timeIntervalSince(start), worked: worked, left: left)
    }

    /// Remaining time = bytes left ÷ (bytes processed ÷ time so far). Waits for 10 s and some progress.
    nonisolated static func estimateRemaining(elapsed: TimeInterval, worked: Double, left: Double) -> TimeInterval? {
        guard elapsed >= 10, worked > 0 else { return nil }
        if left <= 0 { return 0 }
        return left / (worked / elapsed)
    }

    /// "About 12 minutes left", "About 1 hour, 5 minutes left", "Less than a minute left".
    nonisolated static func describeRemaining(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "Less than a minute left" }
        return "About \(describeDuration(seconds)) left"
    }

    nonisolated static func describeDuration(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "\(max(Int(seconds.rounded()), 1)) second\(Int(seconds.rounded()) == 1 ? "" : "s")" }
        // Round to the nearest minute so the estimate doesn't flicker every second.
        let rounded = (seconds / 60).rounded() * 60
        #if os(Linux)
        // (Linux's Foundation has no DateComponentsFormatter: the same words, in English)
        let minutes = Int(rounded) / 60, h = minutes / 60, m = minutes % 60
        func unit(_ n: Int, _ s: String) -> String { "\(n) \(s)\(n == 1 ? "" : "s")" }
        return h == 0 ? unit(m, "minute") : m == 0 ? unit(h, "hour") : unit(h, "hour") + ", " + unit(m, "minute")
        #else
        let f = DateComponentsFormatter()
        f.unitsStyle = .full
        f.allowedUnits = rounded >= 3600 ? [.hour, .minute] : [.minute]
        f.maximumUnitCount = 2
        return f.string(from: rounded) ?? ""
        #endif
    }
    var batchDoneCount: Int { batchJobs.filter { $0.state == .done }.count }
    var batchFailedCount: Int { batchJobs.filter { $0.state == .failed }.count }
    var batchQueuedCount: Int { batchJobs.filter { $0.state == .queued }.count }

    /// "Saved 2.1 GB (48%)" across the CHDs this batch wrote, or nil if it saved nothing.
    var batchSavedText: String? {
        let b = batchJobs.filter { $0.bytesOut > 0 && !$0.isExtraction }
        let input = b.reduce(0.0) { $0 + $1.bytesIn }, output = b.reduce(0.0) { $0 + $1.bytesOut }
        guard input > output else { return nil }
        return "Saved \(formatBytes(input - output)) (\(Int(((input - output) / input * 100).rounded()))%)"
    }

    /// "4 converted, 1 failed, 2 not started".
    var batchCountsText: String {
        var parts = ["\(batchDoneCount) converted"]
        if batchFailedCount > 0 { parts.append("\(batchFailedCount) failed") }
        if batchQueuedCount > 0 { parts.append("\(batchQueuedCount) not started") }
        return parts.joined(separator: ", ")
    }

    func append(_ s: String) {
        Hooks.log(s)
        log += s + "\n"
        if log.count > 200_000 { log = String(log.suffix(150_000)) }
    }

    func cancel() {
        if isPaused {
            // Ending a paused batch: nothing is running, so just close it off.
            isPaused = false; pausedAt = nil; batchEnd = Date()
            append("— Cancelled —")
            return
        }
        cancelRequested = true
        currentProcess?.stop()
    }

    /// Pauses the batch after the current file, or right away (`now`), in which case the current file
    /// is stopped, its unfinished CHD deleted, and it goes back in the list to be done again on Resume.
    func pause(now: Bool = false) {
        guard isRunning else { return }
        pauseRequested = true
        if now { pauseNow = true; cancelRequested = true; currentProcess?.stop() }
    }

    // MARK: Conversion

    /// Converts everything waiting in the list, or carries on with a paused batch.
    func start() {
        if isPaused { resume(); return }
        guard !isRunning, toolsReady else { return }
        batchIDs = jobs.filter { $0.state == .queued }.map(\.id)
        batchStart = Date()
        batchEnd = nil
        runQueue()
    }

    private func resume() {
        guard isPaused, toolsReady else { return }
        // Leave the paused time out of the time-remaining estimate.
        if let p = pausedAt, let s = batchStart { batchStart = s.addingTimeInterval(Date().timeIntervalSince(p)) }
        isPaused = false
        pausedAt = nil
        append("— Resumed —")
        runQueue()
    }

    private func runQueue() {
        isRunning = true
        cancelRequested = false
        pauseRequested = false
        pauseNow = false
        // Stop the Mac from idle-sleeping mid-batch. The display can still sleep; closing a laptop lid still sleeps.
        #if os(macOS)
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled], reason: "Converting disc images")
        #endif
        Hooks.batchStarting()
        Task {
            var last: UUID?
            while !cancelRequested && !pauseRequested, let i = jobs.firstIndex(where: { $0.state == .queued }) {
                last = jobs[i].id
                if outputFormat == .pbp { await makePBP(index: i) }
                else if outputFormat == .cso { await makeCSO(index: i) }
                else if outputFormat == .xiso { await makeXISO(index: i) }
                else if jobs[i].isExtraction { await extract(index: i) } else { await convert(index: i) }
                if let id = last, let j = jobs.first(where: { $0.id == id }) { recordStats(j) }
            }
            if pauseNow, let last {
                // Paused mid-file: put it back to be done again from the start.
                update(last) { $0.state = .queued; $0.detail = "Waiting"; $0.progress = nil; $0.fraction = 0; $0.timed = true }
                append("  put back in the list for when you resume")
            }
            if pauseRequested && hasQueued {
                stopRunning()
                isPaused = true
                pausedAt = Date()
                cancelRequested = false
                append("— Paused —")
                return
            }
            batchEnd = Date()
            await writePlaylists()
            append(cancelRequested ? "— Cancelled —" : "— All done —")
            if !cancelRequested {
                Hooks.batchFinished(batchCountsText, batchSavedText, batchFailedCount > 0)
            }
            // Only now is the batch over: its .m3u playlists are written, put in RetroArch and copied to the device.
            // Whatever waits for it (the converterator command, which then exits) gets all of that.
            stopRunning()
        }
    }

    private func stopRunning() {
        isRunning = false
        #if os(macOS)
        if let a = activity { ProcessInfo.processInfo.endActivity(a); activity = nil }
        #endif
    }

    /// After a batch: an .m3u for each multi-disc game that now has 2+ CHDs in a folder
    /// ("Game (Disc 1).chd", "Game (Disc 2).chd" → "Game.m3u"), when "Make .m3u playlist" is on.
    /// Then RetroArch lists the game once, through its .m3u, and the .m3u goes to the device with the discs.
    private func writePlaylists() async {
        guard makeM3U else { return }
        let made = Set(batchJobs.flatMap(\.outputs).map(\.standardizedFileURL))
        let dirs = Set(made.map { $0.deletingLastPathComponent() })
        var written: [URL] = []
        for dir in dirs {
            for m3u in Playlist.make(in: dir, only: made) { append("wrote \(m3u.lastPathComponent)"); written.append(m3u) }
        }
        for m3u in written {
            let discs = ((try? String(contentsOf: m3u, encoding: .utf8)) ?? "").components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
                .map { m3u.deletingLastPathComponent().appendingPathComponent($0).standardizedFileURL }
            if retroArchPlaylists, let system = discs.lazy.compactMap({ self.outputSystems[$0] }).first {
                do {
                    try RetroArch.add([RetroArch.Entry(path: m3u, label: m3u.deletingPathExtension().lastPathComponent)],
                                      system: system, folder: retroArchPlaylistFolder, replacing: discs)
                    append("  \(m3u.lastPathComponent) put in RetroArch's “\(system.retroArch)” playlist in place of its discs")
                } catch { append("  couldn't update the RetroArch playlist: \(error.localizedDescription)") }
            }
            if copyDestination != nil, let note = await copyToDevice([m3u], id: nil) { append("  \(m3u.lastPathComponent): \(note)") }
        }
    }

    /// The console each CHD/RVZ made in this session is for (for its .m3u's RetroArch playlist).
    private static var outputSystemsStore: [URL: GameSystem] = [:]
    var outputSystems: [URL: GameSystem] {
        get { Converter.outputSystemsStore }
        set { Converter.outputSystemsStore = newValue }
    }

    func update(_ id: UUID, _ change: (inout Job) -> Void) {
        if let i = jobs.firstIndex(where: { $0.id == id }) { change(&jobs[i]) }
    }

    /// What compressGame produced for one game (one .pbp/.cue/.gdi/.iso).
    private struct GameResult {
        var made: [URL] = []
        var playlist: URL?               // the .m3u written for a multi-disc game
        var extras: [URL] = []           // files kept with the CHD, like a LibCrypt .sbi
        var system: GameSystem?          // which console it's for, when known
        var skipped = 0                 // CHDs that already existed and weren't rewritten
        var bytesIn = 0.0, bytesOut = 0.0
        var redump: [RedumpResult] = []  // one per game checked against Redump
        var patchedWith: String?         // the patch file applied, if any
    }

    private func convert(index: Int) async {
        let job = jobs[index]
        let id = job.id
        let fm = FileManager.default
        let src = job.url
        let outDir = outputDir ?? src.deletingLastPathComponent()
        let isArchive = Converter.archiveExtensions.contains(src.pathExtension.lowercased())

        func fail(_ msg: String) {
            update(id) { $0.state = .failed; $0.detail = msg; $0.progress = nil; $0.timed = false }
            append("✗ \(src.lastPathComponent): \(msg)")
        }

        update(id) { $0.state = .working; $0.detail = "Starting…"; $0.progress = nil; $0.fraction = 0; $0.timed = true }
        append("▶ \(src.lastPathComponent)")
        guard fm.fileExists(atPath: src.path) else {
            return fail("Can't find the file. If it's on an external drive, connect it, then use Clear → Retry Failed.")
        }
        do { try fm.createDirectory(at: outDir, withIntermediateDirectories: true) }
        catch { return fail("Can't create folder: \(error.localizedDescription)") }
        // Room for the CHD, and for temporary files (unpacked PBPs and archives). Skipped when the CHD is
        // already there and won't be rewritten.
        let patch = job.patch
        if let patch, !fm.fileExists(atPath: patch.path) { return fail("Can't find the patch \(patch.lastPathComponent)") }
        let outName = job.patchedName
            ?? src.deletingPathExtension().lastPathComponent
        let alreadyThere = !overwrite && Converter.inputExtensions.contains(src.pathExtension.lowercased())
            && src.pathExtension.lowercased() != "pbp"
            && fm.fileExists(atPath: outDir.appendingPathComponent(outName + (Converter.isNintendoDisc(src) ? ".rvz" : ".chd")).path)
        var hereNeeds: Double?   // room this Mac needs besides the game, when it's converted (for a network drive)
        var fatRisk = false      // whether it may come out too big for the FAT32 card it's saved to
        if !alreadyThere {
            let need = Converter.spaceNeeded(for: src, patched: patch != nil)
            // A patched game also needs a temporary patched copy of the track it changes.
            let temp = need.temp + (patch == nil ? 0 : need.output)
            if let p = DiskSpace.problem(needs: need.output, at: outDir) { return fail(p) }
            if let p = DiskSpace.problem(needs: temp, at: fm.temporaryDirectory) { return fail(p + " for temporary files") }
            // A game that may come out over 4.29 GB is made on this Mac first when it's saved to a FAT32 card,
            // and goes there only if it fits.
            fatRisk = need.output >= DiskSpace.fatLimit && DiskSpace.isFAT(outDir)
            hereNeeds = temp + (DiskSpace.isNetwork(outDir) || fatRisk ? need.output : 0)
        }

        // A game on a network drive is copied to this Mac and converted here, and its CHD made here and copied
        // back once it's checked (see NetworkDrives.swift).
        let here = fm.temporaryDirectory.appendingPathComponent("converterator-here-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: here) }
        var readFrom = src
        var stage: URL?
        if let hereNeeds {
            switch await copyHere(src, into: here.appendingPathComponent("game", isDirectory: true), extra: hereNeeds, id: id) {
            case .success(let copy): if let copy { readFrom = copy }
            case .failure(let e): return fail(e.message)
            }
            if cancelRequested { return fail("Cancelled") }
            if DiskSpace.isNetwork(outDir) || fatRisk {
                if DiskSpace.problem(needs: hereNeeds, at: fm.temporaryDirectory) == nil {
                    stage = here.appendingPathComponent("made", isDirectory: true)
                    try? fm.createDirectory(at: stage!, withIntermediateDirectories: true)
                } else {
                    append("  no room on this Mac to make the CHD here first, so it's written straight to \(DiskSpace.volumeName(outDir))")
                }
            }
        }
        // (Copying it here counts as the first 15% of the job.)
        let lead = readFrom == src ? 0.0 : 0.15
        func at(_ f: Double) -> Double { lead + (1 - lead) * f }
        if lead > 0 { update(id) { $0.fraction = lead } }

        // The games to compress: the file itself, or every disc image inside a .zip/.7z.
        var games = [readFrom]
        var span = (start: lead, end: 1.0)
        let unpacked = fm.temporaryDirectory.appendingPathComponent("converterator-\(UUID().uuidString)", isDirectory: true)
        let isCHDSource = ["chd", "rvz"].contains(src.pathExtension.lowercased())   // only reaches here with a patch
        defer { if isArchive || isCHDSource { try? fm.removeItem(at: unpacked) } }
        if isCHDSource {
            update(id) { $0.detail = "Unpacking the CHD to patch it…" }
            if src.pathExtension.lowercased() == "rvz" {
                let iso = unpacked.appendingPathComponent(src.deletingPathExtension().lastPathComponent + ".iso")
                try? fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
                if let err = await dolphinConvert(readFrom, to: iso, rvz: false) { return fail(err) }
                games = [iso]
            } else {
                switch await Converter.unpackCHD(readFrom, into: unpacked, chdman: chdman!) {
                case .success(let disc): games = [disc]
                case .failure(let e): return fail(e.message)
                }
            }
            if cancelRequested { return fail("Cancelled") }
            span = (at(0.25), 1.0)   // unpacking counts as the first quarter
            update(id) { $0.fraction = at(0.25) }
        } else if isArchive {
            update(id) { $0.detail = "Unpacking \(src.pathExtension.lowercased())…" }
            if let err = await unpackArchive(readFrom, to: unpacked) { return fail(err) }
            if cancelRequested { return fail("Cancelled") }
            games = Converter.gamesInFolder(unpacked)
            guard !games.isEmpty else { return fail("No .pbp, .cue, .gdi or .iso inside the archive") }
            append("  found \(games.map(\.lastPathComponent).joined(separator: ", "))")
            span = (at(0.1), 1.0)   // unpacking counts as the first 10%
            update(id) { $0.fraction = at(0.1) }
        }

        // (The files each game is read from, for its .sbi or CloneCD .sub, before ECM or CloneCD/Alcohol rewriting.)
        let originals = games
        // ECM-compressed tracks are expanded to their original .bin first (into a temporary folder).
        let expanded = fm.temporaryDirectory.appendingPathComponent("converterator-ecm-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: expanded) }
        var usedECM = false
        for (i, g) in games.enumerated() where Converter.needsECM(g) {
            switch await expandECM(g, into: expanded.appendingPathComponent("\(i)"), id: id) {
            case .success(let disc): games[i] = disc; usedECM = true
            case .failure(let e): return fail(e.message)
            }
            if cancelRequested { return fail("Cancelled") }
        }

        // CloneCD, Alcohol and DiscJuggler images are rewritten as BIN/CUE first (into a temporary folder).
        let rewritten = fm.temporaryDirectory.appendingPathComponent("converterator-image-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: rewritten) }
        for (i, g) in games.enumerated() where DiscImages.rewritten.contains(g.pathExtension.lowercased()) {
            let label = "Reading \(g.lastPathComponent)"
            update(id) { $0.detail = label + "…"; $0.progress = 0 }
            let name = Converter.gameName(g), dir = rewritten.appendingPathComponent("\(i)")
            let stop = StopFlag()
            let result: Result<URL, DiscImages.Failure> = await Task.detached {
                do {
                    return .success(try DiscImages.rewrite(g, name: name, into: dir, progress: { p in
                        Task { @MainActor in
                            if self.cancelRequested { stop.set() }
                            self.update(id) { $0.progress = p; $0.detail = "\(label) — \(Int(p * 100))%" }
                        }
                    }, cancelled: { stop.isSet }))
                } catch let e as DiscImages.Failure { return .failure(e) } catch { return .failure(.init(message: error.localizedDescription)) }
            }.value
            if cancelRequested { return fail("Cancelled") }
            switch result {
            case .success(let disc):
                games[i] = disc; usedECM = true
                append("  read \(g.lastPathComponent) as \(disc.pathExtension.uppercased() == "ISO" ? "an ISO" : "BIN/CUE")")
            case .failure(let e): return fail(e.message)
            }
        }

        var total = GameResult()
        var perGame: [(made: [URL], playlist: URL?, system: GameSystem?)] = []
        var extras: [URL] = []
        for (i, game) in games.enumerated() {
            let w = (span.end - span.start) / Double(games.count)
            let start = span.start + w * Double(i)
            guard let r = await compressGame(game, original: originals[i], id: id, outDir: outDir, stage: stage, span: (start, start + w), patch: patch,
                                             patchMember: job.patchMember, patchFromFolder: job.patchFromFolder,
                                             morePatches: job.morePatches,
                                             fail: { fail(games.count > 1 ? "\(game.lastPathComponent): \($0)" : $0) })
            else { return }
            total.made += r.made; total.skipped += r.skipped
            total.bytesIn += r.bytesIn; total.bytesOut += r.bytesOut
            total.redump += r.redump
            total.patchedWith = total.patchedWith ?? r.patchedWith
            perGame.append((r.made, r.playlist, r.system))
            extras += r.extras
            if let system = r.system { for f in r.made { outputSystems[f.standardizedFileURL] = system } }
        }
        // For an archive, "saved" compares the CHDs with the archive itself, which is what you had on disk.
        // (Likewise a patched CHD is compared with the CHD it came from.)
        // (And an ECM-compressed game with the .ecm files.)
        if (isArchive || isCHDSource || usedECM) && total.bytesOut > 0 { total.bytesIn = totalSize(Converter.sourceFiles(for: src)) }

        let made = total.made
        var summary = made.count == 1 ? made[0].lastPathComponent : "\(made.count) CHDs"
        if total.skipped == made.count {
            summary += " · already existed"
        } else {
            summary += " · " + Converter.describeSaving(input: total.bytesIn, output: total.bytesOut)
        }
        if let used = total.patchedWith { summary += " · patched with \(used)" }
        else if patch != nil { summary += " · the patch didn't fit, so it's unpatched" }
        if verify { summary += " · verified" }
        let unmatched = total.redump.first { !$0.isMatch }
        if !total.redump.isEmpty { summary += " · " + (unmatched?.short ?? "✓ Redump") }

        // Optional: RetroArch playlists, and a copy on a device.
        for g in perGame { addToRetroArch(made: g.made, playlist: g.playlist, system: g.system) }
        if !extras.isEmpty { summary += " · with its .sbi" }
        if let note = await copyToDevice(made + perGame.compactMap(\.playlist) + extras, id: id) { summary += " · " + note }

        // Optional: move the originals to the Trash, only when every CHD was freshly and fully written.
        if trashSources {
            let outputsOK = made.allSatisfy { totalSize([$0]) > 0 }
            if total.patchedWith != nil || patch != nil {
                append("  Kept source files: a patched game always keeps its originals.")
            } else if total.skipped > 0 {
                append("  Kept source files: a CHD already existed and wasn't rewritten.")
            } else if !outputsOK {
                append("  Kept source files: a CHD looks empty or missing.")
            } else if unmatched != nil && RedumpDB.shared.keepUnmatched {
                append("  Kept source files: the dump doesn't match Redump (change this in Settings).")
                summary += " · originals kept"
            } else {
                var trashed = 0
                // An archive goes to the Trash as a whole (every part of it); its unpacked copy is temporary anyway.
                for f in Converter.sourceFiles(for: src) + Converter.companionFiles(for: src) {
                    do { try Platform.trash(f); trashed += 1 }
                    catch { append("  couldn't move \(f.lastPathComponent) to Trash: \(error.localizedDescription)") }
                }
                append("  moved \(trashed) source file\(trashed == 1 ? "" : "s") to Trash")
                summary += " · originals moved to Trash"
            }
        }

        // Remember which CHDs came from this file, so Clean Up Originals finds them even when renamed.
        // Not for a patched game: its CHD isn't a copy of the original, so the original must never look
        // "converted" and be offered for the Trash.
        if total.patchedWith == nil { ConversionLog.record(source: src, chds: made) }
        update(id) { $0.outputs = made }

        // If every CHD already existed (and wasn't verified), this job took no real time:
        // keep it out of the speed estimate.
        let didWork = made.count > 0 && (made.count != total.skipped || verify || isArchive || usedECM)
        update(id) {
            $0.state = .done; $0.detail = summary; $0.progress = nil; $0.timed = didWork
            $0.bytesIn = total.bytesIn; $0.bytesOut = total.bytesOut
        }
        append("✓ \(summary)")
    }

    /// Compresses one game (.pbp, .cue, .gdi or .iso) to one CHD per disc, plus an .m3u for
    /// multi-disc games. Progress goes into `span` of the job's 0…1. Returns nil after calling `fail`.
    private func compressGame(_ src: URL, original: URL? = nil, id: UUID, outDir: URL, stage: URL? = nil, span: (Double, Double), patch: URL? = nil,
                              patchMember: String? = nil, patchFromFolder: Bool = false, morePatches: [URL] = [],
                              fail: (String) -> Void) async -> GameResult? {
        let fm = FileManager.default
        let base = src.deletingPathExtension().lastPathComponent
        let isPBP = src.pathExtension.lowercased() == "pbp"
        let tmp = fm.temporaryDirectory.appendingPathComponent("pbp2chd-\(UUID().uuidString)", isDirectory: true)
        defer { if isPBP { try? fm.removeItem(at: tmp) } }

        // Catch a .cue/.gdi whose track files are missing before chdman gets halfway.
        let missing = Converter.missingTracks(for: src)
        if !missing.isEmpty { fail(Converter.describeMissing(missing)); return nil }
        if Converter.cueHasNoTracks(src) { fail(Converter.noTracksCue); return nil }
        // And an encrypted PBP before PSXPackager says only "Invalid TOC!" (a PBP from an archive gets here unchecked).
        if isPBP, Converter.pbpIsEncrypted(src) { fail(Converter.encryptedPBP); return nil }

        // Optional: compare the track files with Redump's list of known good dumps. PBPs are a
        // repackaged format, so their contents never match Redump and aren't checked.
        var redump: RedumpResult?
        // WBFS, CISO, GCZ and WIA hold a GameCube/Wii disc in another form: dolphin-tool works out the disc's SHA-1.
        if !isPBP, RedumpDB.shared.active, ["wbfs", "ciso", "gcz", "wia"].contains(src.pathExtension.lowercased()),
           let dolphin = Converter.findTool("dolphin-tool") {
            update(id) { $0.detail = "Checking against Redump…"; $0.progress = nil }
            if let sha = await Converter.discSHA1(src, dolphin: dolphin) {
                let r = RedumpResult.lookup(sha1: sha, index: RedumpDB.shared.index)
                append("  \(r.long)")
                redump = r
            }
            if cancelRequested { fail("Cancelled"); return nil }
        } else if !isPBP, RedumpDB.shared.active, !["wbfs", "ciso", "gcz", "wia"].contains(src.pathExtension.lowercased()),
                  !DiscImages.direct.contains(src.pathExtension.lowercased()) {   // (chdman reads Nero and cdrdao images itself)
            let index = RedumpDB.shared.index
            let single = ["iso", "gcm"].contains(src.pathExtension.lowercased())
            let tracks = single ? [src] : Array(Converter.sourceFiles(for: src).dropFirst())
            update(id) { $0.detail = "Checking against Redump…"; $0.progress = 0 }
            let r = await Task.detached {
                RedumpResult.check(tracks: tracks, index: index) { p in
                    Task { @MainActor in
                        self.update(id) { $0.progress = p; $0.detail = "Checking against Redump — \(Int(p * 100))%" }
                    }
                }
            }.value
            if cancelRequested { fail("Cancelled"); return nil }
            append("  \(r.long)")
            redump = r
        }
        // Optional: name the CHD after the Redump game it matches, e.g. "Armored Core (USA).chd".
        // (A patched game is named for what it is once the patch is applied, below.)
        var chdBase = base
        if patch == nil, case .match(let game) = redump, RedumpDB.shared.renameToRedump {
            let named = Converter.safeFileName(game)
            if named != base { append("  naming it after Redump: \(named).chd"); chdBase = named }
        }

        // Which console it's for (from the Redump match, or the disc itself), and optionally a folder for it.
        let system = self.system(of: src, redump: redump)
        var outDir = outDir
        if organizeBySystem {
            if let system {
                outDir = outDir.appendingPathComponent(systemFolderName(system), isDirectory: true)
                do { try fm.createDirectory(at: outDir, withIntermediateDirectories: true) }
                catch { fail("Can't create the \(outDir.lastPathComponent) folder: \(error.localizedDescription)"); return nil }
                append("  \(system.folder) game: saving it in \(outDir.lastPathComponent)/")
            } else {
                append("  couldn't tell which system this is for, so it's saved without a system folder")
            }
        }

        // PBP extraction counts as the first 20% of the game, compression the rest.
        let compressStart = isPBP ? 0.2 : 0.0
        func overall(_ p: Double) -> Double { span.0 + (span.1 - span.0) * p }

        // Step 1 (PBP only): PBP → BIN/CUE in a temp folder. CUE/GDI/ISO inputs go straight to chdman.
        var cues = [src]
        if isPBP {
            guard let psxpackager else { fail("PSXPackager is missing from the app, so .pbp files can't be converted"); return nil }
            update(id) { $0.detail = "Extracting BIN/CUE…"; $0.progress = nil }
            do { try fm.createDirectory(at: tmp, withIntermediateDirectories: true) }
            catch { fail("Can't create temporary folder: \(error.localizedDescription)"); return nil }
            let s1 = await run(psxpackager, ["-i", src.path, "-o", tmp.path, "-x", "-v", "2"]) { [weak self] line in
                self?.append("  [psxpackager] \(line)")
            }
            if cancelRequested { fail("Cancelled"); return nil }
            cues = (fm.enumerator(at: tmp, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
                .filter { $0.pathExtension.lowercased() == "cue" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            if cues.isEmpty {
                // A damaged PBP stops PSXPackager partway, saying only "Index was outside the bounds of the array."
                // or "Unknown block type 7": say it's damaged instead.
                update(id) { $0.detail = "Checking the PBP for damage…"; $0.progress = nil }
                if let damage = await Task.detached(priority: .userInitiated, operation: { Converter.pbpDamage(src) }).value,
                   damage.damaged > 0 {
                    fail(Converter.damagedPBP(damage.damaged, of: damage.blocks)); return nil
                }
                fail(s1 != 0 ? "PSXPackager failed (exit \(s1)) — see log" : "PSXPackager produced no .cue file — see log"); return nil
            }
            // A PBP whose table of contents is damaged unpacks to a .cue with no tracks (and PSXPackager says it went
            // fine). chdman would spin on that at "nan%" until the stall stop.
            if cues.contains(where: Converter.cueHasNoTracks) { fail(Converter.noTracksPBP); return nil }
            update(id) { $0.fraction = overall(compressStart) }
        }
        // Optional: patch a copy of the disc the patch was made for (the first one it fits, for a
        // multi-disc PBP). Only the patched track is copied; the others are linked in place.
        var inputs = cues
        let patchWork = fm.temporaryDirectory.appendingPathComponent("converterator-patch-\(UUID().uuidString)", isDirectory: true)
        defer { if patch != nil { try? fm.removeItem(at: patchWork) } }
        var applied: URL?   // the patch file used, if any
        if let patch {
            update(id) { $0.detail = "Applying \(patch.lastPathComponent)…"; $0.progress = nil }
            let xdelta = Converter.findTool("xdelta3")
            // A zip may hold several patches (versions, regions): try each until one fits.
            let candidates = Patcher.patchFiles(patch, member: patchMember, unpackInto: patchWork.appendingPathComponent("patches"))
            var problem = candidates.isEmpty ? "There's no IPS, BPS, PPF or xdelta patch in \(patch.lastPathComponent)" : "The patch doesn't fit this game"
            tryPatches: for (k, candidate) in candidates.enumerated() {
                for (n, cue) in cues.enumerated() {
                    let r = await Patcher.preparePatched(cue, patch: candidate, work: patchWork.appendingPathComponent("disc\(n + 1)-\(k)"),
                                                         xdelta: xdelta) { _ in }
                    switch r {
                    case .success(let p):
                        inputs[n] = p.disc
                        applied = candidate
                        let from = candidate == patch ? "" : " from \(patch.lastPathComponent)"
                        append("  applied \(candidate.lastPathComponent)\(from) (\(PatchFormat.of(candidate)?.rawValue ?? "patch")) to \(p.track.lastPathComponent)")
                        break tryPatches
                    case .failure(let f):
                        problem = f.message
                    }
                }
            }
            if cancelRequested { fail("Cancelled"); return nil }
            if applied == nil {
                // A patch the folder matched by name may not be for this version: convert without it.
                guard patchFromFolder else { fail(problem); return nil }
                append("  \(patch.lastPathComponent) from your patches folder doesn't fit this game (\(problem)); converting it without the patch.")
            }
            // Further patches go on top, in order, each onto the result of the one before.
            if applied != nil {
                for (k, extra) in morePatches.enumerated() {
                    let files = Patcher.patchFiles(extra, member: nil, unpackInto: patchWork.appendingPathComponent("more-\(k)"))
                    var done = false
                    var why = files.isEmpty ? "There's no patch in \(extra.lastPathComponent)" : "doesn't fit after the patch before it"
                    stack: for (j, candidate) in files.enumerated() {
                        for n in inputs.indices where inputs[n] != cues[n] || inputs.count == 1 {
                            let r = await Patcher.preparePatched(inputs[n], patch: candidate,
                                                                 work: patchWork.appendingPathComponent("stack\(k)-\(j)-disc\(n + 1)"), xdelta: xdelta) { _ in }
                            switch r {
                            case .success(let p):
                                inputs[n] = p.disc
                                done = true
                                append("  then applied \(candidate.lastPathComponent) (\(PatchFormat.of(candidate)?.rawValue ?? "patch")) to \(p.track.lastPathComponent)")
                                break stack
                            case .failure(let f): why = f.message
                            }
                        }
                    }
                    if cancelRequested { fail("Cancelled"); return nil }
                    guard done else { fail("\(extra.lastPathComponent): \(why)"); return nil }
                }
            }
        }
        // A patched game is named for what it is, e.g. "Racing Lagoon (English)" (see Patcher.patchedName).
        if let applied {
            var redumpGame: String?
            if case .match(let g) = redump { redumpGame = g }
            chdBase = Patcher.patchedName(game: src, patch: applied, redumpGame: redumpGame,
                                          alsoLookIn: patch?.deletingPathExtension().lastPathComponent)
        }

        let discCount = Double(cues.count)
        func jobFraction(disc n: Int, discProgress p: Double) -> Double {
            overall(compressStart + (1 - compressStart) * (Double(n) + p) / discCount)
        }

        // Step 2: BIN/CUE → CHD, one per disc
        var result = GameResult()
        // With Verify on, each disc's share of the job is 75% compressing, 25% verifying.
        let verifyShare = verify ? 0.25 : 0.0
        for (n, original) in cues.enumerated() {
            let cue = inputs[n]   // the patched copy, if this disc was patched
            let name = cues.count == 1 ? chdBase
                : applied != nil ? "\(chdBase) (Disc \(n + 1))" : original.deletingPathExtension().lastPathComponent
            let nintendo = Converter.isNintendoDisc(cue)   // GameCube / Wii → RVZ instead of CHD
            let out = outDir.appendingPathComponent(name + (nintendo ? ".rvz" : ".chd"))
            // (Made on this Mac first, for a network drive, and copied there once it's checked.)
            let work = stage?.appendingPathComponent(out.lastPathComponent) ?? out
            let disc = cues.count == 1 ? "" : " disc \(n + 1) of \(cues.count)"
            var wroteThisDisc = false
            var check = out   // the file to verify: the one just made, or the one already there

            if fm.fileExists(atPath: out.path) && !overwrite {
                append("  \(out.lastPathComponent) already exists — skipped (turn on Overwrite to replace)")
                result.made.append(out)
                result.skipped += 1
                update(id) { $0.fraction = jobFraction(disc: n, discProgress: 1 - verifyShare) }
            } else if nintendo {
                update(id) { $0.detail = "Compressing \(Converter.nintendoSystem(cue)) disc to RVZ…"; $0.progress = nil }
                append("  \(Converter.nintendoSystem(cue)) disc: making an RVZ with dolphin-tool")
                if let err = await dolphinConvert(cue, to: work, rvz: true) { fail(err); return nil }
                result.made.append(out)
                result.bytesIn += totalSize([original])
                result.bytesOut += totalSize([work])
                wroteThisDisc = true
                check = work
                update(id) { $0.fraction = jobFraction(disc: n, discProgress: 1 - verifyShare) }
            } else {
                // .iso: CD or DVD. Everything else (.cue, .gdi, and PBP extractions) is a CD.
                var args = ["createcd", "-i", cue.path, "-o", work.path]
                if cue.pathExtension.lowercased() == "iso" {
                    let dvd: Bool
                    switch isoMode {
                    case .cd: dvd = false
                    case .dvd: dvd = true
                    case .automatic:
                        let (isDVD, why) = Converter.isoLooksLikeDVD(cue)
                        dvd = isDVD
                        append("  \(isDVD ? "DVD" : "CD") image: \(why)")
                    }
                    // One 2048-byte sector per hunk. chdman 0.263+ defaults to 4096, which PPSSPP warns
                    // about; 2048 is what PPSSPP's and PCSX2's guides recommend.
                    if dvd { args = ["createdvd", "-hs", "2048", "-i", cue.path, "-o", work.path] }
                }
                if overwrite { args.append("-f") }
                let s2 = await runChdman(args, id: id, label: "Compressing\(disc) to CHD") {
                    jobFraction(disc: n, discProgress: $0 * (1 - verifyShare))
                }
                if s2 != 0 || cancelRequested {
                    let full = !cancelRequested && DiskSpace.reachedFATLimit(work, said: s2 == Converter.tooLargeStatus)
                    try? fm.removeItem(at: work)
                    fail(cancelRequested ? "Cancelled" : full ? DiskSpace.fatMessage(out.lastPathComponent, size: nil, at: outDir)
                         : Converter.chdmanFailure(s2)); return nil
                }
                result.made.append(out)
                // A PBP's size is shared between its discs; a CUE/GDI/ISO counts its own track files.
                result.bytesIn += isPBP ? totalSize([src]) / discCount : totalSize(Converter.sourceFiles(for: original))
                result.bytesOut += totalSize([work])
                wroteThisDisc = true
                check = work
            }

            // Optional: check the CHD's checksums, including CHDs that already existed.
            if verify && nintendo {
                update(id) { $0.detail = "Verifying\(disc)…"; $0.progress = nil }
                if let err = await dolphinVerify(check) {
                    if wroteThisDisc { try? fm.removeItem(at: check) }
                    fail(err); return nil
                }
                append("  verified \(out.lastPathComponent)")
            } else if verify {
                let s3 = await runChdman(["verify", "-i", check.path], id: id, label: "Verifying\(disc)") {
                    jobFraction(disc: n, discProgress: 1 - verifyShare + $0 * verifyShare)
                }
                if cancelRequested { fail("Cancelled"); return nil }
                if s3 != 0 {
                    // Delete a CHD we just wrote; leave one that was already there for the user to look at.
                    if wroteThisDisc { try? fm.removeItem(at: check) }
                    let why = s3 == Converter.stalledStatus ? "chdman stopped responding" : "see log"
                    fail("\(out.lastPathComponent) failed verification\(wroteThisDisc ? " and was deleted" : "") — \(why)")
                    return nil
                }
                append("  verified \(out.lastPathComponent)")
            }
            if wroteThisDisc && work != out {
                let made = totalSize([work])
                if made >= DiskSpace.fatLimit, DiskSpace.isFAT(outDir) {
                    try? fm.removeItem(at: work)
                    fail(DiskSpace.fatMessage(out.lastPathComponent, size: made, at: outDir)); return nil
                }
                if let err = await putInPlace(work, at: out, id: id) { fail(err); return nil }
                append("  copied \(out.lastPathComponent) to \(DiskSpace.volumeName(out))")
            }
            // The CHD holds exactly what was checked, so remember its Redump result for later.
            // (Not for a patched game: its CHD differs from the dump that was checked.)
            if wroteThisDisc, !nintendo, let redump, cues.count == 1, applied == nil { RedumpCache.store(out, redump) }
        }

        if let redump { result.redump = [redump] }
        result.patchedWith = applied?.lastPathComponent
        result.system = system

        // LibCrypt: a PAL PlayStation game's .sbi (the protection data emulators need, which a CHD doesn't
        // hold) goes next to its CHD with the same name: its own, Redump's, or one made from a CloneCD .sub.
        if result.made.count == 1 {
            let dest = result.made[0].deletingPathExtension().appendingPathExtension("sbi")
            var game: String?
            if case .match(let g) = redump { game = g }
            if fm.fileExists(atPath: dest.path) && !overwrite {
                result.extras.append(dest)   // (already there from before: it goes with the CHD)
            } else if let found = Converter.libCrypt(for: src, original: original, redumpGame: game, system: system, known: LibCrypt.known()) {
                try? fm.removeItem(at: dest)
                do {
                    try found.data.write(to: dest, options: .atomic)
                    result.extras.append(dest)
                    switch found.from {
                    case .own: append("  kept its LibCrypt data as \(dest.lastPathComponent)")
                    case .redump: append("  added its LibCrypt data from Redump as \(dest.lastPathComponent) (emulators need it for this game's copy protection)")
                    case .subchannel: append("  made its LibCrypt data from the CloneCD .sub as \(dest.lastPathComponent) (emulators need it for this game's copy protection)")
                    }
                } catch { append("  couldn't write \(dest.lastPathComponent): \(error.localizedDescription)") }
            }
        }

        // Multi-disc playlist (named like the CHDs: a patched set gets the patched name)
        if result.made.count > 1 && makeM3U {
            let m3u = outDir.appendingPathComponent((applied != nil ? chdBase : base) + ".m3u")
            let body = result.made.map { $0.lastPathComponent }.joined(separator: "\n") + "\n"
            do { try body.write(to: m3u, atomically: true, encoding: .utf8); append("  wrote \(m3u.lastPathComponent)"); result.playlist = m3u }
            catch { append("  couldn't write \(m3u.lastPathComponent): \(error.localizedDescription)") }
        }
        return result
    }

    // MARK: Archives

    nonisolated static let archiveExtensions: Set<String> = ["zip", "7z", "rar"]
    /// What counts as a disc image inside an archive.
    nonisolated static let discInArchiveExtensions: Set<String> = inputExtensions.union(["ecm"])

    /// 7-Zip's command-line tool (7zz), bundled in the app; Homebrew's as a fallback.
    var sevenZip: URL? { Converter.sevenZipTool }
    nonisolated static var sevenZipTool: URL? { findTool("7zz") ?? findTool("7z") }

    /// Unpacks a .zip (with macOS's own ditto), or a .7z or .rar (with 7-Zip, which opens the other parts of
    /// a multi-part archive by itself). Returns an error message, or nil.
    func unpackArchive(_ src: URL, to dir: URL) async -> String? {
        do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        catch { return "Can't create temporary folder: \(error.localizedDescription)" }
        let exe: URL, args: [String]
        if src.pathExtension.lowercased() == "zip", let unzip = Platform.unzipCommand(src, into: dir) {
            exe = unzip.exe; args = unzip.args
        } else {
            guard let sz = sevenZip else { return "7-Zip is missing from the app, so .7z and .rar files can't be unpacked" }
            exe = sz; args = ["x", "-y", "-bd", "-p-", "-o" + dir.path, src.path]   // (-p-: never wait for a password)
        }
        var said: [String] = []
        let status = await run(exe, args) { [weak self] line in
            said.append(line)
            self?.append("  [\(exe.lastPathComponent)] \(line)")
        }
        if status == 0 { return nil }
        let text = said.joined(separator: "\n").lowercased()
        if text.contains("password") || text.contains("encrypted") { return "The archive is password-protected" }
        if text.contains("missing volume") || text.contains("unexpected end") || text.contains("can not open the file as") && Converter.isMultiPart(src) {
            return "A part of the archive is missing or incomplete"
        }
        return "Couldn't unpack the archive (exit \(status)) — see log"
    }

    // MARK: Multi-part archives

    /// "Game.part2.rar" → ("Game", 2, 1 digit); nil for other names.
    nonisolated static func partNumber(_ url: URL) -> (base: String, number: Int, digits: Int)? {
        let name = url.lastPathComponent
        guard let r = name.range(of: #"\.part([0-9]+)\.rar$"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let digits = name[r].dropFirst(5).dropLast(4)
        guard let n = Int(digits) else { return nil }
        return (String(name[..<r.lowerBound]), n, digits.count)
    }

    nonisolated static func isMultiPart(_ url: URL) -> Bool { archiveParts(url).count > 1 }

    /// Part 2, 3… of a "Game.partN.rar" set.
    nonisolated static func isLaterPart(_ url: URL) -> Bool { (partNumber(url)?.number ?? 1) > 1 }

    /// The first part of the set a later part belongs to, if it's there.
    nonisolated static func firstPart(of url: URL) -> URL? {
        guard let p = partNumber(url) else { return url }
        return archiveParts(url).first { partNumber($0)?.number == 1 }
            ?? (FileManager.default.fileExists(atPath: url.path) && p.number == 1 ? url : nil)
    }

    /// Every file of a multi-part archive: Game.part1.rar, Game.part2.rar…, or Game.rar with Game.r00,
    /// Game.r01…. Just the archive for anything else.
    nonisolated static func archiveParts(_ url: URL) -> [URL] {
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension.lowercased()
        guard ext == "rar" else { return [url] }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var parts: [URL]
        if let p = partNumber(url) {
            parts = files.filter { partNumber($0).map { $0.base == p.base } ?? false }
                .sorted { (partNumber($0)?.number ?? 0) < (partNumber($1)?.number ?? 0) }
        } else {
            let base = url.deletingPathExtension().lastPathComponent
            parts = [url] + files.filter {
                $0.deletingPathExtension().lastPathComponent == base
                    && $0.pathExtension.range(of: #"^[rRsS][0-9]{2}$"#, options: .regularExpression) != nil
            }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
        return parts.isEmpty ? [url] : parts.map(\.standardizedFileURL)
    }

    /// Disc images in an unpacked archive, the way a folder scan finds them. A .bin with its own
    /// .cue is reached through the .cue.
    nonisolated static func gamesInFolder(_ dir: URL) -> [URL] {
        (FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])?
            .allObjects as? [URL] ?? [])
            .filter { !$0.path.contains("/__MACOSX/") }
            .filter { f in
                let ext = f.pathExtension.lowercased()
                // (A Game.bin.ecm is reached through its .cue, when it has one.)
                return inputExtensions.contains(ext) || (ext == "ecm" && ECM.sheet(for: f) == nil)
            }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// File names inside a .zip, read from its central directory without unpacking it.
    /// Nil if it can't be read (for example a ZIP64 archive), so the caller can decide what to do.
    nonisolated static func zipEntryNames(_ url: URL) -> [String]? { zipEntries(url)?.map(\.name) }

    /// File names and unpacked sizes inside a .zip, from its central directory. A size is nil when it's
    /// stored in ZIP64 form.
    nonisolated static func zipEntries(_ url: URL) -> [(name: String, size: Double?)]? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd(), size >= 22 else { return nil }
        let tailLen = min(size, 65_557)
        guard (try? h.seek(toOffset: size - tailLen)) != nil, let tailData = try? h.read(upToCount: Int(tailLen)) else { return nil }
        let tail = [UInt8](tailData)
        func le16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
        func le32(_ b: [UInt8], _ i: Int) -> Int { le16(b, i) | le16(b, i + 2) << 16 }
        guard let eocd = stride(from: tail.count - 22, through: 0, by: -1)
            .first(where: { le32(tail, $0) == 0x06054b50 }) else { return nil }
        let cdSize = le32(tail, eocd + 12), cdOffset = le32(tail, eocd + 16)
        guard cdOffset != 0xFFFFFFFF, cdSize > 0, cdSize < 64 << 20, UInt64(cdOffset + cdSize) <= size else { return nil }
        guard (try? h.seek(toOffset: UInt64(cdOffset))) != nil, let cdData = try? h.read(upToCount: cdSize) else { return nil }
        let cd = [UInt8](cdData)
        var entries: [(name: String, size: Double?)] = [], i = 0
        while i + 46 <= cd.count, le32(cd, i) == 0x02014b50 {
            let n = le16(cd, i + 28), x = le16(cd, i + 30), c = le16(cd, i + 32)
            guard i + 46 + n <= cd.count else { break }
            let unpacked = le32(cd, i + 24)
            entries.append((String(decoding: cd[(i + 46)..<(i + 46 + n)], as: UTF8.self),
                            unpacked == 0xFFFFFFFF ? nil : Double(unpacked)))
            i += 46 + n + x + c
        }
        return entries
    }

    // MARK: Free space

    /// Upper estimates of what converting `src` needs: on the output disk, and on the Mac's disk for
    /// temporary files. CHDs are nearly always smaller than their discs; a PBP is unpacked first and its
    /// CHD can be bigger than the PBP; an archive is unpacked first.
    nonisolated static func spaceNeeded(for src: URL, patched: Bool = false) -> (output: Double, temp: Double) {
        let size = totalSize(sourceFiles(for: src))
        switch src.pathExtension.lowercased() {
        case "pbp": return (size * 1.5, size * 3)
        case "zip":
            let entries = zipEntries(src) ?? []
            let unpacked = entries.allSatisfy({ $0.size != nil }) && !entries.isEmpty
                ? entries.reduce(0) { $0 + ($1.size ?? 0) } : size * 4
            return (unpacked, unpacked)
        case "7z", "rar":
            let entries = sevenZipTool.flatMap { sevenZipEntries(src, tool: $0) } ?? []
            let unpacked = entries.allSatisfy({ $0.size != nil }) && !entries.isEmpty
                ? entries.reduce(0) { $0 + ($1.size ?? 0) } : size * 4
            return (unpacked, unpacked)
        // ECM: expanded to a .bin a little bigger than the .ecm (temporary), then compressed.
        case "ecm": return (size * 1.2, size * 1.2)
        // CloneCD, Alcohol, DiscJuggler: rewritten as BIN/CUE (temporary, about the same size), then compressed.
        case "ccd", "mds", "cdi": return (size, size)
        // Extracting: known once chdman has read it. Patching: unpacked (about 2–3× the CHD), then compressed again.
        case "chd": return patched ? (size * 1.5, size * 3) : (0, 0)
        default:
            let ecm = ecmTracks(for: src)
            if !ecm.isEmpty {
                let dir = src.deletingLastPathComponent()
                return (size * 1.2, totalSize(ecm.map { dir.appendingPathComponent($0 + ".ecm") }) * 1.2)
            }
            return (size, 0)
        }
    }

    /// A warning if the waiting files may not fit, per disk, or nil. Converting can still go ahead:
    /// each file is checked again just before it starts, and only the ones that don't fit fail.
    func batchSpaceWarning() -> String? {
        var needs: [String: (url: URL, bytes: Double)] = [:]
        var biggestTemp = 0.0
        for j in jobs where j.state == .queued {
            let n = Converter.spaceNeeded(for: j.url, patched: j.patch != nil)
            let out = outputDir ?? j.url.deletingLastPathComponent()
            let key = DiskSpace.volumeID(out)
            needs[key] = (out, (needs[key]?.bytes ?? 0) + n.output)
            biggestTemp = max(biggestTemp, n.temp)   // temporary files are deleted after each file
        }
        var lines: [String] = []
        for (_, n) in needs.sorted(by: { $0.key < $1.key }) {
            if let free = DiskSpace.free(at: n.url), free < n.bytes + DiskSpace.margin {
                lines.append("These files may need up to \(formatBytes(n.bytes)) on \(DiskSpace.volumeName(n.url)), which has \(formatBytes(free)) free.")
            }
        }
        if let p = DiskSpace.problem(needs: biggestTemp, at: FileManager.default.temporaryDirectory) {
            lines.append("The biggest file needs room for temporary files on your Mac's disk. \(p).")
        }
        guard !lines.isEmpty else { return nil }
        return lines.joined(separator: "\n\n")
            + "\n\nCHDs are usually much smaller than these upper estimates. If you go ahead, each file is checked again before it starts, and any that don't fit are marked failed."
    }

    /// Whether a folder scan should pick up this archive: only if it has a disc image inside, so a folder
    /// of zipped cartridge games doesn't fill the list. .7z needs 7-Zip to look inside.
    func archiveHasDiscImage(_ url: URL) -> Bool {
        let wanted = Converter.discInArchiveExtensions
        if url.pathExtension.lowercased() == "zip" {
            guard let names = Converter.zipEntryNames(url) else { return true }   // can't tell: let the job decide
            return names.contains { wanted.contains(($0 as NSString).pathExtension.lowercased()) }
        }
        guard let sz = sevenZip else { return false }
        guard let entries = Converter.sevenZipEntries(url, tool: sz) else { return true }   // e.g. encrypted names: let the job say
        return entries.contains { wanted.contains(($0.name as NSString).pathExtension.lowercased()) }
    }

    /// File names and unpacked sizes inside a .7z or .rar, from `7zz l`. Nil if 7-Zip can't list it.
    nonisolated static func sevenZipEntries(_ url: URL, tool: URL) -> [(name: String, size: Double?)]? {
        let p = Process()
        p.executableURL = tool
        // -p-: never stop to ask for a password (an archive with encrypted names just fails to list).
        p.arguments = ["l", "-ba", "-slt", "-p-", url.path]
        p.standardInput = FileHandle.nullDevice
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        var entries: [(name: String, size: Double?)] = []
        var isFolder = false
        for line in out.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("Path = ") {
                entries.append((String(line.dropFirst(7)), nil)); isFolder = false
            } else if line.hasPrefix("Folder = +") {
                isFolder = true
            } else if line.hasPrefix("Size = "), !isFolder, !entries.isEmpty {
                entries[entries.count - 1].size = Double(line.dropFirst(7).trimmingCharacters(in: .whitespaces))
            }
        }
        return entries
    }

    // MARK: Track files

    /// Track files a .cue or .gdi lists that aren't next to it. Empty for other files.
    nonisolated static func missingTracks(for src: URL) -> [String] {
        let dir = src.deletingLastPathComponent()
        let fm = FileManager.default
        return trackNames(in: src).filter {
            !fm.fileExists(atPath: dir.appendingPathComponent($0).path)
                && !fm.fileExists(atPath: dir.appendingPathComponent($0 + ".ecm").path)   // ECM-compressed: expanded when converting
        }
    }

    nonisolated static let noTracksCue = "It lists no tracks, so there's nothing in it to convert"
    nonisolated static let noTracksPBP = "Its table of contents is damaged, so PSXPackager found no tracks to unpack"

    /// Whether a .cue lists no tracks: no TRACK lines, only (at most) its FILE. chdman never finishes one: it
    /// compresses at "nan%" until it's stopped. False for other files.
    nonisolated static func cueHasNoTracks(_ src: URL) -> Bool {
        guard src.pathExtension.lowercased() == "cue", let data = try? Data(contentsOf: src) else { return false }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return !text.components(separatedBy: .newlines).contains { $0.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("TRACK ") }
    }

    // MARK: Encrypted and damaged PBPs

    nonisolated static let encryptedPBP = "It's encrypted, as PlayStation Store games are, and PSXPackager can only read PBPs that aren't"

    /// Whether a PBP's game is encrypted, as PlayStation Store games are. PSXPackager can't read those: it says
    /// "Invalid TOC!", then crashes. Each disc image in a PBP's DATA.PSAR ("PSISOIMG0000") has its header 0x400 in,
    /// and in an encrypted one that header is a PGD (Sony's encrypted container), starting "\0PGD". A multi-disc
    /// PBP ("PSTITLEIMG000000") lists where its discs start at 0x200, up to five.
    nonisolated static func pbpIsEncrypted(_ pbp: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: pbp) else { return false }
        defer { try? h.close() }
        return pbpDiscs(h).contains { pbpBytes(h, $0 + 0x400, 4) == [0, 0x50, 0x47, 0x44] }   // "\0PGD"
    }

    /// "It's damaged (3 of its 15,492 blocks of disc data are corrupt), so PSXPackager can't read it".
    nonisolated static func damagedPBP(_ damaged: Int, of blocks: Int) -> String {
        "It's damaged (\(damaged.formatted()) of its \(blocks.formatted()) blocks of disc data \(damaged == 1 ? "is" : "are") corrupt), "
            + "so PSXPackager can't read it"
    }

    /// How much of a PBP is damaged: how many of the blocks its discs are packed in don't unpack, of how many. A
    /// damaged PBP stops PSXPackager partway, so this is checked when it fails. Each disc has a table of its blocks
    /// 0x4000 in, 32 bytes for each: where the block is (from 0x100000 in) and its length, which is 0 after the last.
    /// A block is 16 sectors (0x9300 bytes), packed with Deflate unless that didn't make it smaller. Nil if it isn't a
    /// PBP, or its tables can't be read.
    nonisolated static func pbpDamage(_ pbp: URL) -> (damaged: Int, blocks: Int)? {
        guard let h = try? FileHandle(forReadingFrom: pbp) else { return nil }
        defer { try? h.close() }
        let discs = pbpDiscs(h), blockSize = 0x9300
        guard !discs.isEmpty else { return nil }
        var damaged = 0, blocks = 0
        var unpacked = [UInt8](repeating: 0, count: blockSize)
        for disc in discs {
            guard let table = pbpBytes(h, disc + 0x4000, 0x100000 - 0x4000) else { return nil }
            var entries: [(offset: UInt64, length: Int)] = []
            for at in stride(from: 0, to: table.count - 31, by: 32) {
                let length = Int(table[at + 4]) | Int(table[at + 5]) << 8
                if length == 0 { break }
                entries.append((offset: pbpU32(table, at), length: length))
            }
            let count = entries.count
            for (n, block) in entries.enumerated() {
                blocks += 1
                guard let packed = pbpBytes(h, disc + 0x100000 + block.offset, block.length) else { damaged += 1; continue }   // cut off
                guard block.length != blockSize else { continue }   // as it was
                #if canImport(Compression)
                let size = unpacked.withUnsafeMutableBufferPointer { dst in
                    packed.withUnsafeBufferPointer { src in   // (Apple's ZLIB is raw Deflate)
                        compression_decode_buffer(dst.baseAddress!, blockSize, src.baseAddress!, packed.count, nil, COMPRESSION_ZLIB)
                    }
                }
                #else
                let size = Inflate.decode(packed, limit: blockSize)?.count ?? 0
                #endif
                // Every block unpacks to a whole one; the last might be shorter.
                if size == 0 || (size < blockSize && n < count - 1) { damaged += 1 }
            }
        }
        return (damaged, blocks)
    }

    /// Where each disc image in a PBP's DATA.PSAR starts: one ("PSISOIMG0000"), or for a multi-disc PBP
    /// ("PSTITLEIMG000000") up to five, listed 0x200 in. None if it isn't a PBP.
    private nonisolated static func pbpDiscs(_ h: FileHandle) -> [UInt64] {
        guard let header = pbpBytes(h, 0, 40), header.prefix(4) == [0, 0x50, 0x42, 0x50] else { return [] }   // "\0PBP"
        let psar = pbpU32(header, 36)
        guard let magic = pbpBytes(h, psar, 16) else { return [] }
        if Array(magic.prefix(12)) == Array("PSISOIMG0000".utf8) { return [psar] }
        guard magic == Array("PSTITLEIMG000000".utf8), let table = pbpBytes(h, psar + 0x200, 20) else { return [] }
        return (0..<5).map { pbpU32(table, $0 * 4) }.filter { $0 != 0 }.map { psar + $0 }
    }

    /// `count` bytes of a file from `offset`; nil if it ends first.
    private nonisolated static func pbpBytes(_ h: FileHandle, _ offset: UInt64, _ count: Int) -> [UInt8]? {
        guard (try? h.seek(toOffset: offset)) != nil, let d = try? h.read(upToCount: count), d.count == count else { return nil }
        return [UInt8](d)
    }

    private nonisolated static func pbpU32(_ b: [UInt8], _ at: Int) -> UInt64 { (0..<4).reduce(0) { $0 | UInt64(b[at + $1]) << (8 * $1) } }

    // MARK: What a tool said

    /// What went wrong, in a tool's own words: the first of its lines that complains ("Invalid TOC!",
    /// "Error: file already exists") rather than saying what it's doing, at most 200 characters. The game's name is
    /// left out of the search (a game called "Mission Failed" isn't a complaint), and so are warnings.
    nonisolated static func complaint(in toolLines: [String], game: String) -> String? {
        let words = ["error", "invalid", "fail", "can't", "cannot", "couldn't", "could not", "unable", "missing", "unsupported",
                     "corrupt", "overflow", "exception", "not found", "no such", "outside the bounds", "out of range"]
        let name = game.lowercased()
        let found = toolLines.lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { line in
            var lower = line.lowercased()
            if !name.isEmpty { lower = lower.replacingOccurrences(of: name, with: "") }
            return !lower.hasPrefix("warning") && words.contains { lower.contains($0) }
        }
        return found.map { $0.count > 200 ? $0.prefix(200) + "…" : $0 }
    }

    /// A failure's reason with "— see log" (the app's window has one; the command doesn't) replaced by the tool's
    /// own complaint from its lines ("  [psxpackager] Invalid TOC!"): "PSXPackager failed (exit 1), saying “Invalid
    /// TOC!”". Without one, the reason alone (the command prints the tool's last lines just above it).
    nonisolated static func reason(_ reason: String, toolLines: [String], game: String) -> String {
        guard let seeLog = reason.range(of: " — see log") else { return reason }
        var why = reason
        why.removeSubrange(seeLog)
        let said = toolLines.map { line in line.range(of: "] ").map { String(line[$0.upperBound...]) } ?? line }
        if let complaint = complaint(in: said, game: game), !why.contains(complaint) { why += ", saying “\(complaint)”" }
        return why
    }

    /// The SHA-1 of the plain disc image inside a GameCube/Wii file in any of Dolphin's formats (RVZ, WIA, GCZ,
    /// WBFS, CISO, ISO), as Redump lists it, from `dolphin-tool verify`.
    nonisolated static func discSHA1(_ file: URL, dolphin: URL) async -> String? {
        let (status, lines) = await ToolRun.run(dolphin, ["verify", "-i", file.path, "-a", "sha1"], watchdog: false) { _ in }
        guard status == 0 else { return nil }
        for line in lines {
            if let r = line.range(of: #"\b[0-9a-fA-F]{40}\b"#, options: .regularExpression) { return line[r].lowercased() }
        }
        return nil
    }

    /// The LibCrypt .sbi next to a game or CHD with the same name ("Game (Europe).sbi"), if there is one.
    nonisolated static func sbiFile(for src: URL) -> URL? {
        let base = src.deletingLastPathComponent().appendingPathComponent(gameName(src))
        return ["sbi", "SBI"].map { base.appendingPathExtension($0) }.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Files that belong with a game but aren't disc data (its LibCrypt .sbi): moved to the Trash with it.
    nonisolated static func companionFiles(for src: URL) -> [URL] { sbiFile(for: src).map { [$0] } ?? [] }

    /// A game's name from its file: "Game.cue" → "Game", "Game.bin.ecm" → "Game".
    nonisolated static func gameName(_ url: URL) -> String {
        url.pathExtension.lowercased() == "ecm" ? ECM.gameName(url) : url.deletingPathExtension().lastPathComponent
    }

    nonisolated static func describeMissing(_ names: [String]) -> String {
        let shown = names.prefix(2).joined(separator: ", ")
        return "Missing track file\(names.count == 1 ? "" : "s"): \(shown)\(names.count > 2 ? " and \(names.count - 2) more" : "")"
    }

    /// A Redump game name made safe as a file name: no "/" or ":" (which Finder shows as "/"), not too long.
    nonisolated static func safeFileName(_ name: String) -> String {
        var s = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: " -")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") { s.removeFirst() }
        if s.utf8.count > 200 { s = String(s.prefix(180)) }
        return s.isEmpty ? "Untitled" : s
    }

    /// "412 MB, saved 260 MB (39%)", or just the size when the CHD isn't smaller (common for PBPs,
    /// which are already compressed).
    nonisolated static func describeSaving(input: Double, output: Double) -> String {
        guard input > output, input > 0 else { return formatBytes(output) }
        return "\(formatBytes(output)), saved \(formatBytes(input - output)) (\(Int(((input - output) / input * 100).rounded()))%)"
    }

    /// Runs chdman, showing its "45.3% complete" counter as `label — 45%` on the job.
    /// `fraction` maps the tool's 0…1 progress onto the whole job's 0…1 for the batch bar.
    /// Returned by runChdman when chdman stopped making progress and was stopped.
    nonisolated static let stalledStatus: Int32 = -2
    /// What runChdman returns when chdman stopped because the file it was writing couldn't grow (FAT32's 4 GB).
    nonisolated static let tooLargeStatus: Int32 = -3
    /// How long chdman may go without its percentage moving. Its counter steps every 0.1%, which
    /// even a 9 GB DVD on a slow drive passes in seconds; chdman can hang forever verifying a damaged CHD.
    static var stallTimeout: TimeInterval = Double(ProcessInfo.processInfo.environment["CONVERTERATOR_STALL_SECONDS"] ?? "") ?? 180   // (the tests shorten it)

    /// The failure text for a chdman exit status.
    static func chdmanFailure(_ status: Int32) -> String {
        status == stalledStatus
            ? "chdman stopped responding (no progress for \(Int(stallTimeout / 60)) minutes) — the file may be damaged"
            : status == tooLargeStatus ? "chdman couldn't write a file that big there (“File too large”) — see log"
            : "chdman failed (exit \(status)) — see log"
    }

    private func runChdman(_ args: [String], id: UUID, label: String,
                           fraction: @escaping (Double) -> Double) async -> Int32 {
        update(id) { $0.detail = label + "…"; $0.progress = 0; $0.fraction = fraction(0) }
        var lastPct = -1.0
        var lastChange = Date()
        var stalled = false, tooLarge = false
        let watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(min(5, Converter.stallTimeout / 2)))
                if Task.isCancelled { break }
                if Date().timeIntervalSince(lastChange) > Converter.stallTimeout {
                    stalled = true
                    self?.append("  chdman made no progress for \(Int(Converter.stallTimeout)) seconds; stopping it.")
                    self?.currentProcess?.stop()
                    break
                }
            }
        }
        defer { watchdog.cancel() }
        let status = await run(chdman!, args) { [weak self] line in
            if let r = line.range(of: #"([0-9.]+)% complete"#, options: .regularExpression) {
                let pct = Double(line[r].split(separator: "%")[0]) ?? 0
                if pct != lastPct { lastPct = pct; lastChange = Date() }
                self?.update(id) {
                    $0.progress = pct / 100
                    $0.fraction = fraction(pct / 100)
                    $0.detail = "\(label) — \(Int(pct))%"
                }
            } else {
                if DiskSpace.saysTooLarge(line) { tooLarge = true }
                self?.append("  [chdman] \(line)")
            }
        }
        return stalled ? Converter.stalledStatus : tooLarge && status != 0 ? Converter.tooLargeStatus : status
    }

    /// Unpacks a CHD into `dir` the way Redump lists discs (one .bin per track, or an .iso), named like the
    /// CHD so a patched copy is named after the game. Returns the .cue or .iso.
    nonisolated static func unpackCHD(_ chd: URL, into dir: URL, chdman: URL) async -> Result<URL, CHDCheck.CheckError> {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let (s0, info) = await ToolRun.run(chdman, ["info", "-i", chd.path]) { _ in }
        guard s0 == 0 else { return .failure(.init(message: "chdman couldn't read this CHD")) }
        let tags = info.compactMap { l -> String? in
            guard let r = l.range(of: #"Tag='[^']{4}'"#, options: .regularExpression) else { return nil }
            return String(l[r].dropFirst(5).prefix(4))
        }
        if let p = DiskSpace.problem(needs: info.compactMap(logicalSize).first ?? 0, at: dir) {
            return .failure(.init(message: p + " to unpack it"))
        }
        let base = chd.deletingPathExtension().lastPathComponent
        let out: URL, args: [String]
        if tags.contains("DVD ") {
            out = dir.appendingPathComponent(base + ".iso"); args = ["extractdvd", "-i", chd.path, "-o", out.path]
        } else if tags.contains(where: { ["CHT2", "CHCD", "CHTR", "CHGD", "CHGT"].contains($0) }) {
            out = dir.appendingPathComponent(base + ".cue"); args = ["extractcd", "-i", chd.path, "-o", out.path, "-sb"]
        } else {
            return .failure(.init(message: "Not a CD or DVD image, so it can't be patched"))
        }
        let (s1, _) = await ToolRun.run(chdman, args) { _ in }
        guard s1 == 0, FileManager.default.fileExists(atPath: out.path) else {
            return .failure(.init(message: s1 == stalledStatus ? "chdman stopped responding — the CHD may be damaged" : "chdman couldn't unpack the CHD"))
        }
        return .success(out)
    }

    /// The unpacked size from a `chdman info` line: "Logical size: 1,411,200 bytes".
    nonisolated static func logicalSize(_ line: String) -> Double? {
        guard line.hasPrefix("Logical size") else { return nil }
        let digits = line.drop { !$0.isNumber }.prefix { $0.isNumber || $0 == "," }.filter(\.isNumber)
        return Double(digits)
    }

    // MARK: CHD → BIN/CUE

    /// Unpacks a CHD back to what it was made from: BIN/CUE for a CD, GDI and tracks for a
    /// Dreamcast GD-ROM, or ISO for a DVD.
    private func extract(index: Int) async {
        if jobs[index].url.pathExtension.lowercased() == "rvz" { return await extractRVZ(index: index) }
        let job = jobs[index]
        let id = job.id
        let fm = FileManager.default
        let src = job.url
        let base = src.deletingPathExtension().lastPathComponent
        let outDir = outputDir ?? src.deletingLastPathComponent()

        func fail(_ msg: String) {
            update(id) { $0.state = .failed; $0.detail = msg; $0.progress = nil; $0.timed = false }
            append("✗ \(src.lastPathComponent): \(msg)")
        }

        update(id) { $0.state = .working; $0.detail = "Reading CHD…"; $0.progress = nil; $0.fraction = 0; $0.timed = true }
        append("▶ \(src.lastPathComponent)")
        guard fm.fileExists(atPath: src.path) else {
            return fail("Can't find the file. If it's on an external drive, connect it, then use Clear → Retry Failed.")
        }
        do { try fm.createDirectory(at: outDir, withIntermediateDirectories: true) }
        catch { return fail("Can't create folder: \(error.localizedDescription)") }

        // `chdman info` lists metadata tags: CHT2/CHCD/CHTR = CD, CHGD/CHGT = GD-ROM, "DVD " = DVD.
        var tags: [String] = []
        var logical = 0.0
        let s0 = await run(chdman!, ["info", "-i", src.path]) { [weak self] line in
            if let r = line.range(of: #"Tag='[^']{4}'"#, options: .regularExpression) {
                tags.append(String(line[r].dropFirst(5).prefix(4)))
            }
            if let size = Converter.logicalSize(line) { logical = size }
            if line.hasPrefix("Error") { self?.append("  [chdman] \(line)") }
        }
        if cancelRequested { return fail("Cancelled") }
        guard s0 == 0 else { return fail("chdman couldn't read this CHD (exit \(s0)) — see log") }

        let command: String, out: URL
        if tags.contains(where: { $0 == "CHGD" || $0 == "CHGT" }) {
            command = "extractcd"; out = outDir.appendingPathComponent(base + ".gdi")
        } else if tags.contains(where: { ["CHT2", "CHCD", "CHTR"].contains($0) }) {
            command = "extractcd"; out = outDir.appendingPathComponent(base + ".cue")
        } else if tags.contains("DVD ") {
            command = "extractdvd"; out = outDir.appendingPathComponent(base + ".iso")
        } else {
            return fail("Not a CD or DVD image, so it can't be extracted to BIN/CUE or ISO")
        }

        if fm.fileExists(atPath: out.path) && !overwrite {
            append("  \(out.lastPathComponent) already exists — skipped (turn on Overwrite to replace)")
            update(id) { $0.state = .done; $0.detail = "\(out.lastPathComponent) · already existed"; $0.progress = nil; $0.timed = false }
            return
        }

        // An ISO is as big as the disc, so from 4.29 GB it can't go on a FAT32 card. (A CD's tracks never are.)
        if command == "extractdvd", logical >= DiskSpace.fatLimit, DiskSpace.isFAT(outDir) {
            return fail(DiskSpace.fatMessage(out.lastPathComponent, size: logical, at: outDir))
        }
        if let p = DiskSpace.problem(needs: logical, at: outDir) { return fail(p) }
        var args = [command, "-i", src.path, "-o", out.path]
        if overwrite { args.append("-f") }
        let s1 = await runChdman(args, id: id, label: "Extracting") { $0 }
        // What was written: the .cue/.gdi plus the track files it lists, or the .iso.
        let written = fm.fileExists(atPath: out.path) ? Converter.sourceFiles(for: out) : []
        if s1 != 0 || cancelRequested {
            let full = !cancelRequested && command == "extractdvd" && DiskSpace.reachedFATLimit(out, said: s1 == Converter.tooLargeStatus)
            for f in written { try? fm.removeItem(at: f) }
            if full { return fail(DiskSpace.fatMessage(out.lastPathComponent, size: nil, at: outDir)) }
            if command == "extractcd" && out.pathExtension == "cue" {
                try? fm.removeItem(at: out.deletingPathExtension().appendingPathExtension("bin"))
            }
            return fail(cancelRequested ? "Cancelled" : Converter.chdmanFailure(s1))
        }

        let size = totalSize(written)
        let extra = written.count - 1
        var summary = out.lastPathComponent + (extra > 0 ? " + \(extra) track file\(extra == 1 ? "" : "s")" : "")
        summary += " · \(formatBytes(size))"
        // A LibCrypt .sbi kept with the CHD goes with the BIN/CUE too.
        if let sbi = Converter.sbiFile(for: src) {
            let dest = out.deletingPathExtension().appendingPathExtension("sbi")
            if !fm.fileExists(atPath: dest.path), (try? fm.copyItem(at: sbi, to: dest)) != nil { summary += " · with its .sbi" }
        }

        if trashSources {
            if size > 0 {
                do { try Platform.trash(src); append("  moved \(src.lastPathComponent) to Trash"); summary += " · CHD moved to Trash" }
                catch { append("  couldn't move \(src.lastPathComponent) to Trash: \(error.localizedDescription)") }
            } else {
                append("  Kept the CHD: the extracted files look empty.")
            }
        }
        update(id) {
            $0.state = .done; $0.detail = summary; $0.progress = nil
            $0.bytesIn = job.weight; $0.bytesOut = size
        }
        append("✓ \(summary)")
    }

    /// An .rvz back to a plain .iso, with dolphin-tool.
    private func extractRVZ(index: Int) async {
        let job = jobs[index], id = job.id, src = job.url, fm = FileManager.default
        let outDir = outputDir ?? src.deletingLastPathComponent()
        let out = outDir.appendingPathComponent(src.deletingPathExtension().lastPathComponent + ".iso")
        func fail(_ msg: String) {
            update(id) { $0.state = .failed; $0.detail = msg; $0.progress = nil; $0.timed = false }
            append("✗ \(src.lastPathComponent): \(msg)")
        }
        update(id) { $0.state = .working; $0.detail = "Extracting to ISO…"; $0.progress = nil; $0.fraction = 0; $0.timed = true }
        append("▶ \(src.lastPathComponent)")
        guard fm.fileExists(atPath: src.path) else { return fail("Can't find the file. If it's on an external drive, connect it, then use Clear → Retry Failed.") }
        try? fm.createDirectory(at: outDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: out.path) && !overwrite {
            update(id) { $0.state = .done; $0.detail = "\(out.lastPathComponent) · already existed"; $0.timed = false }
            return
        }
        // The header says how big the disc is: a Wii disc (4.7 or 8.5 GB) can't go on a FAT32 card as an ISO.
        let discSize = Converter.dolphinDiscSize(src)
        if let discSize, discSize >= DiskSpace.fatLimit, DiskSpace.isFAT(outDir) {
            return fail(DiskSpace.fatMessage(out.lastPathComponent, size: discSize, at: outDir))
        }
        if let p = DiskSpace.problem(needs: discSize ?? totalSize([src]) * 4, at: outDir) { return fail(p) }   // GameCube 1.4 GB, Wii up to 8.5 GB
        if let err = await dolphinConvert(src, to: out, rvz: false) { return fail(err) }
        var summary = "\(out.lastPathComponent) · \(formatBytes(totalSize([out])))"
        if trashSources {
            do { try Platform.trash(src); summary += " · RVZ moved to Trash" } catch {}
        }
        update(id) { $0.state = .done; $0.detail = summary; $0.progress = nil; $0.bytesIn = job.weight; $0.bytesOut = totalSize([out]) }
        append("✓ \(summary)")
    }

    // MARK: ISO type

    /// Guesses whether an .iso is a DVD (→ createdvd) or a CD (→ createcd), with a reason for the log.
    /// PSP UMDs and PS2 DVDs are DVDs; so is anything too big to fit on a CD.
    nonisolated static func isoLooksLikeDVD(_ url: URL) -> (Bool, String) {
        let size = totalSize([url])
        let cdCapacity = 900_000_000.0   // a 99-minute CD holds about 870 MB of 2048-byte sectors
        let names = isoRootNames(url)
        if names.contains("PSP_GAME") || names.contains("UMD_DATA.BIN") { return (true, "PSP game") }
        if names.contains("SYSTEM.CNF"), let cnf = isoRootFile(url, named: "SYSTEM.CNF"),
           String(decoding: cnf, as: UTF8.self).uppercased().contains("BOOT2") {
            return (true, "PlayStation 2 game")
        }
        if size > cdCapacity { return (true, "\(formatBytes(size)) is too big for a CD") }
        return (false, "\(formatBytes(size)) fits on a CD")
    }

    /// Reads an ISO 9660 image's root directory: file and folder names (upper-cased, without ";1"),
    /// with each one's location and size.
    nonisolated static func isoRootEntries(_ url: URL) -> [String: (lba: UInt64, size: Int)] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [:] }
        defer { try? h.close() }
        return isoRootEntries { offset, count in
            guard (try? h.seek(toOffset: offset)) != nil, let d = try? h.read(upToCount: count) else { return [] }
            return [UInt8](d)
        }
    }

    /// The same, reading the image's bytes with `read` (for CSO and ZSO images too).
    nonisolated static func isoRootEntries(read: (UInt64, Int) -> [UInt8]) -> [String: (lba: UInt64, size: Int)] {
        func le32(_ b: [UInt8], _ i: Int) -> Int {
            Int(b[i]) | Int(b[i + 1]) << 8 | Int(b[i + 2]) << 16 | Int(b[i + 3]) << 24
        }
        // Primary volume descriptor at sector 16: type 1, "CD001".
        let pvd = read(16 * 2048, 2048)
        guard pvd.count == 2048, pvd[0] == 1, Array(pvd[1...5]) == Array("CD001".utf8) else { return [:] }
        let rootLBA = le32(pvd, 156 + 2), rootSize = min(le32(pvd, 156 + 10), 64 * 1024)
        let dir = read(UInt64(rootLBA) * 2048, rootSize)
        var result: [String: (lba: UInt64, size: Int)] = [:]
        var i = 0
        while i < dir.count {
            let len = Int(dir[i])
            if len == 0 { i = (i / 2048 + 1) * 2048; continue }   // records don't cross sector boundaries
            guard i + len <= dir.count, len >= 34 else { break }
            let nameLen = Int(dir[i + 32])
            if nameLen > 0, i + 33 + nameLen <= dir.count {
                var name = String(decoding: dir[(i + 33)..<(i + 33 + nameLen)], as: UTF8.self).uppercased()
                if let semi = name.firstIndex(of: ";") { name = String(name[..<semi]) }
                if name.hasSuffix(".") { name.removeLast() }
                result[name] = (UInt64(le32(dir, i + 2)), le32(dir, i + 10))
            }
            i += len
        }
        return result
    }

    nonisolated static func isoRootNames(_ url: URL) -> Set<String> { Set(isoRootEntries(url).keys) }

    nonisolated static func isoRootFile(_ url: URL, named name: String) -> Data? {
        guard let e = isoRootEntries(url)[name], e.size > 0, e.size < 64 * 1024,
              let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard (try? h.seek(toOffset: e.lba * 2048)) != nil else { return nil }
        return try? h.read(upToCount: e.size)
    }

    /// The input file plus any track files it references (for .cue and .gdi), limited to files that
    /// exist inside the input's own folder.
    nonisolated static func sourceFiles(for src: URL) -> [URL] {
        if archiveExtensions.contains(src.pathExtension.lowercased()) { return archiveParts(src) }
        let dir = src.deletingLastPathComponent().standardizedFileURL
        var result = [src]
        var seen: Set<String> = [src.standardizedFileURL.path]
        for name in trackNames(in: src) {
            var f = dir.appendingPathComponent(name).standardizedFileURL
            // A track kept ECM-compressed: Game.bin.ecm instead of Game.bin.
            let ecm = f.appendingPathExtension("ecm")
            if !FileManager.default.fileExists(atPath: f.path), FileManager.default.fileExists(atPath: ecm.path) { f = ecm }
            guard f.path.hasPrefix(dir.path + "/"),
                  FileManager.default.fileExists(atPath: f.path),
                  seen.insert(f.path).inserted else { continue }
            result.append(f)
        }
        return result
    }

    /// The track file names a .cue (FILE lines) or .gdi (one line per track) lists, as written.
    nonisolated static func trackNames(in src: URL) -> [String] {
        let ext = src.pathExtension.lowercased()
        var names: [String] = []
        if ["ccd", "mds", "toc"].contains(ext) { return DiscImages.dataFileNames(src) }

        if ext == "cue" || ext == "gdi", let data = try? Data(contentsOf: src) {
            let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
            let lines = text.components(separatedBy: .newlines)
            for (i, raw) in lines.enumerated() {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if let q1 = line.firstIndex(of: "\""), let q2 = line.lastIndex(of: "\""), q1 < q2 {
                    // Quoted file name: FILE "Game (Track 1).bin" BINARY  /  1 0 4 2352 "track 01.bin" 0
                    if ext == "gdi" || line.uppercased().hasPrefix("FILE ") {
                        names.append(String(line[line.index(after: q1)..<q2]))
                    }
                    continue
                }
                let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
                if ext == "cue", parts.count >= 2, parts[0].uppercased() == "FILE" {
                    names.append(parts[1])
                } else if ext == "gdi", i > 0, parts.count >= 5 {
                    names.append(parts[4])   // track# lba type sectorsize FILENAME offset
                }
            }
        }

        return names
    }

    /// Runs a command-line tool, streaming its output line by line to `onLine` on the main thread.
    func run(_ exe: URL, _ args: [String], onLine: @escaping (String) -> Void) async -> Int32 {
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        p.environment = Converter.toolEnvironment
        p.currentDirectoryURL = exe.deletingLastPathComponent()
        p.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let buffer = LineBuffer { line in DispatchQueue.main.async { onLine(line) } }

        return await withCheckedContinuation { (cont: CheckedContinuation<Int32, Never>) in
            let wait = ToolWait(p, pipe: pipe, buffer: buffer)
            do {
                try p.run()
                currentProcess = p
            } catch {
                wait.abandon()
                onLine("Couldn't launch \(exe.lastPathComponent): \(error.localizedDescription)")
                cont.resume(returning: -1)
                return
            }
            // (Each line went to the main queue as it was read, so they're all handled before this.)
            wait.whenDone { status, _ in DispatchQueue.main.async { cont.resume(returning: status) } }
        }
    }
}
