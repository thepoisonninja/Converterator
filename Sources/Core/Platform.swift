// Converterator — what differs between macOS and Linux, so the rest of Core is plain Foundation: observable
// state, SHA-1, unzipping, the Trash, notifications, and disks (FAT32, network drives, free space).
// The Mac app sets the hooks (notifications); the command-line tool leaves them alone.
import Foundation
#if canImport(Glibc)
import Glibc
#endif
#if !canImport(Combine)
/// Linux has no Combine: the Mac app watches these to redraw, the command-line tool doesn't need to.
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<Value> {
    var wrappedValue: Value
    init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}
#endif
#if !canImport(CryptoKit)
/// Linux has no CryptoKit: the same SHA-1 interface, in Swift (see PortableSHA1).
enum Insecure { typealias SHA1 = PortableSHA1 }
#endif

// MARK: - Settings

/// Where settings are kept (Save to, Verify, Redump's systems…): the app's own. The converterator command keeps
/// its own instead, so running it never changes the app's: inside Converterator.app it would otherwise share the
/// app's preferences, as a program in an app's bundle does.
enum AppDefaults {
    nonisolated(unsafe) static var store: UserDefaults = .standard
}

// MARK: - Hooks the Mac app fills in

enum Hooks {
    /// A batch is starting (the Mac app asks to show notifications).
    nonisolated(unsafe) static var batchStarting: @MainActor () -> Void = {}
    /// A batch has ended: what was done, what was saved, and whether anything failed.
    nonisolated(unsafe) static var batchFinished: @MainActor (_ counts: String, _ saved: String?, _ failed: Bool) -> Void = { _, _, _ in }
    /// Each line written to the conversion log (the command-line tool prints them).
    nonisolated(unsafe) static var log: @MainActor (String) -> Void = { _ in }
    /// Something finished in the background that's worth a notification.
    nonisolated(unsafe) static var notify: @MainActor (_ id: String, _ title: String, _ body: String) -> Void = { _, _, _ in }
}

extension Process {
    /// Stops a tool: asks it to quit (SIGTERM), and forces it (SIGKILL) if it's still running `grace` seconds
    /// later. chdman on Linux ignores SIGTERM while it's stuck verifying a damaged CHD.
    nonisolated func stop(grace: TimeInterval = 3) {
        guard isRunning else { return }
        let pid = processIdentifier
        terminate()
        DispatchQueue.global().asyncAfter(deadline: .now() + grace) {
            // Still there (signal 0 only checks): force it. A process that has exited but not yet been
            // collected ignores the signal.
            if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
        }
    }
}

enum Platform {
    /// Runs a program and waits, its output discarded. Returns its exit status (-1 if it couldn't start).
    nonisolated static func run(_ path: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// The command that unpacks a .zip into a folder: ditto on a Mac (it keeps names in any language); on Linux
    /// unzip, or else 7-Zip or bsdtar, whichever is there.
    nonisolated static func unzipCommand(_ zip: URL, into dir: URL) -> (exe: URL, args: [String])? {
        #if os(macOS)
        return (URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", zip.path, dir.path])
        #else
        if let unzip = Converter.findTool("unzip") { return (unzip, ["-q", "-o", zip.path, "-d", dir.path]) }
        for name in ["7zz", "7z"] { if let z = Converter.findTool(name) { return (z, ["x", "-y", "-o" + dir.path, zip.path]) } }
        if let tar = Converter.findTool("bsdtar") { return (tar, ["-xf", zip.path, "-C", dir.path]) }
        return nil
        #endif
    }

    nonisolated static func unzip(_ zip: URL, into dir: URL) -> Bool {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let c = unzipCommand(zip, into: dir) else { return false }
        return run(c.exe.path, c.args) == 0
    }

    /// unzip, for reading one file out of a zip (`unzip -p`).
    nonisolated static var unzipTool: URL? {
        #if os(macOS)
        return URL(fileURLWithPath: "/usr/bin/unzip")
        #else
        return Converter.findTool("unzip")
        #endif
    }

    /// Moves a file to the Trash: the Finder's on a Mac, the desktop's (freedesktop.org's) on Linux.
    nonisolated static func trash(_ url: URL) throws {
        #if os(macOS)
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        #else
        try LinuxTrash.move(url)
        #endif
    }
}

// MARK: - Disks

extension DiskSpace {
    /// The file system a folder is on: its type ("msdos", "smbfs"… on a Mac; "vfat", "cifs"… on Linux), and
    /// whether it's a disk of this computer's rather than a network drive.
    nonisolated static func fileSystem(_ url: URL) -> (name: String, local: Bool)? {
        #if os(Linux)
        // (/proc/mounts: "device mount-point type options…", a space in a name written \040; the last mount wins)
        let mount = mountPoint(url).path
        guard let table = try? String(contentsOfFile: "/proc/mounts", encoding: .utf8) else { return nil }
        var type: String?
        for line in table.split(separator: "\n") {
            let f = line.split(separator: " ")
            guard f.count >= 3 else { continue }
            if f[1].replacingOccurrences(of: "\\040", with: " ") == mount { type = String(f[2]) }
        }
        guard let type else { return nil }
        let network: Set<String> = ["nfs", "nfs4", "cifs", "smb3", "smbfs", "afs", "9p", "ceph", "glusterfs", "davfs",
                                    "fuse.sshfs", "fuse.rclone", "fuse.davfs2", "fuse.smbnetfs"]
        return (type, !network.contains(type))
        #else
        var st = statfs()
        guard statfs(existing(url).path, &st) == 0 else { return nil }
        let name = withUnsafeBytes(of: st.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return (name, st.f_flags & UInt32(MNT_LOCAL) != 0)
        #endif
    }

    #if os(Linux)
    /// The folder a disk is mounted at: the highest folder above `url` on the same device.
    nonisolated static func mountPoint(_ url: URL) -> URL {
        var u = existing(url).standardizedFileURL
        var st = stat()
        guard stat(u.path, &st) == 0 else { return URL(fileURLWithPath: "/") }
        let device = st.st_dev
        while u.path != "/" {
            let up = u.deletingLastPathComponent()
            var s = stat()
            guard stat(up.path, &s) == 0, s.st_dev == device else { break }
            u = up
        }
        return u
    }
    #endif
}

#if os(Linux)
/// The freedesktop.org Trash: `~/.local/share/Trash` for the home disk, `<disk>/.Trash-<uid>` for others, each
/// with `files/` and an `info/<name>.trashinfo` saying where the file came from, so the desktop can put it back.
enum LinuxTrash {
    nonisolated static func move(_ url: URL) throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: ProcessInfo.processInfo.environment["XDG_DATA_HOME"]
                       ?? NSHomeDirectory() + "/.local/share").appendingPathComponent("Trash")
        let disk = DiskSpace.mountPoint(url)
        let trash = disk == DiskSpace.mountPoint(home) ? home : disk.appendingPathComponent(".Trash-\(getuid())")
        let files = trash.appendingPathComponent("files"), info = trash.appendingPathComponent("info")
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        try fm.createDirectory(at: info, withIntermediateDirectories: true)
        let base = url.lastPathComponent
        var name = base, n = 1
        while fm.fileExists(atPath: files.appendingPathComponent(name).path) || fm.fileExists(atPath: info.appendingPathComponent(name + ".trashinfo").path) {
            n += 1; name = "\(base).\(n)"
        }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let path = url.standardizedFileURL.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.path
        try "[Trash Info]\nPath=\(path)\nDeletionDate=\(f.string(from: Date()))\n"
            .write(to: info.appendingPathComponent(name + ".trashinfo"), atomically: true, encoding: .utf8)
        do { try fm.moveItem(at: url, to: files.appendingPathComponent(name)) }
        catch { try? fm.removeItem(at: info.appendingPathComponent(name + ".trashinfo")); throw error }
    }
}
#endif

// MARK: - SHA-1 in Swift (for Linux; tested against CryptoKit on a Mac)

struct PortableSHA1 {
    private var h: [UInt32] = [0x6745_2301, 0xEFCD_AB89, 0x98BA_DCFE, 0x1032_5476, 0xC3D2_E1F0]
    private var pending: [UInt8] = []
    private var length: UInt64 = 0

    init() {}

    static func hash<D: DataProtocol>(data: D) -> [UInt8] { var s = PortableSHA1(); s.update(data: data); return s.finalize() }

    mutating func update<D: DataProtocol>(data: D) {
        for region in data.regions { region.withUnsafeBytes { feed($0) } }
    }

    private mutating func feed(_ p: UnsafeRawBufferPointer) {
        guard p.count > 0 else { return }
        length += UInt64(p.count)
        var i = 0
        if !pending.isEmpty {
            let take = min(64 - pending.count, p.count)
            pending += p[0..<take]
            i = take
            guard pending.count == 64 else { return }
            let block = pending
            block.withUnsafeBytes { compress($0.baseAddress!) }
            pending.removeAll(keepingCapacity: true)
        }
        while p.count - i >= 64 { compress(p.baseAddress! + i); i += 64 }
        if i < p.count { pending += p[i...] }
    }

    private mutating func compress(_ b: UnsafeRawPointer) {
        withUnsafeTemporaryAllocation(of: UInt32.self, capacity: 80) { w in
            for t in 0..<16 {
                let o = t * 4
                w[t] = UInt32(b.load(fromByteOffset: o, as: UInt8.self)) << 24 | UInt32(b.load(fromByteOffset: o + 1, as: UInt8.self)) << 16
                    | UInt32(b.load(fromByteOffset: o + 2, as: UInt8.self)) << 8 | UInt32(b.load(fromByteOffset: o + 3, as: UInt8.self))
            }
            for t in 16..<80 { let x = w[t - 3] ^ w[t - 8] ^ w[t - 14] ^ w[t - 16]; w[t] = x << 1 | x >> 31 }
            var a = h[0], bb = h[1], c = h[2], d = h[3], e = h[4]
            for t in 0..<80 {
                let f: UInt32, k: UInt32
                switch t {
                case 0..<20: f = (bb & c) | (~bb & d); k = 0x5A82_7999
                case 20..<40: f = bb ^ c ^ d; k = 0x6ED9_EBA1
                case 40..<60: f = (bb & c) | (bb & d) | (c & d); k = 0x8F1B_BCDC
                default: f = bb ^ c ^ d; k = 0xCA62_C1D6
                }
                let temp = (a << 5 | a >> 27) &+ f &+ e &+ k &+ w[t]
                e = d; d = c; c = bb << 30 | bb >> 2; bb = a; a = temp
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ bb; h[2] = h[2] &+ c; h[3] = h[3] &+ d; h[4] = h[4] &+ e
        }
    }

    func finalize() -> [UInt8] {
        var s = self
        let bits = length &* 8
        // 0x80, zeros up to 56 bytes into a block, then the length in bits (big-endian)
        var tail: [UInt8] = [0x80] + [UInt8](repeating: 0, count: (55 - Int(length % 64) + 64) % 64)
        tail += (0..<8).map { UInt8(truncatingIfNeeded: bits >> (56 - 8 * UInt64($0))) }
        tail.withUnsafeBytes { s.feed($0) }
        return s.h.flatMap { v in (0..<4).map { UInt8(truncatingIfNeeded: v >> (24 - 8 * UInt32($0))) } }
    }
}
