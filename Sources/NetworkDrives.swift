// Games on a network drive (a NAS, a shared folder): each game is copied to this Mac, converted and checked
// here, and the CHD copied back under a temporary name, then renamed. The game is read across the network once
// instead of three times (Redump check, compressing, verifying), never while a CHD is being written there, and
// a dropped connection can't leave half a CHD that looks finished.
import Foundation

extension DiskSpace {
    /// Whether a folder is on a network drive (SMB, AFP, NFS, WebDAV) rather than a disk of this Mac's.
    nonisolated static func isNetwork(_ url: URL) -> Bool {
        if let networkOverride { return networkOverride(url) }
        var st = statfs()
        guard statfs(existing(url).path, &st) == 0 else { return false }
        return st.f_flags & UInt32(MNT_LOCAL) == 0
    }
    /// Lets the tests pretend a folder is on a network drive.
    nonisolated(unsafe) static var networkOverride: (@Sendable (URL) -> Bool)?
}

extension Converter {
    /// Copies a file in 8 MB pieces, reporting how far it got, and stops (throwing) when `cancelled` says so.
    nonisolated static func copyFile(_ from: URL, to: URL, progress: (Double) -> Void = { _ in },
                                     cancelled: () -> Bool = { false }) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: to)
        let input = try FileHandle(forReadingFrom: from)
        defer { try? input.close() }
        guard fm.createFile(atPath: to.path, contents: nil) else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: to.path]) }
        let output = try FileHandle(forWritingTo: to)
        defer { try? output.close() }
        let total = max(1, Double(DiscImages.fileSize(from)))
        var done = 0.0
        while true {
            if cancelled() { throw CancellationError() }
            guard let chunk = try input.read(upToCount: 8 << 20), !chunk.isEmpty else { break }
            try output.write(contentsOf: chunk)
            done += Double(chunk.count)
            progress(done / total)
        }
        try output.synchronize()
        guard DiscImages.fileSize(to) == DiscImages.fileSize(from) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSLocalizedDescriptionKey: "\(to.lastPathComponent) came out a different size"])
        }
    }

    /// Copies files one after another (`pairs` of from → to), as one progress bar on the job.
    func copyFiles(_ pairs: [(URL, URL)], id: UUID, label: String) async -> String? {
        let sizes = pairs.map { totalSize([$0.0]) }, total = max(1, sizes.reduce(0, +))
        let stop = StopFlag()
        update(id) { $0.detail = label + "…"; $0.progress = 0 }
        let failure: String? = await Task.detached {
            var before = 0.0
            for (k, (from, to)) in pairs.enumerated() {
                do {
                    try Converter.copyFile(from, to: to, progress: { p in
                        let overall = (before + p * sizes[k]) / total
                        Task { @MainActor in
                            if self.cancelRequested { stop.set() }
                            self.update(id) { $0.progress = overall; $0.detail = "\(label) — \(Int(overall * 100))%" }
                        }
                    }, cancelled: { stop.isSet })
                } catch is CancellationError {
                    return "Cancelled"
                } catch {
                    return "Couldn't copy \(from.lastPathComponent): \(error.localizedDescription)"
                }
                before += sizes[k]
            }
            return nil
        }.value
        update(id) { $0.progress = nil }
        return cancelRequested ? "Cancelled" : failure
    }

    /// A game on a network drive, copied into `dir` on this Mac (with its track files, other archive parts and
    /// .sbi, in the same places relative to it). Returns the copy, or nil when it's read where it is: not on a
    /// network drive, or no room here (`extra` is what else needs room here: the CHD, temporary files).
    func copyHere(_ src: URL, into dir: URL, extra: Double, id: UUID) async -> Result<URL?, Failure> {
        guard DiskSpace.isNetwork(src) else { return .success(nil) }
        let files = Converter.sourceFiles(for: src) + Converter.companionFiles(for: src)
        let home = src.deletingLastPathComponent().standardizedFileURL.path + "/"
        let size = totalSize(files)
        if let p = DiskSpace.problem(needs: size + extra, at: dir) {
            append("  it's on a network drive, but there's no room to copy it to this Mac (\(p)), so it's read from there")
            return .success(nil)
        }
        let pairs = files.map { f -> (URL, URL) in
            let path = f.standardizedFileURL.path
            let rel = path.hasPrefix(home) ? String(path.dropFirst(home.count)) : f.lastPathComponent
            return (f, dir.appendingPathComponent(rel))
        }
        let place = DiskSpace.volumeName(src)
        if let err = await copyFiles(pairs, id: id, label: "Copying from \(place) to this Mac") { return .failure(Failure(message: err)) }
        append("  copied \(formatBytes(size)) from \(place) to this Mac to convert it here")
        return .success(dir.appendingPathComponent(String(src.standardizedFileURL.path.dropFirst(home.count))))
    }

    struct Failure: Error { let message: String }

    /// Puts a CHD made on this Mac in its place on the network drive: copied under a temporary name, then renamed.
    func putInPlace(_ made: URL, at out: URL, id: UUID) async -> String? {
        let fm = FileManager.default
        let partial = out.deletingLastPathComponent().appendingPathComponent(".converterator-partial-" + out.lastPathComponent)
        if let err = await copyFiles([(made, partial)], id: id, label: "Copying to \(DiskSpace.volumeName(out))") {
            try? fm.removeItem(at: partial)
            return err
        }
        do {
            if fm.fileExists(atPath: out.path) { try fm.removeItem(at: out) }
            try fm.moveItem(at: partial, to: out)
            try? fm.removeItem(at: made)
            return nil
        } catch {
            try? fm.removeItem(at: partial)
            return "Couldn't put \(out.lastPathComponent) in place: \(error.localizedDescription)"
        }
    }
}
