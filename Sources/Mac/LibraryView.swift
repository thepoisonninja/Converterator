// Converterator — the Library Report pages (the report itself is in Core/LibraryReport.swift).
import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct LibraryView: View {
    var page: LibraryPage = .overview
    @ObservedObject private var m = Library.shared
    @ObservedObject private var c = Converter.shared
    @ObservedObject private var redump = RedumpDB.shared
    @ObservedObject private var covers = CoverStore.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var missingFilter = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(m.folder?.path(percentEncoded: false) ?? "Choose a folder of games, such as your whole ROMs folder.")
                    .lineLimit(1).truncationMode(.head)
                    .foregroundStyle(m.folder == nil ? .secondary : .primary)
                Spacer()
                if let r = m.report, !m.isScanning {
                    Menu("Export") {
                        Button("As a Spreadsheet (CSV)…") { export(r, csv: true) }
                        Button("As Text…") { export(r, csv: false) }
                    }
                    .fixedSize()
                }
                if m.folder != nil { Button("Rescan") { m.rescan() }.disabled(m.isScanning) }
                Button("Choose Folder…", action: chooseFolder).disabled(m.isScanning)
            }
            Divider()
            if m.isScanning {
                HStack { ProgressView().controlSize(.small); Text(m.status) }
                Spacer()
            } else if let r = m.report {
                report(r)
            } else {
                Text("The report shows which games are converted, which aren't, how much of each system's Redump list you have, originals you can clean up, multi-disc games with a disc missing, identical copies, games kept in several versions, and ones without a playlist. Nothing is changed until you click an action.")
                    .foregroundStyle(.secondary)
                Spacer()
            }
            if !m.message.isEmpty { Text(m.message).font(.callout).textSelection(.enabled) }
        }
        .padding(16)
        .frame(minWidth: 600, minHeight: 480)
        .navigationTitle(page.title)
    }

    private func report(_ r: LibraryReport) -> some View {
        List {
            if page == .overview {
            Section {
                if let stats = LifetimeStats.load(), stats.games > 0 {
                    Label(stats.sentence, systemImage: "chart.bar.fill").foregroundStyle(.secondary)
                }
                row("CHDs", "\(r.chds.count) · \(formatBytes(r.chdBytes))")
                if !redump.index.isEmpty {
                    row("Named as in Redump", "\(r.redumpNamed) of \(r.chds.count)")
                }
                if !r.damageCheckable.isEmpty {
                    HStack {
                        Text("Checked for damage")
                        Spacer()
                        Text("\(r.damageChecked) of \(r.damageCheckable.count)" + (r.damaged.isEmpty ? "" : " · \(r.damaged.count) damaged"))
                            .foregroundStyle(r.damaged.isEmpty ? Color.secondary : Color.red).monospacedDigit()
                        Button("Check for Damage…") {
                            DamageCheck.shared.clear(); DamageCheck.shared.add(r.damageCheckable); openWindow.library(.damage)
                        }
                        .help("Reads every CHD and GameCube/Wii disc here all the way through, to find damage from a failing drive or a bad copy.")
                    }
                }
                if !r.chds.isEmpty {
                    HStack {
                        Button("Sort into System Folders…") { m.sortIntoSystemFolders() }
                            .help("Moves the CHDs and RVZs here into a folder per system (PlayStation, Saturn…), with their playlists, and can rename them to their Redump names. You see what will happen first.")
                        if m.hasLastSort {
                            Button("Undo Last Sort…") { m.undoLastSort() }
                                .help("Puts the files the last Sort into System Folders moved back where they were, with their old names.")
                        }
                        Button("Add to RetroArch Playlists") { m.addToRetroArch() }
                            .help("Adds every game here to RetroArch's playlist for its system.")
                        Button("Download Artwork…") { ArtworkDownload.shared.folder = m.folder; openWindow.library(.artwork) }
                            .help("Downloads each game's cover for ES-DE or for Batocera and RetroBat, and adds the games to their gamelist.xml with their names. Games need to be in a folder per system.")
                        Spacer()
                    }
                    .disabled(c.isRunning)
                }
            } header: { Text("Summary") }

            if !r.damaged.isEmpty {
                Section {
                    ForEach(r.damaged, id: \.url) { d in fileRow(d.url, detail: d.why) }
                } header: {
                    header("Damaged: \(r.damaged.count)", nil, action: ("Show in Finder", {
                        NSWorkspace.shared.activateFileViewerSelecting(r.damaged.map(\.url))
                    }))
                }
            }

            }

            if page == .collection { collection(r) }

            if page == .tidy {
            Section {
                if r.unconverted.isEmpty { Text("Everything here is converted.").foregroundStyle(.secondary) }
                ForEach(r.unconverted.prefix(200), id: \.self) { fileRow($0, detail: formatBytes(totalSize(Converter.sourceFiles(for: $0)))) }
                more(r.unconverted.count)
            } header: {
                header("Not converted yet: \(r.unconverted.count)", r.unconverted.isEmpty ? nil : formatBytes(r.unconvertedBytes),
                       action: r.unconverted.isEmpty || c.isRunning ? nil : ("Add All to Converter", {
                    c.add(r.unconverted); openWindow(id: "main")
                }))
            }

            Section {
                if r.leftovers.isEmpty { Text("No leftover originals.").foregroundStyle(.secondary) }
                ForEach(r.leftovers.prefix(200)) { item in
                    fileRow(item.source, detail: "\(formatBytes(item.bytes)) · has \(item.chds.count == 1 ? item.chds[0].lastPathComponent : "\(item.chds.count) CHDs")")
                }
                more(r.leftovers.count)
            } header: {
                header("Originals that already have CHDs: \(r.leftovers.count)", r.leftovers.isEmpty ? nil : formatBytes(r.leftoverBytes),
                       action: r.leftovers.isEmpty ? nil : ("Clean Up…", {
                    if let f = m.folder { Cleanup.shared.scan(f) }
                    openWindow.library(.cleanup)
                }))
            }

            Section {
                if r.missingDiscs.isEmpty { Text("No multi-disc games with a disc missing.").foregroundStyle(.secondary) }
                ForEach(r.missingDiscs) { set in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(set.name).lineLimit(1).truncationMode(.middle)
                        Text("Has disc \(set.have.map(String.init).joined(separator: ", ")); missing \(set.missing.map(String.init).joined(separator: ", "))\(set.fromRedump ? " (Redump lists \(set.expected))" : "") · \(set.dir.lastPathComponent)")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    .contextMenu { Button("Show in Finder") { NSWorkspace.shared.open(set.dir) } }
                }
            } header: { header("Multi-disc games with a disc missing: \(r.missingDiscs.count)", nil, action: nil) }
            }

            if page == .copies {
            Section {
                if r.identical.isEmpty { Text("No identical copies.").foregroundStyle(.secondary) }
                ForEach(r.identical.prefix(200)) { g in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(g.why.prefix(1).uppercased() + g.why.dropFirst() + " · could free \(formatBytes(g.extraBytes))")
                            .font(.caption).foregroundStyle(.orange)
                        ForEach(g.files, id: \.self) { f in
                            fileRow(f, detail: formatBytes(totalSize([f])))
                        }
                    }
                }
                more(r.identical.count)
            } header: {
                header("Identical copies: \(r.identical.count)", r.identical.isEmpty ? nil : "could free \(formatBytes(r.identicalBytes))",
                       action: r.identical.isEmpty ? nil : ("Move Extra Copies to Trash…", { m.moveExtraCopiesToTrash() }))
            }

            Section {
                if r.versions.isEmpty { Text("No game is here in more than one version.").foregroundStyle(.secondary) }
                ForEach(r.versions.prefix(200)) { v in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(v.title).fontWeight(.medium)
                        ForEach(v.files, id: \.self) { f in
                            fileRow(f, detail: formatBytes(totalSize(Converter.sourceFiles(for: f))))
                        }
                    }
                }
                more(r.versions.count)
            } header: {
                header("Games in several versions: \(r.versions.count)", nil, action: nil)
            }
            }

            if page == .tidy {
            Section {
                if !r.patchesFolderOn {
                    Text("Choose a patches folder in Settings to see which of your games have a patch waiting.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if r.patchOffers.isEmpty {
                    Text("No patches in your patches folder for games here (or their patched CHDs already exist).").foregroundStyle(.secondary)
                }
                ForEach(r.patchOffers) { offer in
                    fileRow(offer.game, title: offer.name + ".chd",
                            detail: "from \(offer.game.lastPathComponent) with \(offer.patch.member.map { "\(offer.patch.url.lastPathComponent) → \(($0 as NSString).lastPathComponent)" } ?? offer.patch.name)")
                }
            } header: {
                header("Patches available: \(r.patchOffers.count)", nil, action: r.patchOffers.isEmpty || c.isRunning ? nil : ("Convert Patched Versions", {
                    for offer in r.patchOffers {
                        c.add([offer.game])
                        if let job = c.jobs.last(where: { $0.url.standardizedFileURL == offer.game.standardizedFileURL }) {
                            c.setPatch(offer.patch.url, member: offer.patch.member, for: job.id)
                        }
                    }
                    openWindow(id: "main")
                }))
            }

            Section {
                if r.needsPlaylist.isEmpty { Text("Every multi-disc game has a playlist.").foregroundStyle(.secondary) }
                ForEach(r.needsPlaylist) { set in
                    fileRow(set.discs[0], title: set.name + ".m3u",
                            detail: "\(set.discs.count) discs · \(set.dir.lastPathComponent)")
                }
            } header: {
                header("Multi-disc games without a playlist: \(r.needsPlaylist.count)", nil,
                       action: r.needsPlaylist.isEmpty ? nil : ("Make Playlists", { m.makePlaylists() }))
            }

            Section {
                if !r.libCryptListed {
                    Text("Some PAL PlayStation games have copy protection (LibCrypt) that a CHD can't hold, so emulators need a .sbi file next to it. Redump's .sbi files come with the PlayStation DAT, or download them now.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if r.missingSBI.isEmpty {
                    Text("Every LibCrypt-protected game has its .sbi file.").foregroundStyle(.secondary)
                } else {
                    Text("These PAL games have copy protection (LibCrypt) that a CHD can't hold. Without a .sbi file next to the CHD, emulators can't get past it, and the game stops working, sometimes hours in.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(r.missingSBI) { s in
                    fileRow(s.chd, title: s.chd.deletingPathExtension().lastPathComponent + ".sbi", detail: "from Redump")
                }
            } header: {
                header("PlayStation games missing their LibCrypt file: \(r.missingSBI.count)", nil,
                       action: !r.libCryptListed ? ("Download from Redump", { m.downloadLibCrypt() })
                           : r.missingSBI.isEmpty ? nil : ("Add .sbi Files", { m.addLibCryptFiles() }))
            }
            }

            if page == .overview {
            Section {
                if redump.index.isEmpty {
                    Text("Load Redump DATs in Settings to check your CHDs.").font(.caption).foregroundStyle(.secondary)
                } else {
                    row("Match Redump", "\(r.redumpMatched)")
                    row("Don't match", "\(r.redumpNotMatching.count)")
                    row("Not checked yet (or changed since)", "\(r.redumpUnchecked.count)")
                    ForEach(r.redumpNotMatching.prefix(200), id: \.self) { fileRow($0, detail: "partial or no match") }
                    more(r.redumpNotMatching.count)
                }
            } header: {
                header("Redump", nil, action: r.redumpUnchecked.isEmpty || redump.index.isEmpty ? nil : ("Check \(r.redumpUnchecked.count) Unchecked…", {
                    CHDCheck.shared.add(r.redumpUnchecked); openWindow.library(.redump)
                }))
            }
            }
        }
    }

    /// Each system's games against Redump's list, with the missing ones (filterable).
    @ViewBuilder private func collection(_ r: LibraryReport) -> some View {
        Section {
            if redump.index.isEmpty {
                Text("Load Redump DATs in Settings to see how much of each system's list you have.").font(.caption).foregroundStyle(.secondary)
            } else if r.completeness.isEmpty {
                Text("No game here is named as in Redump or matched to it yet. Check your games against Redump, or rename them to their Redump names, and they'll count here.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Every game in Redump's list counts, all regions, demos and betas included, and each disc on its own. A game counts as yours when it matches Redump or is named exactly as in Redump.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Filter missing games, e.g. “USA” or “Final Fantasy”", text: $missingFilter)
                    .textFieldStyle(.roundedBorder)
                if !covers.enabled {
                    HStack {
                        Text("Show the covers of the games you have? They're downloaded from libretro's thumbnail collection, once each.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Show Covers") { covers.enabled = true }
                    }
                }
                ForEach(r.completeness) { c in
                    let words = missingFilter.lowercased().split(separator: " ").map(String.init)
                    let shown = words.isEmpty ? c.missing : c.missing.filter { g in let l = g.lowercased(); return words.allSatisfy { l.contains($0) } }
                    DisclosureGroup {
                        if covers.enabled, let system = Systems.byID(c.id), !c.have.isEmpty {
                            Text("You have").font(.caption).foregroundStyle(.secondary)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 12, alignment: .top)], alignment: .leading, spacing: 12) {
                                ForEach(c.have.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.prefix(300), id: \.self) { g in
                                    VStack(spacing: 4) {
                                        CoverThumb(system: system, name: g, size: 88)
                                        Text(LibraryReport.plainTitle(g)).font(.caption2).lineLimit(2).multilineTextAlignment(.center)
                                    }
                                    .help(g)
                                    .contextMenu { if let f = c.have[g] { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([f]) } } }
                                }
                            }
                            more(c.have.count, limit: 300)
                            Text("Missing").font(.caption).foregroundStyle(.secondary)
                        }
                        if shown.isEmpty { Text(c.missing.isEmpty ? "You have all of them." : "No missing game matches the filter.").foregroundStyle(.secondary) }
                        ForEach(shown.prefix(300), id: \.self) { Text($0).lineLimit(1).truncationMode(.middle) }
                        more(shown.count, limit: 300)
                    } label: {
                        HStack {
                            Text(c.name)
                            Spacer()
                            ProgressView(value: Double(c.have.count), total: Double(max(c.total, 1))).frame(width: 90)
                            Text("\(c.have.count.formatted()) of \(c.total.formatted())").foregroundStyle(.secondary).monospacedDigit()
                                .frame(minWidth: 110, alignment: .trailing)
                        }
                    }
                }
            }
        } header: {
            header("Collection against Redump", nil, action: r.completeness.isEmpty ? nil : ("Save Have/Missing List…", { exportCollection(r) }))
        }
    }

    private func exportCollection(_ r: LibraryReport) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "Collection – \(m.folder?.lastPathComponent ?? "Games").csv"
        panel.canCreateDirectories = true
        let done: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            do { try r.collectionCSV().write(to: url, atomically: true, encoding: .utf8); m.message = "Saved \(url.lastPathComponent)." }
            catch { m.message = "Couldn't save the list: \(error.localizedDescription)" }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack { Text(label); Spacer(); Text(value).foregroundStyle(.secondary).monospacedDigit() }
    }

    private func header(_ title: String, _ size: String?, action: (String, () -> Void)?) -> some View {
        HStack {
            Text(title)
            if let size { Text(size).foregroundStyle(.secondary) }
            Spacer()
            if let action { Button(action.0, action: action.1).textCase(nil) }
        }
    }

    private func fileRow(_ url: URL, title: String? = nil, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title ?? url.lastPathComponent).lineLimit(1).truncationMode(.middle)
            Text(detail + " · " + url.deletingLastPathComponent().lastPathComponent).font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle)
        }
        .contextMenu { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
    }

    @ViewBuilder private func more(_ count: Int, limit: Int = 200) -> some View {
        if count > limit { Text("…and \(count - limit) more").font(.caption).foregroundStyle(.secondary) }
    }

    /// Saves the report as CSV (for Numbers or Excel) or plain text.
    private func export(_ r: LibraryReport, csv: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [csv ? .commaSeparatedText : .plainText]
        panel.nameFieldStringValue = "Library Report – \(m.folder?.lastPathComponent ?? "Games").\(csv ? "csv" : "txt")"
        panel.canCreateDirectories = true
        let done: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            do { try (csv ? r.csv() : r.text(folder: m.folder)).write(to: url, atomically: true, encoding: .utf8); m.message = "Saved \(url.lastPathComponent)." }
            catch { m.message = "Couldn't save the report: \(error.localizedDescription)" }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "Scan"
        panel.message = "Choose a folder of games to report on (subfolders are included)"
        let done: (NSApplication.ModalResponse) -> Void = { if $0 == .OK, let url = panel.url { m.scan(url) } }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }
}
