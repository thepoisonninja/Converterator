// Make: XISO for Xbox. An original Xbox disc image (a Redump dump is 7–8 GB, much of it a video partition and
// filler) is rewritten with only the game's own files, packed together: the "XISO" that xemu and modded Xboxes
// read. Done here in Swift rather than with another tool: the Xbox's file system (XDVDFS) is simple, and each
// folder's table is copied exactly as it is, with only the new places of its files written in, so the folder
// tree the Xbox searches stays the one on the disc.
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

enum XISO {
    nonisolated static let sectorSize = 2048
    /// Where the game's file system starts in a Redump dump (after the video partition); an XISO starts at 0.
    nonisolated static let redumpOffset: UInt64 = 0x18300000
    nonisolated static let magic = Array("MICROSOFT*XBOX*MEDIA".utf8)

    struct Failure: Error, Sendable { let message: String }

    /// Where the Xbox file system starts in this image, if it's an Xbox disc.
    nonisolated static func gameOffset(_ url: URL) -> UInt64? {
        for base: UInt64 in [0, redumpOffset] where Systems.read(url, at: base + 0x10000, 20) == magic { return base }
        return nil
    }

    /// One entry of a folder's table: where it is in the table (to write its new place into), and what it is.
    struct Entry: Sendable {
        let offset: Int
        let name: String
        let sector: UInt32
        let size: UInt32
        let isFolder: Bool
    }

    nonisolated static func le16(_ d: [UInt8], _ i: Int) -> Int { Int(d[i]) | Int(d[i + 1]) << 8 }
    nonisolated static func le32(_ d: [UInt8], _ i: Int) -> UInt32 {
        UInt32(d[i]) | UInt32(d[i + 1]) << 8 | UInt32(d[i + 2]) << 16 | UInt32(d[i + 3]) << 24
    }
    nonisolated static func putLE32(_ d: inout [UInt8], _ i: Int, _ v: UInt32) {
        for k in 0..<4 { d[i + k] = UInt8(truncatingIfNeeded: v >> (8 * UInt32(k))) }
    }

    /// The entries of a folder's table. They form a binary tree (each entry gives the places of the ones
    /// before and after it, in 4-byte steps), walked from the first. An empty folder's table is all 0xFF.
    nonisolated static func entries(of table: [UInt8]) throws -> [Entry] {
        guard table.count >= 14, !(table[0] == 0xFF && table[1] == 0xFF && table[2] == 0xFF && table[3] == 0xFF) else { return [] }
        var result: [Entry] = []
        var todo = [0], seen = Set<Int>()
        while let o = todo.popLast() {
            guard seen.insert(o).inserted else { continue }
            guard o + 14 <= table.count else { throw Failure(message: "A folder's table in the image is damaged") }
            let left = le16(table, o), right = le16(table, o + 2)
            let n = Int(table[o + 13])
            guard n > 0, o + 14 + n <= table.count else { throw Failure(message: "A folder's table in the image is damaged") }
            let name = String(bytes: table[(o + 14)..<(o + 14 + n)], encoding: .isoLatin1) ?? "?"
            result.append(Entry(offset: o, name: name, sector: le32(table, o + 4), size: le32(table, o + 8),
                                isFolder: table[o + 12] & 0x10 != 0))
            for next in [left, right] where next != 0 && next != 0xFFFF { todo.append(next * 4) }
        }
        return result.sorted { $0.offset < $1.offset }
    }

    /// Reads an Xbox image's file system.
    final class Image {
        let handle: FileHandle
        let base: UInt64
        let length: UInt64
        private(set) var volume: [UInt8] = []   // the volume descriptor (sector 32)

        init(_ url: URL) throws {
            guard let base = XISO.gameOffset(url) else {
                throw Failure(message: "Not an original Xbox disc image")
            }
            guard let h = try? FileHandle(forReadingFrom: url.resolvingSymlinksInPath()) else {
                throw Failure(message: "Can't open the image")
            }
            handle = h
            self.base = base
            length = ((try? h.seekToEnd()) ?? 0)
            volume = try read(sector: 32, count: XISO.sectorSize)
        }
        deinit { try? handle.close() }

        var rootSector: UInt32 { XISO.le32(volume, 0x14) }
        var rootSize: UInt32 { XISO.le32(volume, 0x18) }

        func read(sector: UInt32, count: Int) throws -> [UInt8] {
            let at = base + UInt64(sector) * UInt64(XISO.sectorSize)
            guard at + UInt64(count) <= length else {
                throw Failure(message: "The image is cut short (a file in it reaches past its end). It may be an incomplete download.")
            }
            try handle.seek(toOffset: at)
            let d = try handle.read(upToCount: count) ?? Data()
            guard d.count == count else { throw Failure(message: "Couldn't read the image") }
            return [UInt8](d)
        }

        /// Every folder table (root first) and file, with the path of each.
        func walk() throws -> (folders: [(path: String, sector: UInt32, size: UInt32, table: [UInt8])],
                                files: [(path: String, folder: Int, entry: Entry)]) {
            var folders: [(path: String, sector: UInt32, size: UInt32, table: [UInt8])] = []
            var files: [(path: String, folder: Int, entry: Entry)] = []
            var todo: [(path: String, sector: UInt32, size: UInt32)] = [("", rootSector, rootSize)]
            var seen = Set<UInt32>()
            while !todo.isEmpty {
                let f = todo.removeFirst()
                guard seen.insert(f.sector).inserted else { continue }
                guard f.size < 64 << 20 else { throw Failure(message: "A folder's table in the image is damaged") }
                let table = try read(sector: f.sector, count: Int(f.size))
                let index = folders.count
                folders.append((f.path, f.sector, f.size, table))
                for e in try XISO.entries(of: table) {
                    let path = f.path.isEmpty ? e.name : f.path + "/" + e.name
                    if e.isFolder {
                        if e.size > 0 { todo.append((path, e.sector, e.size)) }
                    } else {
                        files.append((path, index, e))
                    }
                }
            }
            return (folders, files)
        }

        /// SHA-1 of each file, by path.
        func fileHashes(progress: (Double) -> Void = { _ in }, cancelled: () -> Bool = { false }) throws -> [String: String] {
            let (_, files) = try walk()
            let total = max(1, files.reduce(0.0) { $0 + Double($1.entry.size) })
            var done = 0.0, result: [String: String] = [:]
            for f in files.sorted(by: { $0.entry.sector < $1.entry.sector }) {
                var sha = Insecure.SHA1()
                var left = Int(f.entry.size), sector = f.entry.sector
                while left > 0 {
                    if cancelled() { throw Failure(message: "Cancelled") }
                    let n = min(left, 4 << 20)
                    sha.update(data: try read(sector: sector, count: n))
                    sector += UInt32(n / XISO.sectorSize); left -= n; done += Double(n)
                    progress(done / total)
                }
                result[f.path] = sha.finalize().map { String(format: "%02x", $0) }.joined()
            }
            return result
        }
    }

    struct Result: Sendable {
        let files: Int
        let bytes: UInt64
        let hashes: [String: String]   // SHA-1 of each file as read from the original, by path
    }

    /// Writes `src` (a Redump dump or an XISO) as a packed XISO at `dst`: 32 empty sectors, the volume
    /// descriptor, every folder table, then every file, each starting on a new sector, padded at the end to a
    /// multiple of 64 KB (as other XISO tools do).
    nonisolated static func rewrite(_ src: URL, to dst: URL, progress: (Double) -> Void = { _ in },
                                    cancelled: () -> Bool = { false }) throws -> Result {
        let img = try Image(src)
        let (folders, files) = try img.walk()
        func sectors(_ size: UInt32) -> UInt32 { (size + UInt32(sectorSize) - 1) / UInt32(sectorSize) }

        // New places: folder tables first, then files in the order they're on the disc (so it's read straight through).
        var next: UInt32 = 33
        var folderAt: [UInt32: UInt32] = [:]
        for f in folders { folderAt[f.sector] = next; next += max(1, sectors(f.size)) }
        let order = files.indices.sorted { files[$0].entry.sector < files[$1].entry.sector }
        var fileAt: [Int: UInt32] = [:]
        for i in order where files[i].entry.size > 0 { fileAt[i] = next; next += sectors(files[i].entry.size) }

        var tables = folders.map(\.table)
        for (fi, f) in folders.enumerated() {
            for e in try entries(of: f.table) where e.isFolder {
                putLE32(&tables[fi], e.offset + 4, e.size > 0 ? folderAt[e.sector] ?? 0 : 0)
            }
        }
        for (i, f) in files.enumerated() { putLE32(&tables[f.folder], f.entry.offset + 4, fileAt[i] ?? 0) }

        let fm = FileManager.default
        try? fm.removeItem(at: dst)
        guard fm.createFile(atPath: dst.path, contents: nil), let out = try? FileHandle(forWritingTo: dst) else {
            throw Failure(message: "Can't write \(dst.lastPathComponent)")
        }
        defer { try? out.close() }
        func pad(to boundary: Int, with byte: UInt8, written: Int) throws {
            let r = written % boundary
            if r != 0 { try out.write(contentsOf: Data(repeating: byte, count: boundary - r)) }
        }
        try out.write(contentsOf: Data(count: 32 * sectorSize))
        var volume = img.volume
        putLE32(&volume, 0x14, folderAt[img.rootSector] ?? 33)
        try out.write(contentsOf: Data(volume))
        for t in tables {
            try out.write(contentsOf: Data(t))
            try pad(to: sectorSize, with: 0xFF, written: t.isEmpty ? 0 : t.count)
            if t.isEmpty { try out.write(contentsOf: Data(repeating: 0xFF, count: sectorSize)) }
        }

        let total = max(1, files.reduce(0.0) { $0 + Double($1.entry.size) })
        var done = 0.0, bytes: UInt64 = 0, hashes: [String: String] = [:]
        for i in order {
            let f = files[i]
            var sha = Insecure.SHA1()
            var left = Int(f.entry.size), sector = f.entry.sector
            while left > 0 {
                if cancelled() { throw Failure(message: "Cancelled") }
                let n = min(left, 4 << 20)
                let chunk = try img.read(sector: sector, count: n)
                sha.update(data: chunk)
                try out.write(contentsOf: Data(chunk))
                sector += UInt32(n / sectorSize); left -= n; done += Double(n)
                progress(done / total)
            }
            try pad(to: sectorSize, with: 0, written: Int(f.entry.size))
            bytes += UInt64(f.entry.size)
            hashes[f.path] = sha.finalize().map { String(format: "%02x", $0) }.joined()
        }
        let written = Int(try out.offset())
        try pad(to: 0x10000, with: 0, written: written)
        return Result(files: files.count, bytes: bytes, hashes: hashes)
    }
}

extension Converter {
    /// The XISO's name: next to the original (or in Save to:), as `<game>.iso`, or `<game>.xiso.iso` when that
    /// would be the original itself.
    nonisolated static func xisoOutput(for src: URL, name: String, in dir: URL) -> URL {
        let plain = dir.appendingPathComponent(name + ".iso")
        return Systems.pathKey(plain) == Systems.pathKey(src) ? dir.appendingPathComponent(name + ".xiso.iso") : plain
    }

    func makeXISO(index: Int) async {
        let job = jobs[index]
        let id = job.id
        let fm = FileManager.default
        let src = job.url
        func fail(_ msg: String) {
            update(id) { $0.state = .failed; $0.detail = msg; $0.progress = nil; $0.timed = false }
            append("✗ \(src.lastPathComponent): \(msg)")
        }
        update(id) { $0.state = .working; $0.detail = "Starting…"; $0.progress = nil; $0.fraction = 0; $0.timed = true }
        append("▶ \(src.lastPathComponent) → XISO")
        guard fm.fileExists(atPath: src.path) else {
            return fail("Can't find the file. If it's on an external drive, connect it, then use Clear → Retry Failed.")
        }
        let work = fm.temporaryDirectory.appendingPathComponent("converterator-xiso-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)

        // The image to rewrite: as it is, patched, or unpacked from a CHD or an archive first.
        let ext = src.pathExtension.lowercased()
        var iso = src
        var firstPatch: URL?
        if job.patch != nil {
            update(id) { $0.detail = "Applying \(job.patch!.lastPathComponent)…" }
            switch await patchedDisc(job, work: work) {
            case .success(let r): iso = r.disc; firstPatch = r.firstPatch
            case .failure(let e): return fail(e.message)
            }
        } else if ext == "chd" {
            update(id) { $0.detail = "Unpacking the CHD…" }
            guard let chdman else { return fail("chdman is missing") }
            switch await Converter.unpackCHD(src, into: work.appendingPathComponent("unpacked"), chdman: chdman) {
            case .success(let d): iso = d
            case .failure(let e): return fail(e.message)
            }
        } else if Converter.archiveExtensions.contains(ext) {
            update(id) { $0.detail = "Unpacking \(ext)…" }
            if let err = await unpackArchive(src, to: work.appendingPathComponent("unpacked")) { return fail(err) }
            guard let d = Converter.gamesInFolder(work.appendingPathComponent("unpacked"))
                .first(where: { $0.pathExtension.lowercased() == "iso" && XISO.gameOffset($0) != nil }) else {
                return fail("No Xbox disc image inside the archive")
            }
            iso = d
        }
        if cancelRequested { return fail("Cancelled") }
        guard iso.pathExtension.lowercased() == "iso", XISO.gameOffset(iso) != nil else {
            return fail("Not an original Xbox game. XISO is only for Xbox disc images (.iso).")
        }

        let name = job.patchedName ?? Converter.gameName(src).replacingOccurrences(of: ".xiso", with: "")
        var outDir = outputDir ?? src.deletingLastPathComponent()
        if organizeBySystem, let system = Systems.byID("xbox") {
            outDir = outDir.appendingPathComponent(systemFolderName(system), isDirectory: true)
        }
        do { try fm.createDirectory(at: outDir, withIntermediateDirectories: true) }
        catch { return fail("Can't create folder: \(error.localizedDescription)") }
        let out = Converter.xisoOutput(for: src, name: name, in: outDir)
        let inSize = totalSize([iso])

        func finish(_ summary: String, outSize: Double) async {
            var summary = summary
            if let note = await copyToDevice([out], id: id) { summary += " · " + note }
            update(id) {
                $0.state = .done; $0.detail = summary; $0.progress = nil; $0.timed = true; $0.outputs = [out]
                $0.bytesIn = inSize; $0.bytesOut = outSize
            }
            append("✓ \(summary)")
        }
        if fm.fileExists(atPath: out.path) && !overwrite {
            return await finish("\(out.lastPathComponent) · already existed", outSize: totalSize([out]))
        }
        // An XISO is never bigger than the game partition of the original.
        if let p = DiskSpace.problem(needs: inSize - Double(XISO.gameOffset(iso) ?? 0), at: outDir) { return fail(p) }

        final class Stop: @unchecked Sendable {
            let lock = NSLock(); var value = false
            func set() { lock.lock(); value = true; lock.unlock() }
            var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        }
        let stop = Stop()
        let partial = outDir.appendingPathComponent(".converterator-partial-\(out.lastPathComponent)")
        update(id) { $0.detail = "Making \(out.lastPathComponent)…"; $0.progress = 0 }
        let source = iso
        let made: Swift.Result<XISO.Result, XISO.Failure> = await Task.detached {
            do {
                return .success(try XISO.rewrite(source, to: partial, progress: { p in
                    Task { @MainActor in
                        if self.cancelRequested { stop.set() }
                        self.update(id) { $0.progress = p; $0.fraction = p; $0.detail = "Making XISO — \(Int(p * 100))%" }
                    }
                }, cancelled: { stop.isSet }))
            } catch let e as XISO.Failure {
                return .failure(e)
            } catch {
                return .failure(XISO.Failure(message: error.localizedDescription))
            }
        }.value
        if cancelRequested { try? fm.removeItem(at: partial); return fail("Cancelled") }
        let result: XISO.Result
        switch made {
        case .success(let r): result = r
        case .failure(let e):
            let full = DiskSpace.reachedFATLimit(partial, said: DiskSpace.saysTooLarge(e.message))
            try? fm.removeItem(at: partial)
            return fail(full ? DiskSpace.fatMessage(out.lastPathComponent, size: nil, at: outDir) : e.message)
        }

        // Verify: every file read back from the XISO must be exactly the one on the original.
        var verified = false
        if verify {
            update(id) { $0.detail = "Verifying…"; $0.progress = 0 }
            let check: [String: String]? = await Task.detached {
                guard let img = try? XISO.Image(partial) else { return nil }
                return try? img.fileHashes(progress: { p in
                    Task { @MainActor in
                        if self.cancelRequested { stop.set() }
                        self.update(id) { $0.progress = p; $0.detail = "Verifying — \(Int(p * 100))%" }
                    }
                }, cancelled: { stop.isSet })
            }.value
            if cancelRequested { try? fm.removeItem(at: partial); return fail("Cancelled") }
            guard check == result.hashes else {
                try? fm.removeItem(at: partial)
                return fail("The XISO didn't match the original's files when checked, so it was deleted")
            }
            verified = true
        }
        do {
            if fm.fileExists(atPath: out.path) { try fm.removeItem(at: out) }
            try fm.moveItem(at: partial, to: out)
        } catch {
            try? fm.removeItem(at: partial)
            return fail("Couldn't save \(out.lastPathComponent): \(error.localizedDescription)")
        }

        let outSize = totalSize([out])
        var summary = "\(out.lastPathComponent) · \(result.files) files · " + Converter.describeSaving(input: inSize, output: outSize)
        if let firstPatch { summary += " · patched with \(firstPatch.lastPathComponent)" }
        if verified { summary += " · verified" }
        await finish(summary, outSize: outSize)
    }
}
