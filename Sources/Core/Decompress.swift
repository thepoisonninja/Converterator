// Converterator — Deflate and LZ4 in Swift, for reading CSO and ZSO blocks on Linux (a Mac uses Apple's
// Compression framework). The tests check both against Apple's on a Mac.
import Foundation

/// Raw Deflate (RFC 1951, no zlib header), decoded the way Mark Adler's puff.c does: simple and exact, and quick
/// enough for 2 KB CSO blocks.
enum Inflate {
    private struct Huffman {
        var count = [Int](repeating: 0, count: 16)
        var symbol: [Int]
        init?(_ lengths: ArraySlice<Int>) {
            symbol = [Int](repeating: 0, count: lengths.count)
            for l in lengths { count[l] += 1 }
            count[0] = 0
            var left = 1
            for len in 1...15 { left <<= 1; left -= count[len]; if left < 0 { return nil } }   // over-subscribed
            var offs = [Int](repeating: 0, count: 16)
            for len in 1..<15 { offs[len + 1] = offs[len] + count[len] }
            for (sym, l) in lengths.enumerated() where l != 0 { symbol[offs[l]] = sym; offs[l] += 1 }
        }
    }

    private static let lengthBase = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258]
    private static let lengthExtra = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0]
    private static let distBase = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073,
                                   4097, 6145, 8193, 12289, 16385, 24577]
    private static let distExtra = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13]
    private static let fixed: (Huffman, Huffman) = {
        var l = [Int](repeating: 8, count: 288)
        for i in 144..<256 { l[i] = 9 }
        for i in 256..<280 { l[i] = 7 }
        return (Huffman(l[...])!, Huffman([Int](repeating: 5, count: 30)[...])!)
    }()

    /// The bytes `input` unpacks to (at most `limit`), or nil if it isn't valid Deflate.
    nonisolated static func decode(_ input: [UInt8], limit: Int) -> [UInt8]? {
        var out: [UInt8] = []
        out.reserveCapacity(limit)
        var pos = 0, buf = 0, cnt = 0

        func bits(_ n: Int) -> Int? {
            while cnt < n {
                guard pos < input.count else { return nil }
                buf |= Int(input[pos]) << cnt; pos += 1; cnt += 8
            }
            let v = buf & ((1 << n) - 1)
            buf >>= n; cnt -= n
            return v
        }
        func decode(_ h: Huffman) -> Int? {
            var code = 0, first = 0, index = 0
            for len in 1...15 {
                guard let b = bits(1) else { return nil }
                code |= b
                let c = h.count[len]
                if code - c < first { return h.symbol[index + (code - first)] }
                index += c; first += c; first <<= 1; code <<= 1
            }
            return nil
        }
        func codes(_ lit: Huffman, _ dist: Huffman) -> Bool {
            while true {
                guard let sym = decode(lit) else { return false }
                if sym < 256 { out.append(UInt8(sym)); if out.count > limit { return false }; continue }
                if sym == 256 { return true }
                let i = sym - 257
                guard i < 29, let e = bits(lengthExtra[i]), let ds = decode(dist), ds < 30, let de = bits(distExtra[ds]) else { return false }
                let len = lengthBase[i] + e, d = distBase[ds] + de
                guard d <= out.count, out.count + len <= limit else { return false }
                let from = out.count - d
                for k in 0..<len { out.append(out[from + k]) }
            }
        }

        while true {
            guard let last = bits(1), let type = bits(2) else { return nil }
            switch type {
            case 0:   // stored
                buf = 0; cnt = 0
                guard pos + 4 <= input.count else { return nil }
                let len = Int(input[pos]) | Int(input[pos + 1]) << 8, nlen = Int(input[pos + 2]) | Int(input[pos + 3]) << 8
                pos += 4
                guard len == ~nlen & 0xFFFF, pos + len <= input.count, out.count + len <= limit else { return nil }
                out += input[pos..<(pos + len)]; pos += len
            case 1:
                guard codes(fixed.0, fixed.1) else { return nil }
            case 2:
                guard let nlen = bits(5).map({ $0 + 257 }), let ndist = bits(5).map({ $0 + 1 }), let ncode = bits(4).map({ $0 + 4 }),
                      nlen <= 286, ndist <= 30 else { return nil }
                var lengths = [Int](repeating: 0, count: 320)
                let order = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15]
                for i in 0..<ncode { guard let v = bits(3) else { return nil }; lengths[order[i]] = v }
                guard let lencode = Huffman(lengths[0..<19]) else { return nil }
                var index = 0
                while index < nlen + ndist {
                    guard let sym = decode(lencode) else { return nil }
                    if sym < 16 { lengths[index] = sym; index += 1; continue }
                    var len = 0, rep: Int
                    if sym == 16 {
                        guard index > 0, let r = bits(2) else { return nil }
                        len = lengths[index - 1]; rep = 3 + r
                    } else if sym == 17 {
                        guard let r = bits(3) else { return nil }; rep = 3 + r
                    } else {
                        guard let r = bits(7) else { return nil }; rep = 11 + r
                    }
                    guard index + rep <= nlen + ndist else { return nil }
                    for _ in 0..<rep { lengths[index] = len; index += 1 }
                }
                guard lengths[256] != 0, let lit = Huffman(lengths[0..<nlen]),
                      let dist = Huffman(lengths[nlen..<(nlen + ndist)]) else { return nil }
                guard codes(lit, dist) else { return nil }
            default:
                return nil
            }
            if last == 1 { return out }
        }
    }
}

/// An LZ4 block (no frame), as ZSO stores each block.
enum LZ4 {
    nonisolated static func decode(_ input: [UInt8], limit: Int) -> [UInt8]? {
        var out: [UInt8] = []
        out.reserveCapacity(limit)
        var ip = 0
        func length(_ start: Int) -> Int? {
            var n = start
            guard start == 15 else { return n }
            while true {
                guard ip < input.count else { return nil }
                let b = Int(input[ip]); ip += 1; n += b
                if b != 255 { return n }
            }
        }
        while ip < input.count {
            let token = Int(input[ip]); ip += 1
            guard let lit = length(token >> 4), ip + lit <= input.count, out.count + lit <= limit else { return nil }
            out += input[ip..<(ip + lit)]; ip += lit
            if ip == input.count { break }   // (the last sequence is literals only)
            guard ip + 2 <= input.count else { return nil }
            let offset = Int(input[ip]) | Int(input[ip + 1]) << 8; ip += 2
            guard offset > 0, offset <= out.count, let m = length(token & 15) else { return nil }
            let match = m + 4
            guard out.count + match <= limit else { return nil }
            let from = out.count - offset
            for k in 0..<match { out.append(out[from + k]) }
        }
        return out
    }
}
