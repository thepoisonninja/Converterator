// Open PS2 Loader: covers for its ART folder, named by each disc's ID (read from SYSTEM.CNF inside the ISO or
// ZSO), and the 4 GB limit of FAT32 drives, which OPL's USB drives often are.
import Foundation
import Compression
import ImageIO
import UniformTypeIdentifiers

/// Reads an ISO's bytes from a plain ISO, or from a CSO or ZSO (compressed in blocks, with an index of where each
/// block starts; CSO blocks are Deflate, ZSO blocks LZ4).
final class DiscReader {
    enum Kind { case plain, cso, zso }
    let kind: Kind
    private let h: FileHandle
    private var blockSize = 2048, shift: UInt64 = 0
    private var index: [UInt32] = []
    private var cached: (block: Int, data: [UInt8])?

    init?(_ url: URL) {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        self.h = h
        let head = [UInt8]((try? h.read(upToCount: 24)) ?? Data())
        guard head.count == 24, [Array("CISO".utf8), Array("ZISO".utf8)].contains(Array(head[0..<4])) else {
            kind = .plain
            return
        }
        kind = head[0] == 0x43 ? .cso : .zso
        let total = DiscImages.le64(head, 8)
        blockSize = DiscImages.le32(head, 16)
        shift = UInt64(head[21])
        guard head[20] <= 1, blockSize >= 2048, blockSize <= 1 << 20, total > 0 else { try? h.close(); return nil }   // (CSO v2 isn't read)
        let blocks = Int((total + UInt64(blockSize) - 1) / UInt64(blockSize))
        guard (try? h.seek(toOffset: 24)) != nil, let d = try? h.read(upToCount: (blocks + 1) * 4), d.count == (blocks + 1) * 4 else {
            try? h.close(); return nil
        }
        let b = [UInt8](d)
        index = (0...blocks).map { UInt32(truncatingIfNeeded: DiscImages.le32(b, $0 * 4)) }
    }

    deinit { try? h.close() }

    /// `count` bytes of the disc from `offset` (fewer at the end of it, or none if it can't be read).
    func read(_ offset: UInt64, _ count: Int) -> [UInt8] {
        if kind == .plain {
            guard (try? h.seek(toOffset: offset)) != nil, let d = try? h.read(upToCount: count) else { return [] }
            return [UInt8](d)
        }
        var out: [UInt8] = [], pos = offset
        while out.count < count {
            let n = Int(pos / UInt64(blockSize)), within = Int(pos % UInt64(blockSize))
            guard let data = block(n), within < data.count else { break }
            let take = min(count - out.count, data.count - within)
            out += data[within..<(within + take)]
            pos += UInt64(take)
        }
        return out
    }

    private func block(_ n: Int) -> [UInt8]? {
        if let c = cached, c.block == n { return c.data }
        guard n + 1 < index.count else { return nil }
        let plain = index[n] & 0x8000_0000 != 0
        let start = UInt64(index[n] & 0x7FFF_FFFF) << shift, end = UInt64(index[n + 1] & 0x7FFF_FFFF) << shift
        guard end > start, end - start <= UInt64(blockSize) * 2,
              (try? h.seek(toOffset: start)) != nil, let d = try? h.read(upToCount: Int(end - start)) else { return nil }
        let raw = [UInt8](d)
        var data: [UInt8]
        if plain {
            data = Array(raw.prefix(blockSize))
        } else {
            data = [UInt8](repeating: 0, count: blockSize)
            let algorithm = kind == .cso ? COMPRESSION_ZLIB : COMPRESSION_LZ4_RAW   // (Apple's ZLIB is raw Deflate)
            let got = data.withUnsafeMutableBufferPointer { dst in
                raw.withUnsafeBufferPointer { src in
                    compression_decode_buffer(dst.baseAddress!, blockSize, src.baseAddress!, raw.count, nil, algorithm)
                }
            }
            guard got > 0 else { return nil }
            data.removeSubrange(got...)
        }
        cached = (n, data)
        return data
    }
}

enum OPL {
    /// A PS2 disc's ID from its SYSTEM.CNF ("SLUS_200.62"), in an ISO, CSO or ZSO.
    nonisolated static func gameID(_ url: URL) -> String? {
        guard let r = DiscReader(url) else { return nil }
        guard let e = Converter.isoRootEntries(read: r.read)["SYSTEM.CNF"], e.size > 0, e.size < 64 * 1024 else { return nil }
        return gameID(systemCNF: String(decoding: r.read(e.lba * 2048, e.size), as: UTF8.self))
    }

    /// "BOOT2 = cdrom0:\SLUS_200.62;1" → "SLUS_200.62".
    nonisolated static func gameID(systemCNF text: String) -> String? {
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.uppercased().hasPrefix("BOOT2"), let eq = line.firstIndex(of: "=") else { continue }
            var name = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if let i = name.lastIndex(where: { "\\:/".contains($0) }) { name = String(name[name.index(after: i)...]) }
            if let semi = name.firstIndex(of: ";") { name = String(name[..<semi]) }
            name = name.trimmingCharacters(in: .whitespaces).uppercased()
            return name.range(of: #"^[A-Z]{4}[_-][0-9]{3}\.[0-9]{2}$"#, options: .regularExpression) != nil ? name : nil
        }
        return nil
    }

    /// The drive's top folder (the one with DVD and CD in it), when its DVD or CD folder was chosen instead.
    nonisolated static func root(for folder: URL) -> URL {
        ["DVD", "CD"].contains(folder.lastPathComponent.uppercased()) ? folder.deletingLastPathComponent() : folder
    }

    /// The games OPL lists: ISOs and ZSOs in the DVD and CD folders.
    nonisolated static func games(in root: URL) -> [URL] {
        let fm = FileManager.default
        let dirs = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .filter { ["DVD", "CD"].contains($0.lastPathComponent.uppercased()) }
        return dirs.flatMap { (try? fm.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [] }
            .filter { ["iso", "zso"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// The ART folder (whatever its case on the drive).
    nonisolated static func artFolder(_ root: URL) -> URL {
        let existing = ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .first { $0.lastPathComponent.uppercased() == "ART" }
        return existing ?? root.appendingPathComponent("ART", isDirectory: true)
    }

    /// Whether the ART folder already has a cover for this ID (OPL reads JPEG or PNG).
    nonisolated static func hasCover(_ id: String, in art: URL) -> Bool {
        let names = Set(((try? FileManager.default.contentsOfDirectory(atPath: art.path)) ?? []).map { $0.uppercased() })
        return names.contains("\(id)_COV.JPG") || names.contains("\(id)_COV.PNG")
    }

    /// The game's title from its file name; old OPL names start with the ID ("SLUS_200.62.Gran Turismo 4.iso").
    nonisolated static func title(_ file: URL) -> String {
        var name = file.deletingPathExtension().lastPathComponent
        if let r = name.range(of: #"^[A-Za-z]{4}[_-][0-9]{3}\.[0-9]{2}\."#, options: .regularExpression) { name.removeSubrange(r) }
        return name
    }

    /// A cover as OPL wants it: a 140 × 200 JPEG (bigger pictures slow it down and use up the PS2's memory).
    nonisolated static func coverJPEG(_ picture: Data, width: Int = 140, height: Int = 200) -> Data? {
        guard let src = CGImageSourceCreateWithData(picture as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, scaled, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    /// Gives each game on an OPL drive its cover in ART (`<ID>_COV.jpg`), keeping covers already there.
    nonisolated static func add(folder: URL, fetch: FrontendMedia.Fetch = FrontendMedia.download,
                                progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in },
                                cancelled: @escaping @Sendable () -> Bool = { false }) async -> FrontendMedia.Outcome {
        var out = FrontendMedia.Outcome()
        let root = root(for: folder), art = artFolder(root)
        let games = games(in: root)
        out.games = games.count
        guard let ps2 = Systems.byID("ps2") else { return out }
        var done = Set<String>()
        for (n, game) in games.enumerated() {
            if cancelled() { out.cancelled = true; break }
            progress(n, games.count)
            guard let id = gameID(game) else { out.noID.append(game.lastPathComponent); continue }
            if hasCover(id, in: art) || done.contains(id) { out.alreadyHad += 1; continue }
            guard let png = await FrontendMedia.cover(system: ps2, lookup: title(game), fetch: fetch),
                  let jpeg = coverJPEG(png) else { out.notFound.append(game.lastPathComponent); continue }
            do {
                try FileManager.default.createDirectory(at: art, withIntermediateDirectories: true)
                try jpeg.write(to: art.appendingPathComponent("\(id)_COV.jpg"), options: .atomic)
                out.downloaded += 1
                done.insert(id)
            } catch { out.errors.append("Couldn't save \(id)_COV.jpg: \(error.localizedDescription)") }
        }
        progress(games.count, games.count)
        return out
    }
}

// MARK: - FAT32's 4 GB limit

extension DiskSpace {
    /// FAT32 can't hold a file this big (4 GiB, 4.29 GB) or bigger.
    nonisolated static let fatLimit = 4_294_967_296.0

    /// Whether a folder is on a FAT drive (FAT32, as most USB sticks and SD cards come formatted).
    nonisolated static func isFAT(_ url: URL) -> Bool {
        if let fatOverride { return fatOverride(url) }
        var st = statfs()
        guard statfs(existing(url).path, &st) == 0 else { return false }
        let type = withUnsafeBytes(of: st.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return type == "msdos"
    }
    /// Lets the tests pretend a folder is on a FAT32 drive.
    nonisolated(unsafe) static var fatOverride: (@Sendable (URL) -> Bool)?

    /// Why a file can't go on a FAT32 drive, or nil if it fits.
    nonisolated static func fatProblem(_ file: URL, size: Double, place: String) -> String? {
        guard size >= fatLimit else { return nil }
        let opl = ["iso", "zso"].contains(file.pathExtension.lowercased())
        return "\(file.lastPathComponent) is \(formatBytes(size)), and \(place) is formatted FAT32, which can't hold a file over 4.29 GB. "
            + (opl ? "Reformat it as exFAT (newer versions of Open PS2 Loader read exFAT drives), or use the PS2's hard drive or a network share."
                   : "Reformat it as exFAT if your device reads that.")
    }
}
