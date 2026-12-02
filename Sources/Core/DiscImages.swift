// Other disc image formats: CloneCD (.ccd/.img/.sub), Alcohol 120% (.mds/.mdf) and DiscJuggler (.cdi) are
// rewritten as a BIN/CUE with one file per track (Redump's layout), in a temporary folder, and converted from
// that; so the Redump check works on them too. Nero (.nrg, 5.5 and later) and cdrdao (.toc) images are read
// by chdman itself. Layouts follow the documented formats (psx-spx's "CDROM Disk Images" chapter).
import Foundation

enum DiscImages {
    /// Formats rewritten as BIN/CUE first.
    nonisolated static let rewritten: Set<String> = ["ccd", "mds", "cdi"]
    /// Formats chdman reads as they are.
    nonisolated static let direct: Set<String> = ["nrg", "toc"]
    nonisolated static var all: Set<String> { rewritten.union(direct) }

    struct Failure: Error, Sendable { let message: String }

    /// One track as stored in the image file.
    struct Track: Sendable, Equatable {
        var number: Int
        var isAudio: Bool
        var mode: Int              // 0 audio, 1 Mode 1, 2 Mode 2
        var file: URL
        var offset: UInt64         // where its first stored sector starts in `file`
        var stride: Int            // bytes per sector in the file (with any subchannel data)
        var mainSize: Int          // bytes of sector data in each (2352, 2048 or 2336)
        var stored: Int            // sectors stored, counting a stored pregap
        var storedPregap: Int      // of those, sectors before index 1 (a pregap kept in the file)
        var start: Int             // absolute address of its first stored sector (0 = 00:00:00)
        var session = 1

        var cueMode: String {
            if isAudio { return "AUDIO" }
            return "MODE\(mode == 1 ? 1 : 2)/\(mainSize)"
        }
        /// Where index 1 is, as an absolute address (0 = 00:00:00).
        var index1: Int { start + storedPregap }
    }

    // MARK: Reading the formats

    nonisolated static func le16(_ b: [UInt8], _ i: Int) -> Int { Int(b[i]) | Int(b[i + 1]) << 8 }
    nonisolated static func le32(_ b: [UInt8], _ i: Int) -> Int { Int(UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24) }
    nonisolated static func le64(_ b: [UInt8], _ i: Int) -> UInt64 { (0..<8).reduce(UInt64(0)) { $0 | UInt64(b[i + $1]) << (8 * UInt64($1)) } }
    nonisolated static func fileSize(_ u: URL) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: u.path)[.size]) as? NSNumber)?.uint64Value ?? 0
    }

    /// The tracks of an image, from its descriptor file.
    nonisolated static func tracks(_ url: URL) throws -> [Track] {
        switch url.pathExtension.lowercased() {
        case "ccd": return try cloneCD(url)
        case "mds": return try alcohol(url)
        case "cdi": return try discJuggler(url)
        default: throw Failure(message: "Not a CloneCD, Alcohol or DiscJuggler image")
        }
    }

    /// CloneCD: an INI-style .ccd describing the tracks; the .img holds every sector from 00:02:00 on, 2352 bytes each.
    nonisolated static func cloneCD(_ ccd: URL) throws -> [Track] {
        guard let text = try? String(contentsOf: ccd, encoding: .isoLatin1) else { throw Failure(message: "Can't read the .ccd file") }
        let img = ccd.deletingPathExtension().appendingPathExtension("img")
        guard FileManager.default.fileExists(atPath: img.path) else {
            throw Failure(message: "Missing track file: \(img.lastPathComponent)")
        }
        var section = "", sessions = 1
        var modes: [Int: Int] = [:], index0: [Int: Int] = [:], index1: [Int: Int] = [:]
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { section = line.uppercased(); continue }
            let kv = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2, let value = Int(kv[1]) else { continue }
            let key = kv[0].uppercased()
            if section == "[DISC]", key == "SESSIONS" { sessions = value }
            if section.hasPrefix("[TRACK "), let n = Int(section.dropFirst(7).dropLast()) {
                if key == "MODE" { modes[n] = value }
                if key == "INDEX 0" { index0[n] = value }
                if key == "INDEX 1" { index1[n] = value }
            }
        }
        guard sessions <= 1 else {
            throw Failure(message: "This CloneCD image has \(sessions) sessions, which can't be converted yet")
        }
        let numbers = index1.keys.sorted()
        guard !numbers.isEmpty else { throw Failure(message: "The .ccd file doesn't list any tracks (an old CloneCD version 2 file)") }
        let total = Int(fileSize(img) / 2352)
        var tracks: [Track] = []
        for (k, n) in numbers.enumerated() {
            let first = index0[n] ?? index1[n]!
            let next = k + 1 < numbers.count ? (index0[numbers[k + 1]] ?? index1[numbers[k + 1]]!) : total
            guard first >= 0, next > first, next <= total else {
                throw Failure(message: "The .img file is shorter than the .ccd says (it may be an incomplete copy)")
            }
            let mode = modes[n] ?? 2
            tracks.append(Track(number: n, isAudio: mode == 0, mode: mode, file: img, offset: UInt64(first) * 2352,
                                stride: 2352, mainSize: 2352, stored: next - first, storedPregap: index1[n]! - first,
                                start: first + 150))
        }
        return tracks
    }

    /// Alcohol 120%: a binary .mds describing sessions and tracks; the .mdf holds the sectors (each optionally
    /// followed by 96 bytes of subchannel data). Pregaps aren't stored.
    nonisolated static func alcohol(_ mds: URL) throws -> [Track] {
        guard let data = try? Data(contentsOf: mds), data.count >= 0x58 else { throw Failure(message: "Can't read the .mds file") }
        let b = [UInt8](data)
        guard b.starts(with: Array("MEDIA DESCRIPTOR".utf8)) else { throw Failure(message: "Not an Alcohol .mds file") }
        func need(_ end: Int) throws { if end > b.count { throw Failure(message: "The .mds file is damaged") } }
        let medium = le16(b, 0x12), sessionCount = le16(b, 0x14), sessionsAt = le32(b, 0x50)
        var tracks: [Track] = []
        for s in 0..<sessionCount {
            let so = sessionsAt + s * 0x18
            try need(so + 0x18)
            let blocks = Int(b[so + 0x0A]), blocksAt = le32(b, so + 0x14), sessionNumber = le16(b, so + 0x08)
            for k in 0..<blocks {
                let o = blocksAt + k * 0x50
                try need(o + 0x50)
                let point = Int(b[o + 4])
                guard point >= 1, point <= 99 else { continue }   // lead-in entries (A0h and up)
                let modeByte = Int(b[o]) & 0x0F
                let sub = Int(b[o + 1]) == 8 ? 96 : 0
                let extraAt = le32(b, o + 0x0C), sectorSize = le16(b, o + 0x10)
                let plba = le32(b, o + 0x24), fileOffset = le64(b, o + 0x28)
                let files = le32(b, o + 0x30), filenameAt = le32(b, o + 0x34)
                guard files == 1 else { throw Failure(message: "This Alcohol image is split into several .mdf files, which isn't supported") }
                try need(extraAt + 8)
                let pregap = le32(b, extraAt), length = le32(b, extraAt + 4)
                let mdf = try alcoholDataFile(mds, b: b, footerAt: filenameAt)
                let isAudio = modeByte == 0x09 || modeByte == 0x01
                let mode = (modeByte == 0x0A || modeByte == 0x02) ? 1 : (isAudio ? 0 : 2)
                let mainSize = sectorSize - sub
                guard [2048, 2336, 2352].contains(mainSize) else {
                    throw Failure(message: "Track \(point) has \(mainSize)-byte sectors, which can't be converted")
                }
                if medium >= 0x10 {   // a DVD: one 2048-byte track
                    return [Track(number: 1, isAudio: false, mode: 1, file: mdf, offset: fileOffset, stride: sectorSize,
                                  mainSize: mainSize, stored: length > 0 ? length : Int((fileSize(mdf) - fileOffset) / UInt64(sectorSize)),
                                  storedPregap: 0, start: 150, session: 1)]
                }
                _ = pregap   // (not stored in the .mdf; the gap before the track is worked out from the addresses)
                tracks.append(Track(number: point, isAudio: isAudio, mode: mode, file: mdf, offset: fileOffset, stride: sectorSize,
                                    mainSize: mainSize, stored: length, storedPregap: 0, start: plba + 150, session: sessionNumber))
            }
        }
        guard !tracks.isEmpty else { throw Failure(message: "The .mds file doesn't list any tracks") }
        for t in tracks where t.offset + UInt64(t.stored) * UInt64(t.stride) > fileSize(t.file) {
            throw Failure(message: "\(t.file.lastPathComponent) is shorter than the .mds says (it may be an incomplete copy)")
        }
        return tracks.sorted { $0.number < $1.number }
    }

    /// The .mdf a track's data is in: "*.mdf" means the .mds file's own name.
    nonisolated static func alcoholDataFile(_ mds: URL, b: [UInt8], footerAt: Int) throws -> URL {
        let fallback = mds.deletingPathExtension().appendingPathExtension("mdf")
        guard footerAt > 0, footerAt + 16 <= b.count else { return fallback }
        let nameAt = le32(b, footerAt), wide = b[footerAt + 4] != 0
        guard nameAt > 0, nameAt < b.count else { return fallback }
        var name = ""
        if wide {
            var units: [UInt16] = []
            var i = nameAt
            while i + 1 < b.count, (b[i] != 0 || b[i + 1] != 0) { units.append(UInt16(b[i]) | UInt16(b[i + 1]) << 8); i += 2 }
            name = String(decoding: units, as: UTF16.self)
        } else {
            let end = b[nameAt...].firstIndex(of: 0) ?? b.count
            name = String(decoding: b[nameAt..<end], as: UTF8.self)
        }
        if name.hasPrefix("*.") { return mds.deletingPathExtension().appendingPathExtension(String(name.dropFirst(2))) }
        let file = mds.deletingLastPathComponent().appendingPathComponent((name as NSString).lastPathComponent)
        guard !name.isEmpty, FileManager.default.fileExists(atPath: file.path) else { return fallback }
        return file
    }

    /// DiscJuggler: every sector of every track, in order, then a descriptor at the end of the file.
    nonisolated static func discJuggler(_ cdi: URL) throws -> [Track] {
        guard let h = try? FileHandle(forReadingFrom: cdi) else { throw Failure(message: "Can't open the .cdi file") }
        defer { try? h.close() }
        let size = fileSize(cdi)
        guard size > 8, (try? h.seek(toOffset: size - 8)) != nil, let tail = try? h.read(upToCount: 8), tail.count == 8 else {
            throw Failure(message: "The .cdi file is too short")
        }
        let t = [UInt8](tail)
        let version = le32(t, 0), last = UInt64(le32(t, 4))
        // DiscJuggler 3.5 and later store the descriptor's size; earlier versions its position.
        let descriptorAt: UInt64
        switch version {
        case 0x80000006: descriptorAt = size >= last ? size - last : .max
        case 0x80000004, 0x80000005: descriptorAt = last
        default: throw Failure(message: "Not a DiscJuggler image, or one from a version that isn't supported")
        }
        guard descriptorAt < size, (try? h.seek(toOffset: descriptorAt)) != nil,
              let d = try? h.read(upToCount: Int(size - descriptorAt)) else { throw Failure(message: "The .cdi file is damaged") }
        let b = [UInt8](d)
        var p = 0
        func need(_ n: Int) throws { if p + n > b.count { throw Failure(message: "The .cdi file's track list is damaged") } }
        func skipHeader() throws {
            try need(17); let nameLength = Int(b[p + 16]); p += 17
            try need(nameLength + 31); p += nameLength + 31
        }
        try need(1)
        let sessions = Int(b[p]); p += 1
        var tracks: [Track] = []
        var dataAt: UInt64 = 0
        for s in 0..<sessions {
            try need(15)
            let count = Int(b[p + 1]); p += 15
            for _ in 0..<count {
                try skipHeader()
                try need(2); let indexCount = le16(b, p); p += 2
                try need(indexCount * 4)
                let indices = (0..<indexCount).map { le32(b, p + $0 * 4) }; p += indexCount * 4
                try need(4); let cdText = le32(b, p); p += 4
                for _ in 0..<cdText {
                    for _ in 0..<18 { try need(1); let n = Int(b[p]); p += 1 + n }
                }
                try need(2 + 4 + 4 + 4 + 4 + 4 + 4 + 16 + 4 + 4 + 9 + 12 + 4 + 99)
                p += 2
                let mode = le32(b, p); p += 4 + 4
                p += 4   // session index
                let number = le32(b, p) + 1; p += 4
                let start = le32(b, p); p += 4
                let length = le32(b, p); p += 4 + 16
                let readMode = le32(b, p); p += 4 + 4 + 9 + 12 + 4 + 99
                let (main, stride): (Int, Int)
                switch readMode {
                case 0: (main, stride) = (2048, 2048)
                case 1: (main, stride) = (2336, 2336)
                case 2: (main, stride) = (2352, 2352)
                case 3: (main, stride) = (2352, 2368)
                case 4: (main, stride) = (2352, 2448)
                default: throw Failure(message: "Track \(number) is stored in a way that isn't supported (read mode \(readMode))")
                }
                guard mode <= 2 else { throw Failure(message: "Track \(number) has an unknown type") }
                let pregap = indices.first ?? 0
                tracks.append(Track(number: number, isAudio: mode == 0, mode: mode, file: cdi, offset: dataAt, stride: stride,
                                    mainSize: main, stored: length, storedPregap: min(pregap, length), start: start, session: s + 1))
                dataAt += UInt64(length) * UInt64(stride)
            }
        }
        guard !tracks.isEmpty else { throw Failure(message: "The .cdi file doesn't list any tracks") }
        guard dataAt <= descriptorAt else { throw Failure(message: "The .cdi file is shorter than its track list says (it may be an incomplete copy)") }
        return tracks
    }

    // MARK: Writing BIN/CUE

    nonisolated static func msf(_ frames: Int) -> String {
        String(format: "%02d:%02d:%02d", frames / 4500, frames / 75 % 60, frames % 75)
    }

    /// The .cue for these tracks, with each track in its own file named `trackName(n)`. A pregap kept in the
    /// image becomes INDEX 00; a gap that isn't (Alcohol's pregaps, or the gap between sessions) becomes PREGAP,
    /// so every track keeps its place on the disc. Track 1's first 150 sectors (00:00:00 to 00:02:00) are left out,
    /// as in a Redump dump.
    nonisolated static func cueSheet(_ tracks: [Track], trackName: (Int) -> String) -> String {
        var lines: [String] = []
        for (k, t) in tracks.enumerated() {
            let l = layout(tracks, k)
            lines.append("FILE \"\(trackName(t.number))\" BINARY")
            lines.append("  TRACK " + String(format: "%02d", t.number) + " " + t.cueMode)
            if l.pregap > 0 { lines.append("    PREGAP \(msf(l.pregap))") }
            if l.index0 > 0 { lines.append("    INDEX 00 00:00:00") }
            lines.append("    INDEX 01 \(msf(l.index0))")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// How track `k` goes into the cue: how many of its stored sectors to leave out of its file, the gap before it
    /// that isn't in any file (PREGAP), and the pregap kept in its file (INDEX 00 to INDEX 01). Track 1's first 150
    /// sectors (00:00:00 to 00:02:00) are left out, as in a Redump dump. A gap that isn't stored (Alcohol's
    /// pregaps, or the space between sessions) becomes PREGAP, together with any stored pregap right after it (chdman
    /// can't have both), so index 1 of every track stays at its address.
    nonisolated static func layout(_ tracks: [Track], _ k: Int) -> (skip: Int, pregap: Int, index0: Int) {
        let t = tracks[k]
        if k == 0 {
            let skip = min(t.storedPregap, max(0, 150 - t.start))
            return (skip, 0, t.storedPregap - skip)
        }
        let p = tracks[k - 1]
        let gap = t.start - (p.start + p.stored)
        if gap > 0 { return (t.storedPregap, gap + t.storedPregap, 0) }
        return (0, 0, t.storedPregap)
    }

    /// Writes `name.cue` and one .bin per track into `dir` (or `name.iso` for a DVD), and returns the .cue (or .iso).
    nonisolated static func rewrite(_ image: URL, name: String, into dir: URL, progress: (Double) -> Void = { _ in },
                                    cancelled: () -> Bool = { false }) throws -> URL {
        let tracks = try Self.tracks(image)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // A DVD (from Alcohol) is a plain ISO.
        if image.pathExtension.lowercased() == "mds", tracks.count == 1, tracks[0].mainSize == 2048, tracks[0].stride == 2048,
           tracks[0].offset == 0, let data = try? Data(contentsOf: image), data.count > 0x14, Int(data[0x12]) >= 0x10 {
            let iso = dir.appendingPathComponent(name + ".iso")
            try? fm.removeItem(at: iso)
            try fm.createSymbolicLink(at: iso, withDestinationURL: tracks[0].file)
            return iso
        }
        func trackName(_ n: Int) -> String { tracks.count == 1 ? "\(name).bin" : "\(name) (Track \(n)).bin" }
        let total = Double(max(1, tracks.reduce(0) { $0 + $1.stored * $1.mainSize }))  // (close enough with skipped sectors)
        var done = 0.0
        for (k, t) in tracks.enumerated() {
            let skip = layout(tracks, k).skip
            let out = dir.appendingPathComponent(trackName(t.number))
            guard fm.createFile(atPath: out.path, contents: nil), let w = try? FileHandle(forWritingTo: out),
                  let r = try? FileHandle(forReadingFrom: t.file) else { throw Failure(message: "Can't write \(out.lastPathComponent)") }
            defer { try? w.close(); try? r.close() }
            try r.seek(toOffset: t.offset + UInt64(skip) * UInt64(t.stride))
            var left = t.stored - skip
            let chunk = max(1, (4 << 20) / t.stride)
            while left > 0 {
                if cancelled() { throw Failure(message: "Cancelled") }
                let n = min(left, chunk)
                guard let d = try r.read(upToCount: n * t.stride), d.count == n * t.stride else {
                    throw Failure(message: "\(t.file.lastPathComponent) is shorter than its track list says (it may be an incomplete copy)")
                }
                if t.stride == t.mainSize {
                    try w.write(contentsOf: d)
                } else {
                    var main = Data(capacity: n * t.mainSize)
                    for s in 0..<n { main.append(d[(s * t.stride)..<(s * t.stride + t.mainSize)]) }
                    try w.write(contentsOf: main)
                }
                left -= n
                done += Double(n * t.mainSize)
                progress(done / total)
            }
        }
        let cue = dir.appendingPathComponent(name + ".cue")
        try cueSheet(tracks, trackName: trackName).write(to: cue, atomically: true, encoding: .utf8)
        return cue
    }

    /// The files an image is made of besides its descriptor: CloneCD's .img and .sub, Alcohol's .mdf, and the
    /// files a cdrdao .toc lists (as written in it).
    nonisolated static func dataFileNames(_ url: URL) -> [String] {
        let base = url.deletingPathExtension().lastPathComponent
        switch url.pathExtension.lowercased() {
        case "ccd":   // (the .sub is optional)
            let sub = url.deletingPathExtension().appendingPathExtension("sub")
            return [base + ".img"] + (FileManager.default.fileExists(atPath: sub.path) ? [base + ".sub"] : [])
        case "mds":
            guard let d = try? Data(contentsOf: url), d.count > 0x58 else { return [base + ".mdf"] }
            let b = [UInt8](d)
            // The first track's file name, or the .mds's own name with .mdf
            let sessionsAt = le32(b, 0x50)
            guard sessionsAt + 0x18 <= b.count else { return [base + ".mdf"] }
            let blocksAt = le32(b, sessionsAt + 0x14), blocks = Int(b[sessionsAt + 0x0A])
            for k in 0..<blocks where blocksAt + k * 0x50 + 0x50 <= b.count {
                let o = blocksAt + k * 0x50
                guard b[o + 4] >= 1, b[o + 4] <= 99 else { continue }
                return [((try? alcoholDataFile(url, b: b, footerAt: le32(b, o + 0x34))) ?? url.deletingPathExtension().appendingPathExtension("mdf")).lastPathComponent]
            }
            return [base + ".mdf"]
        case "toc":
            // (cdrdao writes file names as they are, so a .toc from an older system may be in Latin-1)
            guard let text = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1)) else { return [] }
            var names: [String] = []
            for raw in text.components(separatedBy: .newlines) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard ["FILE ", "DATAFILE ", "AUDIOFILE "].contains(where: { line.uppercased().hasPrefix($0) }),
                      let q1 = line.firstIndex(of: "\""), let q2 = line[line.index(after: q1)...].firstIndex(of: "\"") else { continue }
                let name = String(line[line.index(after: q1)..<q2])
                if !names.contains(name) { names.append(name) }
            }
            return names
        default: return []
        }
    }
}
