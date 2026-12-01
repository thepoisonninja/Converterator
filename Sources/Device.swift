// "Copy finished games to:" an SD card, a Steam Deck share or any folder, after each game is converted.
import Foundation

extension Converter {
    /// Where `file` goes on the device: in the same system folder it's in here, when games are sorted that way.
    nonisolated static func deviceDestination(for file: URL, in device: URL) -> URL {
        let parent = file.deletingLastPathComponent().lastPathComponent
        let dir = Systems.folderNames.contains(parent) ? device.appendingPathComponent(parent, isDirectory: true) : device
        return dir.appendingPathComponent(file.lastPathComponent)
    }

    /// Copies a finished game's files (CHDs, RVZ, playlist, PBP…) to the device folder, skipping ones already
    /// there at the same size. Returns a few words for the job's summary, or nil when copying is off.
    func copyToDevice(_ files: [URL], id: UUID?) async -> String? {
        guard let device = copyDestination, !files.isEmpty else { return nil }
        let fm = FileManager.default
        let place = DiskSpace.volumeName(device)
        guard fm.fileExists(atPath: device.path) else {
            append("  not copied: \(device.path) isn't there (is the card or drive connected?)")
            return "not copied: \(place) isn't connected"
        }
        let pairs = files.filter { fm.fileExists(atPath: $0.path) }.map { ($0, Converter.deviceDestination(for: $0, in: device)) }
        var todo = pairs.filter { totalSize([$0.1]) != totalSize([$0.0]) }
        // FAT32 (most USB sticks and SD cards) can't hold a file over 4 GiB. A PS2 game going to an Open PS2
        // Loader drive is split into the 1 GiB pieces OPL reads instead; anything else is left, saying why,
        // rather than failing halfway.
        var split: [(file: URL, id: String, size: UInt64)] = []
        let oplRoot = OPL.root(for: device)
        if DiskSpace.isFAT(device) {
            for (from, _) in todo {
                guard let why = DiskSpace.fatProblem(from, size: totalSize([from]), place: place) else { continue }
                if OPL.isDrive(device), ["iso", "zso"].contains(from.pathExtension.lowercased()) {
                    guard let id = OPL.gameID(from), let size = DiscReader(from)?.size else {
                        append("  not copied: \(from.lastPathComponent) is too big for FAT32, and its PS2 disc ID couldn't be read to split it for Open PS2 Loader.")
                        return "not copied: too big for \(place) (FAT32)"
                    }
                    split.append((from, id, size))
                    continue
                }
                append("  not copied: " + why)
                return "not copied: too big for \(place) (FAT32)"
            }
            todo.removeAll { p in split.contains { $0.file == p.0 } }
            split.removeAll { OPL.hasSplit(id: $0.id, size: $0.size, in: oplRoot) }
        }
        if todo.isEmpty && split.isEmpty {
            append("  already on \(place)")
            return "already on \(place)"
        }
        let needed = todo.reduce(0.0) { $0 + totalSize([$1.0]) - totalSize([$1.1]) } + split.reduce(0.0) { $0 + Double($1.size) }
        if let free = DiskSpace.free(at: device), free < needed + DiskSpace.margin {
            append("  not copied: \(place) has \(formatBytes(free)) free and this needs \(formatBytes(needed))")
            return "not copied: not enough space on \(place)"
        }
        if let id { update(id) { $0.detail = "Copying to \(place)…"; $0.progress = nil } }
        let plain = todo
        let failure: String? = await Task.detached {
            for (from, to) in plain {
                do {
                    try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
                    // Copy under a temporary name, then rename: an unplugged card never ends up with half a game.
                    let partial = to.deletingLastPathComponent().appendingPathComponent(".converterator-partial-" + to.lastPathComponent)
                    try? fm.removeItem(at: partial)
                    try fm.copyItem(at: from, to: partial)
                    if fm.fileExists(atPath: to.path) { try fm.removeItem(at: to) }
                    try fm.moveItem(at: partial, to: to)
                } catch {
                    return "\(from.lastPathComponent): \(error.localizedDescription)"
                }
            }
            return nil
        }.value
        if let failure {
            append("  couldn't copy to \(place): \(failure)")
            return "not copied to \(place)"
        }
        for s in split {
            let label = "Copying to \(place) in pieces"
            let stop = StopFlag()
            let result: Result<OPL.SplitGame, OPL.SplitFailure> = await Task.detached {
                do {
                    return .success(try OPL.writeSplit(s.file, to: oplRoot, id: s.id, progress: { p in
                        guard let id else { return }
                        Task { @MainActor in
                            if self.cancelRequested { stop.set() }
                            self.update(id) { $0.progress = p; $0.detail = "\(label) — \(Int(p * 100))%" }
                        }
                    }, cancelled: { stop.isSet }))
                } catch let e as OPL.SplitFailure { return .failure(e) } catch { return .failure(.init(message: error.localizedDescription)) }
            }.value
            if let id { update(id) { $0.progress = nil } }
            switch result {
            case .success(let g):
                append("  copied \(s.file.lastPathComponent) to \(oplRoot.path) as \(g.parts) pieces of up to 1 GB, listed in ul.cfg as “\(g.name)”: FAT32 can't hold a file over 4.29 GB, and Open PS2 Loader reads a game split this way")
            case .failure(let e):
                append("  couldn't copy \(s.file.lastPathComponent) to \(place): \(e.message)")
                return "not copied to \(place)"
            }
        }
        if todo.isEmpty { return "copied to \(place) in pieces for Open PS2 Loader" }
        append("  copied \(todo.count == 1 ? todo[0].0.lastPathComponent : "\(todo.count) files") to \(device.path)")
        return "copied to \(place)"
    }
}
