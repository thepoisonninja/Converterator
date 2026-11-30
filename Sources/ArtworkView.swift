// Library → Download Artwork: box art and game lists for ES-DE, Batocera and RetroBat (see Frontends.swift), and
// covers for Open PS2 Loader (see OPL.swift).
import SwiftUI
import AppKit

@MainActor
final class ArtworkDownload: ObservableObject {
    static let shared = ArtworkDownload()

    /// The folder of games (system folders inside it); starts as the Library Report's folder.
    @Published var folder: URL?
    /// The Open PS2 Loader drive (kept apart: it's a USB drive or share, not the ROMs folder).
    @Published var oplFolder: URL? {
        didSet { UserDefaults.standard.set(oplFolder, forKey: "oplFolder") }
    }
    @Published var frontend: Frontend {
        didSet { UserDefaults.standard.set(frontend.rawValue, forKey: "artworkFrontend") }
    }
    /// ES-DE's downloaded_media folder chosen by hand (an EmuDeck card's or ES-DE's own is found by itself).
    @Published var chosenMedia: URL? {
        didSet { UserDefaults.standard.set(chosenMedia, forKey: "esdeMediaFolder") }
    }
    @Published private(set) var progress: (done: Int, total: Int)?
    @Published var message = ""
    private var stopFlag = StopFlag()

    init() {
        frontend = Frontend(rawValue: UserDefaults.standard.string(forKey: "artworkFrontend") ?? "") ?? .esde
        chosenMedia = UserDefaults.standard.url(forKey: "esdeMediaFolder")
        oplFolder = UserDefaults.standard.url(forKey: "oplFolder")
    }

    /// The games folder for the chosen frontend.
    var gamesFolder: URL? { frontend == .opl ? oplFolder : folder }

    var isRunning: Bool { progress != nil }

    /// Where ES-DE's covers would go for the chosen folder, if known.
    var esdeMedia: URL? { folder.flatMap { FrontendMedia.esdeMediaFolder(for: $0, chosen: chosenMedia) } ?? chosenMedia }

    func start() {
        guard let folder = gamesFolder, !isRunning else { return }
        let frontend = frontend
        let media = frontend == .esde ? esdeMedia : nil
        if frontend == .esde && media == nil {
            message = "Choose ES-DE's downloaded_media folder first."
            return
        }
        let index = RedumpDB.shared.index, checked = RedumpCache.all()
        let stop = StopFlag(); stopFlag = stop
        progress = (0, 0)
        message = ""
        Task {
            let o = await FrontendMedia.add(folder: folder, frontend: frontend, esdeMedia: media, index: index, checked: checked,
                                            progress: { done, total in Task { @MainActor in if self.progress != nil { self.progress = (done, total) } } },
                                            cancelled: { stop.isSet })
            progress = nil
            var text = FrontendMedia.describe(o, frontend: frontend)
            if frontend == .esde, let media { text += " Covers are in \(media.path(percentEncoded: false))." }
            if frontend == .opl, o.downloaded > 0 { text += " Covers are in \(OPL.artFolder(OPL.root(for: folder)).path(percentEncoded: false))." }
            message = text
        }
    }

    func stop() { stopFlag.set() }
}

struct ArtworkView: View {
    @ObservedObject private var a = ArtworkDownload.shared
    @ObservedObject private var library = Library.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(a.frontend == .opl
                 ? "Downloads each PS2 game's cover from libretro's thumbnail collection (the one RetroArch uses) into Open PS2 Loader's ART folder. Covers are found by each game's file name, so name games as in Redump first (“Gran Turismo 4 (USA).zso”). Covers you already have are kept."
                 : "Downloads each game's cover from libretro's thumbnail collection (the one RetroArch uses) and adds the games to your frontend's game list with their names. Covers are found by each game's Redump name, so check games against Redump or name them as in Redump first. Covers and game list entries you already have are kept.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 12) {
                GridRow {
                    Text("Games:").gridColumnAlignment(.trailing)
                    HStack {
                        Text(a.gamesFolder?.path(percentEncoded: false) ?? (a.frontend == .opl
                             ? "Choose your Open PS2 Loader drive: the folder with DVD and CD in it."
                             : "Choose your ROMs folder, with a folder per system inside (psx, PlayStation…)."))
                            .foregroundStyle(a.gamesFolder == nil ? .secondary : .primary).lineLimit(1).truncationMode(.head)
                        Spacer()
                        Button("Choose…") { choose(media: false) }
                    }
                }
                GridRow {
                    Text("For:")
                    Picker("", selection: $a.frontend) {
                        ForEach(Frontend.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                GridRow(alignment: .top) {
                    Text("Covers go in:")
                    VStack(alignment: .leading, spacing: 4) {
                        if a.frontend == .esde {
                            HStack {
                                Text(a.esdeMedia?.path(percentEncoded: false) ?? "ES-DE's downloaded_media folder wasn't found. Choose it.")
                                    .foregroundStyle(a.esdeMedia == nil ? .orange : .primary).lineLimit(1).truncationMode(.head)
                                Spacer()
                                Button("Choose…") { choose(media: true) }
                            }
                            Text("downloaded_media/<system>/covers. On an EmuDeck card it's Emulation/tools/downloaded_media, found by itself. ES-DE's own game lists get the names when they're on this Mac.")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        } else if a.frontend == .opl {
                            Text("The ART folder on the drive, named by each disc's ID as OPL expects (SLUS_200.62_COV.jpg), at the size OPL shows them (140 × 200). Games are the ISOs and ZSOs in the DVD and CD folders.")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("An images folder in each system folder, and each system folder's gamelist.xml gets the names and covers. The discs of a multi-disc game are hidden behind its .m3u.")
                                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            HStack {
                if let p = a.progress {
                    ProgressView(value: Double(p.done), total: Double(max(p.total, 1))).frame(maxWidth: 260)
                    Text(p.total == 0 ? "Looking for games…" : "\(p.done) of \(p.total)…").monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop") { a.stop() }
                } else {
                    Spacer()
                    Button("Download Artwork") { a.start() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                        .disabled(a.gamesFolder == nil || (a.frontend == .esde && a.esdeMedia == nil))
                }
            }
            if !a.message.isEmpty {
                Text(a.message).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        .padding(20)
        .frame(minWidth: 600, minHeight: 440, alignment: .topLeading)
        .onAppear { if a.folder == nil { a.folder = library.folder } }
    }

    private func choose(media: Bool) {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = media
        p.prompt = "Choose"
        p.message = media ? "Choose ES-DE's downloaded_media folder (in ES-DE's folder, or Emulation/tools on an EmuDeck card)."
                          : a.frontend == .opl ? "Choose your Open PS2 Loader drive or folder: the one with DVD and CD in it."
                          : "Choose your folder of games, with a folder per system inside."
        let done: (NSApplication.ModalResponse) -> Void = { r in
            guard r == .OK, let u = p.url else { return }
            if media { a.chosenMedia = u } else if a.frontend == .opl { a.oplFolder = u } else { a.folder = u }
            a.message = ""
        }
        if let w = NSApp.keyWindow { p.beginSheetModal(for: w, completionHandler: done) } else { done(p.runModal()) }
    }
}
