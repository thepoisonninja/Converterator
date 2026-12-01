// Library → Download Artwork: box art and game lists for ES-DE, Batocera and RetroBat (see Frontends.swift), and
// covers for Open PS2 Loader (see OPL.swift).
import Foundation
#if canImport(Combine)
import Combine
#endif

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
