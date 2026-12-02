// LibCrypt: about 230 PAL PlayStation discs hide copy protection in their subchannel data, which a CHD (or a
// BIN/CUE) doesn't keep. Emulators (DuckStation, Beetle PSX, PCSX-ReARMed) read it instead from a .sbi file
// named like the game. Redump publishes the .sbi of every LibCrypt disc it knows; Converterator downloads that
// set with the PlayStation DAT and puts the right one next to each CHD. A CloneCD image's .sub holds the
// subchannel data itself, so a .sbi can be made from it.
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum LibCrypt {
    /// Redump's .sbi files, unpacked: `<Redump game name>.sbi`.
    nonisolated static var folder: URL { RedumpDB.storage.appendingPathComponent("LibCrypt", isDirectory: true) }
    nonisolated static let address = URL(string: "http://redump.org/sbi/psx/")!

    /// Redump's .sbi files by game name (lower-cased).
    nonisolated static func known(in dir: URL = folder) -> [String: URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var d: [String: URL] = [:]
        for f in files where f.pathExtension.lowercased() == "sbi" {
            d[f.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping.lowercased()] = f
        }
        return d
    }

    nonisolated static var isDownloaded: Bool { !known().isEmpty }

    /// Redump's .sbi for a game, by its Redump name.
    nonisolated static func file(for game: String, in known: [String: URL]) -> URL? {
        known[game.precomposedStringWithCanonicalMapping.lowercased()]
    }

    /// The name of the set last downloaded (it carries its date).
    nonisolated static var downloadedName: String? {
        try? String(contentsOf: folder.appendingPathComponent(".source"), encoding: .utf8)
    }

    /// Downloads Redump's set of .sbi files if it's different from ours. Returns its name when it was updated,
    /// nil when ours is current. Throws on network errors.
    @discardableResult
    nonisolated static func fetch(force: Bool = false) async throws -> String? {
        var head = URLRequest(url: address)
        head.httpMethod = "HEAD"
        head.timeoutInterval = 120   // redump.org is often slow
        let (_, headResponse) = try await URLSession.shared.data(for: head)
        guard let http = headResponse as? HTTPURLResponse, http.statusCode == 200 else { throw URLError(.badServerResponse) }
        let name = RedumpDB.fileName(fromDisposition: http.value(forHTTPHeaderField: "Content-Disposition")) ?? "LibCrypt.zip"
        if !force, isDownloaded, downloadedName == name { return nil }

        var get = URLRequest(url: address)
        get.timeoutInterval = 300
        let (tmp, response) = try await URLSession.shared.download(for: get)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        try install(zip: tmp, name: name)
        return name
    }

    /// Unpacks a downloaded set into `folder`, replacing the one there, if it really holds .sbi files.
    nonisolated static func install(zip: URL, name: String) throws {
        let fm = FileManager.default
        let unpacked = fm.temporaryDirectory.appendingPathComponent("converterator-sbi-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: unpacked) }
        try fm.createDirectory(at: unpacked, withIntermediateDirectories: true)
        guard Platform.unzip(zip, into: unpacked) else { throw URLError(.cannotParseResponse) }
        let files = (fm.enumerator(at: unpacked, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension.lowercased() == "sbi" && isSBI($0) }
        guard !files.isEmpty else { throw URLError(.cannotParseResponse) }
        let fresh = folder.deletingLastPathComponent().appendingPathComponent(".LibCrypt-new", isDirectory: true)
        try? fm.removeItem(at: fresh)
        try fm.createDirectory(at: fresh, withIntermediateDirectories: true)
        for f in files { try? fm.copyItem(at: f, to: fresh.appendingPathComponent(f.lastPathComponent)) }
        try name.write(to: fresh.appendingPathComponent(".source"), atomically: true, encoding: .utf8)
        try? fm.removeItem(at: folder)
        try fm.moveItem(at: fresh, to: folder)
    }

    nonisolated static func isSBI(_ f: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: f) else { return false }
        defer { try? h.close() }
        return (try? h.read(upToCount: 4)) == Data("SBI\0".utf8)
    }

    // MARK: Making a .sbi from subchannel data

    /// CRC-16 of a Q subchannel's first 10 bytes, as stored in its last 2 (inverted, big-endian).
    nonisolated static func qCRC(_ q: ArraySlice<UInt8>) -> UInt16 {
        var crc: UInt16 = 0
        for b in q {
            crc ^= UInt16(b) << 8
            for _ in 0..<8 { crc = crc & 0x8000 != 0 ? (crc << 1) ^ 0x1021 : crc << 1 }
        }
        return ~crc
    }

    nonisolated static func bcd(_ v: Int) -> UInt8 { UInt8((v / 10) << 4 | v % 10) }
    nonisolated static func fromBCD(_ b: UInt8) -> Int { Int(b >> 4) * 10 + Int(b & 0x0F) }
    /// An absolute address (0 = 00:00:00) as BCD minutes, seconds, frames.
    nonisolated static func msf(_ a: Int) -> [UInt8] { [bcd(a / 4500), bcd(a / 75 % 60), bcd(a % 75)] }
    nonisolated static func address(_ b: ArraySlice<UInt8>) -> Int {
        let i = b.startIndex
        return fromBCD(b[i]) * 4500 + fromBCD(b[i + 1]) * 75 + fromBCD(b[i + 2])
    }

    /// Whether a sector's Q subchannel (12 bytes) isn't what it should be there: a wrong checksum, or a position
    /// that isn't the sector's own. That's what LibCrypt does to a few dozen sectors. `index1` is each track's
    /// index 1 address.
    nonisolated static func isModified(_ q: ArraySlice<UInt8>, at a: Int, index1: [Int: Int]) -> Bool {
        let i = q.startIndex
        guard q.count >= 12, q[i] & 0x0F == 1 else { return false }   // (only position entries)
        let crcOK = qCRC(q[i..<(i + 10)]) == UInt16(q[i + 10]) << 8 | UInt16(q[i + 11])
        if !crcOK { return true }
        if address(q[(i + 7)..<(i + 10)]) != a { return true }
        if q[i + 2] == 1, let start = index1[fromBCD(q[i + 1])], a >= start, address(q[(i + 3)..<(i + 6)]) != a - start { return true }
        return false
    }

    /// A .sbi (Redump's format: "SBI\0", then per sector its address, 01 and the 10 Q bytes) from each sector's
    /// Q subchannel, or nil when no sector is modified (not a LibCrypt disc) or so many are that it looks like a
    /// bad read rather than LibCrypt.
    nonisolated static func sbi(q: (Int) -> ArraySlice<UInt8>?, sectors: Range<Int>, index1: [Int: Int]) -> Data? {
        var out = Data("SBI\0".utf8), count = 0
        for a in sectors {
            guard let qq = q(a) else { break }
            guard isModified(qq, at: a, index1: index1) else { continue }
            count += 1
            if count > 100 { return nil }
            out.append(contentsOf: msf(a) + [1] + Array(qq.prefix(10)))
        }
        return count == 0 ? nil : out
    }

    /// A .sbi from a CloneCD image's .sub file (96 bytes per sector from 00:02:00, the Q channel 12 bytes in).
    nonisolated static func fromCloneCD(_ ccd: URL) -> Data? {
        let sub = ccd.deletingPathExtension().appendingPathExtension("sub")
        guard let tracks = try? DiscImages.cloneCD(ccd),
              let data = try? Data(contentsOf: sub, options: .alwaysMapped), data.count >= 96 else { return nil }
        let index1 = Dictionary(tracks.map { ($0.number, $0.index1) }, uniquingKeysWith: { a, _ in a })
        let b = [UInt8](data)
        let n = b.count / 96
        return sbi(q: { a in
            let s = a - 150
            guard s >= 0, s < n else { return nil }
            return b[(s * 96 + 12)..<(s * 96 + 24)]
        }, sectors: 150..<(150 + n), index1: index1)
    }
}

extension Converter {
    /// Where a game's LibCrypt data comes from, for the log.
    enum LibCryptSource: Equatable { case own(URL), redump, subchannel }

    /// A PlayStation game's LibCrypt data: its own .sbi next to it (or next to the file it was read from), else
    /// Redump's for the game it matches (or is named as), else one made from a CloneCD .sub.
    nonisolated static func libCrypt(for src: URL, original: URL?, redumpGame: String?, system: GameSystem?,
                                     known: [String: URL]) -> (data: Data, from: LibCryptSource)? {
        for f in [src, original].compactMap({ $0 }) {
            if let own = sbiFile(for: f), let d = try? Data(contentsOf: own.resolvingSymlinksInPath()) { return (d, .own(own)) }
        }
        guard system == nil || system?.id == "psx" else { return nil }
        for name in [redumpGame, Converter.gameName(original ?? src)].compactMap({ $0 }) {
            if let f = LibCrypt.file(for: name, in: known), let d = try? Data(contentsOf: f) { return (d, .redump) }
        }
        if let o = original, o.pathExtension.lowercased() == "ccd", let d = LibCrypt.fromCloneCD(o) { return (d, .subchannel) }
        return nil
    }
}
