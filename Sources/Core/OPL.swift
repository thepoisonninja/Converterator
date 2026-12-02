// Open PS2 Loader: covers for its ART folder, named by each disc's ID (read from SYSTEM.CNF inside the ISO or
// ZSO), and the 4 GB limit of FAT32 drives, which OPL's USB drives often are.
import Foundation
#if canImport(Compression)
import Compression
#endif
#if canImport(ImageIO)
import ImageIO
import UniformTypeIdentifiers
#endif

/// Reads an ISO's bytes from a plain ISO, or from a CSO or ZSO (compressed in blocks, with an index of where each
/// block starts; CSO blocks are Deflate, ZSO blocks LZ4).
final class DiscReader {
    enum Kind { case plain, cso, zso }
    let kind: Kind
    /// The disc's size in bytes (an ISO's own size, or what a CSO/ZSO unpacks to).
    private(set) var size: UInt64 = 0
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
            size = (try? h.seekToEnd()) ?? 0
            return
        }
        kind = head[0] == 0x43 ? .cso : .zso
        let total = DiscImages.le64(head, 8)
        size = UInt64(total)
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
            #if canImport(Compression)
            data = [UInt8](repeating: 0, count: blockSize)
            let algorithm = kind == .cso ? COMPRESSION_ZLIB : COMPRESSION_LZ4_RAW   // (Apple's ZLIB is raw Deflate)
            let got = data.withUnsafeMutableBufferPointer { dst in
                raw.withUnsafeBufferPointer { src in
                    compression_decode_buffer(dst.baseAddress!, blockSize, src.baseAddress!, raw.count, nil, algorithm)
                }
            }
            guard got > 0 else { return nil }
            data.removeSubrange(got...)
            #else
            guard let d = kind == .cso ? Inflate.decode(raw, limit: blockSize) : LZ4.decode(raw, limit: blockSize), !d.isEmpty else { return nil }
            data = d
            #endif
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
        #if !canImport(ImageIO)
        return nil   // (not on Linux yet)
        #else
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
        #endif
    }

    /// Gives each game on an OPL drive its cover in ART (`<ID>_COV.jpg`), keeping covers already there: the ISOs
    /// and ZSOs in DVD and CD, and the games split into pieces (listed in ul.cfg).
    nonisolated static func add(folder: URL, fetch: FrontendMedia.Fetch = FrontendMedia.download,
                                progress: @escaping @Sendable (Int, Int) -> Void = { _, _ in },
                                cancelled: @escaping @Sendable () -> Bool = { false }) async -> FrontendMedia.Outcome {
        var out = FrontendMedia.Outcome()
        let root = root(for: folder), art = artFolder(root)
        // Each game: what to call it, the title to look its cover up by, and its disc (or, when split, its ID).
        let items: [(label: String, title: String, disc: URL?, id: String?)] =
            games(in: root).map { ($0.lastPathComponent, title($0), $0, nil) }
            + splitGames(in: root).map { ($0.name, $0.name, nil, $0.id) }
        out.games = items.count
        guard let ps2 = Systems.byID("ps2") else { return out }
        var done = Set<String>()
        for (n, item) in items.enumerated() {
            if cancelled() { out.cancelled = true; break }
            progress(n, items.count)
            guard let id = item.id ?? item.disc.flatMap(gameID) else { out.noID.append(item.label); continue }
            if hasCover(id, in: art) || done.contains(id) { out.alreadyHad += 1; continue }
            guard let png = await FrontendMedia.cover(system: ps2, lookup: item.title, fetch: fetch),
                  let jpeg = coverJPEG(png) else { out.notFound.append(item.label); continue }
            do {
                try FileManager.default.createDirectory(at: art, withIntermediateDirectories: true)
                try jpeg.write(to: art.appendingPathComponent("\(id)_COV.jpg"), options: .atomic)
                out.downloaded += 1
                done.insert(id)
            } catch { out.errors.append("Couldn't save \(id)_COV.jpg: \(error.localizedDescription)") }
        }
        progress(items.count, items.count)
        return out
    }
}

// MARK: - Split games (OPL's "ul" format)

/// FAT32 can't hold a file of 4 GiB, so OPL also reads a game cut into 1 GiB pieces at the drive's top level:
/// `ul.<checksum of its name>.<ID>.00`, `.01`…, each game listed in `ul.cfg` (64 bytes per game). It's the format
/// USBExtreme and USBUtil made, and OPL still reads it from USB drives and network shares (see OPL's
/// src/supportbase.c and include/supportbase.h).
extension OPL {
    nonisolated static let pieceSize: UInt64 = 1 << 30   // (OPL's network driver expects exactly this: 0x80000 sectors)
    nonisolated static let dvdMedia: UInt8 = 0x14, cdMedia: UInt8 = 0x12

    struct SplitGame: Equatable, Sendable { var name: String; var id: String; var parts: Int; var media: UInt8 }

    /// OPL's checksum of a game's name, as in its piece file names (USBA_crc32 in OPL's src/system.c: a table built
    /// back to front, run over the name and the 0 after it).
    nonisolated static func ulCRC(_ name: String) -> UInt32 {
        var table = [UInt32](repeating: 0, count: 256), crc: UInt32 = 0
        for t in 0..<256 {
            crc = UInt32(t) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? crc << 1 : (crc << 1) ^ 0x04C1_1DB7 }
            table[255 - t] = crc
        }
        for b in Array(name.utf8.prefix(32)) + [0] { crc = table[Int(b ^ UInt8(crc >> 24))] ^ (crc << 8) }
        return crc
    }

    /// "ul.C45A5E1D.SCUS_973.28.00"
    nonisolated static func pieceName(name: String, id: String, part: Int) -> String {
        "ul." + String(format: "%08X", ulCRC(name)) + ".\(id)." + String(format: "%02x", part)
    }

    /// A name for `ul.cfg`: plain ASCII (OPL can't take others in its checksum), at most 32 characters, losing
    /// the region and other brackets first when it's too long.
    nonisolated static func splitName(_ title: String, id: String) -> String {
        var s = title.applyingTransform(.toLatin, reverse: false) ?? title
        s = s.applyingTransform(.stripDiacritics, reverse: false) ?? s
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter { $0.value >= 0x20 && $0.value < 0x7F }))
        s = s.components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")
        while s.count > 32, let r = s.range(of: #"\s*[(\[][^()\[\]]*[)\]]\s*$"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        s = String(s.prefix(32)).trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? id : s
    }

    nonisolated static func ulConfig(_ root: URL) -> URL {
        let existing = ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
            .first { $0.lastPathComponent.lowercased() == "ul.cfg" }
        return existing ?? root.appendingPathComponent("ul.cfg")
    }

    /// The 64-byte records of `ul.cfg`, as they are.
    nonisolated static func ulRecords(_ root: URL) -> [Data] {
        guard let d = try? Data(contentsOf: ulConfig(root)) else { return [] }
        return stride(from: 0, to: d.count - 63, by: 64).map { d.subdata(in: $0..<($0 + 64)) }
    }

    nonisolated static func splitGame(record r: Data) -> SplitGame {
        let b = [UInt8](r)
        func text(_ range: Range<Int>) -> String { String(decoding: b[range].prefix { $0 != 0 }, as: UTF8.self) }
        return SplitGame(name: text(0..<32), id: text(35..<47), parts: Int(b[47]), media: b[48])
    }

    nonisolated static func record(_ g: SplitGame) -> Data {
        var b = [UInt8](repeating: 0, count: 64)
        for (i, c) in g.name.utf8.prefix(32).enumerated() { b[i] = c }
        for (i, c) in "ul.".utf8.enumerated() { b[32 + i] = c }
        for (i, c) in g.id.utf8.prefix(12).enumerated() { b[35 + i] = c }
        b[47] = UInt8(g.parts); b[48] = g.media; b[53] = 0x08   // (0x08: "always", in every ul.cfg)
        return Data(b)
    }

    /// The split games listed on a drive.
    nonisolated static func splitGames(in root: URL) -> [SplitGame] {
        ulRecords(root).map(splitGame(record:)).filter { !$0.id.isEmpty && $0.parts > 0 }
    }

    /// The files a split game's pieces are in.
    nonisolated static func pieces(of g: SplitGame, in root: URL) -> [URL] {
        (0..<g.parts).map { root.appendingPathComponent(pieceName(name: g.name, id: g.id, part: $0)) }
    }

    /// Whether the drive already has this game split, whole, at this size.
    nonisolated static func hasSplit(id: String, size: UInt64, in root: URL) -> Bool {
        splitGames(in: root).contains { g in
            g.id == id && pieces(of: g, in: root).reduce(UInt64(0)) { $0 + DiscImages.fileSize($1) } == size
        }
    }

    /// Whether a folder is on an OPL drive: its DVD or CD folder, or the top folder with those (or a ul.cfg) in it.
    nonisolated static func isDrive(_ folder: URL) -> Bool {
        if ["DVD", "CD"].contains(folder.lastPathComponent.uppercased()) { return true }
        let names = Set(((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).map { $0.uppercased() })
        return !names.isDisjoint(with: ["DVD", "CD", "UL.CFG"])
    }

    struct SplitFailure: Error { let message: String }

    /// Writes a PS2 game (an ISO, or a ZSO unpacked on the way) to an OPL drive in 1 GiB pieces and lists it in
    /// `ul.cfg`, replacing an earlier copy of the same disc. The pieces are written under temporary names and
    /// `ul.cfg` changed last, so a drive unplugged halfway never lists half a game.
    @discardableResult
    nonisolated static func writeSplit(_ file: URL, to root: URL, id: String, name: String? = nil, pieceSize: UInt64 = pieceSize,
                                       progress: (Double) -> Void = { _ in }, cancelled: () -> Bool = { false }) throws -> SplitGame {
        let fm = FileManager.default
        guard let reader = DiscReader(file), reader.size > 0 else { throw SplitFailure(message: "Couldn't read \(file.lastPathComponent)") }
        let size = reader.size
        let parts = Int((size + pieceSize - 1) / pieceSize)
        guard parts <= 255 else { throw SplitFailure(message: "\(file.lastPathComponent) is too big for OPL's split format") }
        let game = SplitGame(name: splitName(name ?? title(file), id: id), id: id, parts: parts,
                             media: size > 900_000_000 ? dvdMedia : cdMedia)
        let finals = pieces(of: game, in: root)
        let partials = finals.map { root.appendingPathComponent(".converterator-partial-" + $0.lastPathComponent) }
        var done = false
        defer { if !done { for p in partials { try? fm.removeItem(at: p) } } }

        let chunk = 8 << 20
        var written: UInt64 = 0
        for (n, partial) in partials.enumerated() {
            try? fm.removeItem(at: partial)
            guard fm.createFile(atPath: partial.path, contents: nil), let out = try? FileHandle(forWritingTo: partial) else {
                throw SplitFailure(message: "Couldn't create \(finals[n].lastPathComponent) on the drive")
            }
            defer { try? out.close() }
            let end = min(size, UInt64(n + 1) * pieceSize)
            while written < end {
                if cancelled() { throw SplitFailure(message: "Cancelled") }
                let bytes = reader.read(written, Int(min(UInt64(chunk), end - written)))
                guard !bytes.isEmpty else { throw SplitFailure(message: "Couldn't read \(file.lastPathComponent) past \(formatBytes(Double(written)))") }
                try out.write(contentsOf: bytes)
                written += UInt64(bytes.count)
                progress(Double(written) / Double(size))
            }
            try out.synchronize()
        }

        // An earlier copy of this disc goes (its pieces may be named after another name).
        let records = ulRecords(root)
        for r in records { let g = splitGame(record: r); if g.id == id { for p in pieces(of: g, in: root) { try? fm.removeItem(at: p) } } }
        for (partial, final) in zip(partials, finals) {
            try? fm.removeItem(at: final)
            try fm.moveItem(at: partial, to: final)
        }
        var cfg = Data()
        for r in records where splitGame(record: r).id != id { cfg.append(r) }
        cfg.append(record(game))
        let config = ulConfig(root), tmp = root.appendingPathComponent(".converterator-partial-ul.cfg")
        try cfg.write(to: tmp)
        try? fm.removeItem(at: config)
        try fm.moveItem(at: tmp, to: config)
        done = true
        return game
    }
}

// MARK: - FAT32's 4 GB limit

extension DiskSpace {
    /// FAT32 can't hold a file this big (4 GiB, 4.29 GB) or bigger. (The tests lower it.)
    nonisolated(unsafe) static var fatLimit = 4_294_967_296.0

    /// Says a result can't be saved on the FAT32 drive `folder` is on: its size, or nil when it's only known to
    /// have reached the limit (a tool stopped there).
    nonisolated static func fatMessage(_ name: String, size: Double?, at folder: URL) -> String {
        "\(name) \(size.map { "is \(formatBytes($0))" } ?? "came out over 4.29 GB"), and \(volumeName(folder)) is formatted FAT32, "
            + "which can't hold a file over 4.29 GB. Set Save to: a folder on your Mac or an exFAT drive instead."
    }

    /// Whether a tool that failed while writing `file` stopped because it reached FAT32's limit: it `said` "File
    /// too large" (chdman then deletes what it wrote), or what it left is as big as FAT32 allows.
    nonisolated static func reachedFATLimit(_ file: URL, said: Bool = false) -> Bool {
        isFAT(file.deletingLastPathComponent()) && (said || Double(DiscImages.fileSize(file)) >= fatLimit * 0.98)
    }
    /// The error a tool prints when a file can't grow any more (macOS's message for EFBIG).
    nonisolated static func saysTooLarge(_ line: String) -> Bool { line.localizedCaseInsensitiveContains("file too large") }

    /// Whether a folder is on a FAT drive (FAT32, as most USB sticks and SD cards come formatted).
    nonisolated static func isFAT(_ url: URL) -> Bool {
        if let fatOverride { return fatOverride(url) }
        guard let fs = fileSystem(url) else { return false }
        return ["msdos", "vfat"].contains(fs.name)   // (a Mac says msdos, Linux vfat)
    }
    /// Lets the tests pretend a folder is on a FAT32 drive.
    nonisolated(unsafe) static var fatOverride: (@Sendable (URL) -> Bool)?

    /// Why a file can't go on a FAT32 drive, or nil if it fits.
    nonisolated static func fatProblem(_ file: URL, size: Double, place: String) -> String? {
        guard size >= fatLimit else { return nil }
        let opl = ["iso", "zso"].contains(file.pathExtension.lowercased())
        return "\(file.lastPathComponent) is \(formatBytes(size)), and \(place) is formatted FAT32, which can't hold a file over 4.29 GB. "
            + (opl ? "For a PS2 game, choose the DVD folder of your Open PS2 Loader drive in Copy to:, and it's split into the 1 GB pieces OPL reads. Or reformat the drive as exFAT (newer versions of Open PS2 Loader read exFAT drives)."
                   : "Reformat it as exFAT if your device reads that.")
    }
}
