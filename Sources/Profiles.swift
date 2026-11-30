// Device profiles: one click sets the options a device or emulator setup needs (the format, folders per system,
// playlists, verify), and offers to copy finished games straight to it. And a running total of what
// Converterator has converted and saved, shown in the Library's Overview.
import Foundation

enum DeviceProfile: String, CaseIterable, Identifiable {
    case steamDeck, batocera, retroArch, pspPlayStation, pspGames, ps2, xbox, archive
    var id: String { rawValue }

    var label: String {
        switch self {
        case .steamDeck: return "Steam Deck (EmuDeck)"
        case .batocera: return "Batocera, Knulli, ROCKNIX or RetroBat"
        case .retroArch: return "RetroArch on this Mac"
        case .pspPlayStation: return "PSP: PlayStation games"
        case .pspGames: return "PSP: PSP games"
        case .ps2: return "PS2 with Open PS2 Loader"
        case .xbox: return "Xbox (xemu or a modded Xbox)"
        case .archive: return "An archive of my discs"
        }
    }

    /// The name on the button once chosen.
    var shortLabel: String {
        switch self {
        case .steamDeck: return "Steam Deck"
        case .batocera: return "Batocera"
        case .retroArch: return "RetroArch"
        case .pspPlayStation: return "PSP (PlayStation)"
        case .pspGames: return "PSP"
        case .ps2: return "PS2 (OPL)"
        case .xbox: return "Xbox"
        case .archive: return "Archive"
        }
    }

    /// What it sets, one line each, for the confirmation.
    var changes: [String] {
        switch self {
        case .steamDeck, .batocera:
            return ["Make: CHD (RVZ for GameCube and Wii)",
                    "Sort into a folder per system, named as \(self == .steamDeck ? "ES-DE" : "Batocera") names them (psx, ps2, saturn…)",
                    "Make .m3u playlists for multi-disc games", "Verify after writing"]
        case .retroArch:
            return ["Make: CHD (RVZ for GameCube and Wii)", "Sort into a folder per system (PlayStation, Saturn…)",
                    "Make .m3u playlists for multi-disc games", "Add converted games to RetroArch's playlists", "Verify after writing"]
        case .pspPlayStation:
            return ["Make: PBP (PlayStation games only)", "Each in its own folder as EBOOT.PBP, ready for PSP/GAME"]
        case .pspGames:
            return ["Make: CSO (for a PSP with custom firmware)", "Verify after writing"]
        case .ps2:
            return ["Make: ZSO (Open PS2 Loader reads it)", "Verify after writing",
                    "Library → Download Artwork puts covers in OPL's ART folder"]
        case .xbox:
            return ["Make: XISO", "Verify after writing"]
        case .archive:
            return ["Make: CHD (RVZ for GameCube and Wii)", "Sort into a folder per system (PlayStation, Saturn…)",
                    "Make .m3u playlists for multi-disc games", "Verify after writing", "Keep the originals (Move to Trash off)",
                    "Don't add games to RetroArch's playlists"]
        }
    }

    /// Where on the device finished games go, if copying them there makes sense.
    var copyHint: String? {
        switch self {
        case .steamDeck: return "the SD card's Emulation/roms folder"
        case .batocera: return "the device's roms folder (the share's roms, or roms on its SD card)"
        case .pspPlayStation: return "PSP/GAME on the memory stick"
        case .pspGames: return "the ISO folder on the memory stick"
        case .ps2: return "the DVD folder on your Open PS2 Loader drive"
        case .retroArch, .xbox, .archive: return nil
        }
    }

    /// Which frontend Download Artwork is for.
    var frontend: Frontend? {
        switch self {
        case .steamDeck: return .esde
        case .batocera: return .batocera
        case .ps2: return .opl
        default: return nil
        }
    }

    @MainActor func apply(to c: Converter) {
        switch self {
        case .steamDeck, .batocera, .retroArch, .archive:
            c.outputFormat = .chd
            c.organizeBySystem = true
            c.systemFolderStyle = (self == .steamDeck || self == .batocera) ? .esde : .readable
            c.makeM3U = true
            c.verify = true
            c.isoMode = .automatic
            c.retroArchPlaylists = self == .retroArch   // (RetroArch's playlists on this Mac are no use to a device)
            if self == .archive { c.trashSources = false }
        case .pspPlayStation:
            c.outputFormat = .pbp
            c.pbpFolders = true
            c.organizeBySystem = false
        case .pspGames:
            c.outputFormat = .cso
            c.csoFormat = .cso
            c.organizeBySystem = false
            c.verify = true
        case .ps2:
            c.outputFormat = .cso
            c.csoFormat = .zso
            c.organizeBySystem = false
            c.verify = true
        case .xbox:
            c.outputFormat = .xiso
            c.verify = true
        }
        c.overwrite = false
        if let f = frontend { ArtworkDownload.shared.frontend = f }
    }

    /// Whether the current options are what this profile sets.
    @MainActor func matches(_ c: Converter) -> Bool {
        switch self {
        case .steamDeck, .batocera, .retroArch, .archive:
            let style: SystemFolderStyle = (self == .steamDeck || self == .batocera) ? .esde : .readable
            guard c.outputFormat == .chd, c.organizeBySystem, c.systemFolderStyle == style, c.makeM3U, c.verify else { return false }
            if self == .retroArch { return c.retroArchPlaylists }
            if self == .steamDeck || self == .batocera { return ArtworkDownload.shared.frontend == frontend }
            return !c.trashSources && !c.retroArchPlaylists
        case .pspPlayStation: return c.outputFormat == .pbp && c.pbpFolders
        case .pspGames: return c.outputFormat == .cso && c.csoFormat == .cso && c.verify
        case .ps2: return c.outputFormat == .cso && c.csoFormat == .zso && c.verify
        case .xbox: return c.outputFormat == .xiso && c.verify
        }
    }

    /// The profile the current options match, if any.
    @MainActor static func current(_ c: Converter) -> DeviceProfile? { allCases.first { $0.matches(c) } }
}

// MARK: - Running total

/// What Converterator has converted, kept across launches (`stats.json` in the app's data folder).
struct LifetimeStats: Codable, Equatable, Sendable {
    var games = 0
    var bytesIn = 0.0
    var bytesOut = 0.0
    var since = Date()

    var saved: Double { max(0, bytesIn - bytesOut) }

    nonisolated static var file: URL { AppPaths.dataDir.appendingPathComponent("stats.json") }

    nonisolated static func load() -> LifetimeStats? {
        guard let d = try? Data(contentsOf: file) else { return nil }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(LifetimeStats.self, from: d)
    }

    /// Adds one converted game.
    nonisolated static func record(bytesIn: Double, bytesOut: Double) {
        var s = load() ?? LifetimeStats()
        s.games += 1; s.bytesIn += bytesIn; s.bytesOut += bytesOut
        try? FileManager.default.createDirectory(at: AppPaths.dataDir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = .prettyPrinted
        try? enc.encode(s).write(to: file, options: .atomic)
    }

    /// "Converterator has converted 412 games since November 2026, saving 186 GB (38%)."
    var sentence: String {
        let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("MMMM yyyy")
        var s = "Converterator has converted \(games) game\(games == 1 ? "" : "s") since \(f.string(from: since))"
        if saved > 0, bytesIn > 0 { s += ", saving \(formatBytes(saved)) (\(Int((saved / bytesIn * 100).rounded()))%)" }
        return s + "."
    }
}
