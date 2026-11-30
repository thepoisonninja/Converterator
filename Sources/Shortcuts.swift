// Actions for the Shortcuts app: convert games, check them against Redump or for damage, and make a Library
// Report, so these can run from a shortcut, on a schedule (Shortcuts → Automation), or chained with other
// actions. Each uses the app's own settings and lists, the same as doing it by hand, and returns what it found.
import AppIntents
import Foundation
import UniformTypeIdentifiers

struct ShortcutProblem: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

/// The files and folders a shortcut passed in, as places on disk.
private func fileURLs(_ files: [IntentFile]) throws -> [URL] {
    let urls = files.compactMap(\.fileURL)
    guard urls.count == files.count else {
        throw ShortcutProblem(message: "Converterator needs files and folders from a drive (from Finder, or the Get File or Folder action), not a copy of one.")
    }
    return urls
}

private func intentFiles(_ urls: [URL]) -> [IntentFile] {
    urls.map { IntentFile(fileURL: $0, filename: $0.lastPathComponent) }
}

private func plural(_ n: Int, _ one: String, _ many: String? = nil) -> String { "\(n) " + (n == 1 ? one : many ?? one + "s") }

struct ConvertGamesIntent: AppIntent {
    static let title: LocalizedStringResource = "Convert Games"
    static let description = IntentDescription(
        "Adds disc images (or folders of them) to Converterator's list and converts them, with the settings in its main window: Make:, Save to:, Verify and the others. Returns the files it made.")

    @Parameter(title: "Games", description: "Disc images, archives or folders of them.", supportedTypeIdentifiers: ["public.item"])
    var files: [IntentFile]

    @Parameter(title: "Wait Until Done", description: "Off: add them and carry on with the shortcut while they convert.", default: true)
    var wait: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Convert \(\.$files)") { \.$wait }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> & ProvidesDialog {
        let c = Converter.shared
        guard c.toolsReady else { throw ShortcutProblem(message: "Converterator's tools are missing. Download Converterator again.") }
        let urls = try fileURLs(files)
        let before = Set(c.jobs.map(\.id))
        c.add(urls)
        let mine = Set(c.jobs.filter { !before.contains($0.id) }.map(\.id))
        guard !mine.isEmpty else {
            return .result(value: [], dialog: "There was nothing new to convert in what was given.")
        }
        if !c.isRunning { c.start() }
        guard wait else {
            return .result(value: [], dialog: "Added \(plural(mine.count, "game")) to Converterator's list.")
        }
        func pending() -> Bool { c.jobs.contains { mine.contains($0.id) && ($0.state == .queued || $0.state == .working) } }
        while pending() && (c.isRunning || c.isPaused) { try await Task.sleep(for: .seconds(1)) }
        let jobs = c.jobs.filter { mine.contains($0.id) }
        let done = jobs.filter { $0.state == .done }, failed = jobs.filter { $0.state == .failed }
        let waiting = jobs.count - done.count - failed.count
        var text = "Converted \(plural(done.count, "game"))."
        if !failed.isEmpty { text += " \(failed.count) failed: " + failed.prefix(3).map { "\($0.url.lastPathComponent) (\($0.detail))" }.joined(separator: "; ") + "." }
        if waiting > 0 { text += " \(waiting) didn't start (the batch was paused or stopped)." }
        return .result(value: intentFiles(done.flatMap(\.outputs)), dialog: "\(text)")
    }
}

struct CheckAgainstRedumpIntent: AppIntent {
    static let title: LocalizedStringResource = "Check Games Against Redump"
    static let description = IntentDescription(
        "Checks CHDs and GameCube/Wii RVZs (or folders of them) against Redump's lists of good dumps. Returns the ones that don't match, or couldn't be checked.")

    @Parameter(title: "Games", description: "CHDs, RVZs or folders of them.", supportedTypeIdentifiers: ["public.item"])
    var files: [IntentFile]

    @Parameter(title: "Check Again If Checked Before", default: false)
    var recheck: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Check \(\.$files) against Redump") { \.$recheck }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> & ProvidesDialog {
        let m = CHDCheck.shared
        guard !m.isRunning else { throw ShortcutProblem(message: "A Redump check is already running in Converterator.") }
        guard !RedumpDB.shared.index.isEmpty else {
            throw ShortcutProblem(message: "No Redump DAT files are loaded. Choose systems or add DAT files in Converterator's Settings.")
        }
        let urls = try fileURLs(files)
        m.clear()
        m.add(urls)
        guard !m.items.isEmpty else { return .result(value: [], dialog: "There were no CHDs or RVZs in what was given.") }
        m.recheck = recheck
        m.start()
        while m.isRunning { try await Task.sleep(for: .seconds(1)) }
        var match = 0, other: [URL] = [], failed = 0
        for item in m.items {
            switch (item.state, item.result) {
            case (.done, .match?): match += 1
            case (.failed, _): failed += 1; other.append(item.url)
            default: other.append(item.url)
            }
        }
        var text = "\(match) of \(m.items.count) match Redump."
        if other.count - failed > 0 { text += " \(other.count - failed) don't." }
        if failed > 0 { text += " \(failed) couldn't be checked." }
        return .result(value: intentFiles(other), dialog: "\(text)")
    }
}

struct CheckForDamageIntent: AppIntent {
    static let title: LocalizedStringResource = "Check Games for Damage"
    static let description = IntentDescription(
        "Reads CHDs and GameCube/Wii discs (RVZ, WIA, GCZ), or folders of them, all the way through to find damage from a failing drive or a bad copy. Files found undamaged in the last 30 days are skipped unless Check Again is on. Returns the damaged files.")

    @Parameter(title: "Games", description: "CHDs, RVZs or folders of them.", supportedTypeIdentifiers: ["public.item"])
    var files: [IntentFile]

    @Parameter(title: "Check Again If Checked in the Last 30 Days", default: false)
    var recheck: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Check \(\.$files) for damage") { \.$recheck }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[IntentFile]> & ProvidesDialog {
        let m = DamageCheck.shared
        guard !m.isRunning else { throw ShortcutProblem(message: "A damage check is already running in Converterator.") }
        let urls = try fileURLs(files)
        m.clear()
        m.add(urls)
        guard !m.items.isEmpty else { return .result(value: [], dialog: "There were no CHD, RVZ, WIA or GCZ files in what was given.") }
        m.recheck = recheck
        m.start()
        while m.isRunning { try await Task.sleep(for: .seconds(1)) }
        let damaged = m.items.filter { $0.state == .damaged }.map(\.url)
        let failed = m.items.filter { $0.state == .failed }.count
        let skipped = m.items.filter { $0.remembered != nil }.count
        var text = damaged.isEmpty ? "No damage found in \(plural(m.items.count, "file"))." : "\(plural(damaged.count, "file")) of \(m.items.count) damaged."
        if skipped > 0 { text += " \(skipped) checked in the last 30 days were skipped." }
        if failed > 0 { text += " \(failed) couldn't be checked." }
        return .result(value: intentFiles(damaged), dialog: "\(text)")
    }
}

enum ReportFormat: String, AppEnum {
    case text, csv
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Report Format"
    static let caseDisplayRepresentations: [ReportFormat: DisplayRepresentation] = [
        .text: "Text",
        .csv: "Spreadsheet (CSV)",
    ]
}

struct LibraryReportIntent: AppIntent {
    static let title: LocalizedStringResource = "Make Library Report"
    static let description = IntentDescription(
        "Looks over a folder of games without changing anything, like File → Library Report, and returns the report as text or as a spreadsheet (CSV).")

    @Parameter(title: "Folder", supportedTypeIdentifiers: ["public.folder"])
    var folder: IntentFile

    @Parameter(title: "Format", default: .text)
    var format: ReportFormat

    static var parameterSummary: some ParameterSummary {
        Summary("Make a Library Report of \(\.$folder) as \(\.$format)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<IntentFile> {
        guard let dir = try fileURLs([folder]).first else { throw ShortcutProblem(message: "No folder was given.") }
        let c = Converter.shared
        let outDir = c.outputDir, sevenZip = c.sevenZip
        let redump = RedumpDB.shared.index, checked = RedumpCache.all(), damage = DamageRecord.all()
        let patches = PatchLibrary.shared.active ? PatchLibrary.shared.folder : nil
        let prefer = PatchLibrary.preferredLanguage
        let csv = format == .csv
        let text: String = await Task.detached {
            let r = LibraryReport.build(folder: dir, outputDir: outDir, sevenZip: sevenZip, log: ConversionLog.load(),
                                        redump: redump, checked: checked, patchesFolder: patches, preferLanguage: prefer,
                                        damageChecks: damage) { _ in }
            return csv ? r.csv() : r.text(folder: dir)
        }.value
        let name = "Library Report – \(dir.lastPathComponent).\(csv ? "csv" : "txt")"
        return .result(value: IntentFile(data: Data(text.utf8), filename: name, type: csv ? .commaSeparatedText : .plainText))
    }
}
