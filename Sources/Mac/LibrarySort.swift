// Library Report → Sort into System Folders… and Undo Last Sort…: asking first, then moving (Core/Organize.swift).
import SwiftUI
import AppKit
import UniformTypeIdentifiers

extension Library {
    func moveExtraCopiesToTrash() {
        let extra = extraCopies()
        guard !extra.isEmpty else { return }
        let a = NSAlert()
        a.messageText = "Move \(extra.count) extra cop\(extra.count == 1 ? "y" : "ies") to the Trash?"
        a.informativeText = "One copy of each game stays: one a playlist lists, or one named as in Redump, or one in a folder per system, or else the one with the shortest name. This frees \(formatBytes(totalSize(extra))). You can put them back from the Trash.\n\n"
            + extra.prefix(8).map { "• " + $0.lastPathComponent }.joined(separator: "\n") + (extra.count > 8 ? "\n…and \(extra.count - 8) more" : "")
        a.addButton(withTitle: "Move to Trash")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        trashExtraCopies(extra)
    }

    /// Works out the plan in the background, asks, then moves.
    func sortIntoSystemFolders() {
        guard let folder else { return }
        let c = Converter.shared
        let style = c.systemFolderStyle, index = RedumpDB.shared.index, checked = RedumpCache.all(), chdman = c.chdman
        isScanning = true
        message = ""
        Task.detached {
            let plan = Organize.plan(folder: folder, style: style, index: index, checked: checked, chdman: chdman) { n, total in
                Task { @MainActor in self.status = "Working out each game's system… \(n) of \(total)" }
            }
            await MainActor.run {
                self.isScanning = false
                self.confirmAndSort(plan)
            }
        }
    }

    private func confirmAndSort(_ plan: OrganizePlan) {
        let c = Converter.shared
        guard !plan.moves.isEmpty else {
            message = plan.unknown.isEmpty
                ? "Every game here is already in a folder per system."
                : "Couldn't tell the system of \(plan.unknown.count) game\(plan.unknown.count == 1 ? "" : "s"), so nothing was moved."
            return
        }
        let a = NSAlert()
        a.messageText = "Move \(plan.moves.count) game\(plan.moves.count == 1 ? "" : "s") into folders per system?"
        var info = "\(plan.bySystem).\n\nEach goes into a folder next to where it is now"
            + (plan.playlists.isEmpty ? "." : ", with its .m3u playlist.")
            + " Games already in a system folder are left alone."
        if !plan.unknown.isEmpty { info += "\n\n\(plan.unknown.count) stay where they are: their system couldn't be told." }
        if !plan.keptTogether.isEmpty { info += "\n\n\(plan.keptTogether.count) discs stay with a playlist that lists discs going elsewhere." }
        if c.retroArchPlaylists || FileManager.default.fileExists(atPath: c.retroArchPlaylistFolder.path) {
            info += "\n\nRetroArch playlists are updated to the new places."
        }
        a.informativeText = info
        let box = NSButton(checkboxWithTitle: "Also rename \(plan.renameable) to their Redump names", target: nil, action: nil)
        if plan.renameable > 0 { box.state = .on; a.accessoryView = box }
        a.addButton(withTitle: "Move")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let raFolder = FileManager.default.fileExists(atPath: c.retroArchPlaylistFolder.path) ? c.retroArchPlaylistFolder : nil
        let o = Organize.apply(plan, folder: folder ?? URL(fileURLWithPath: "/"), rename: plan.renameable > 0 && box.state == .on, retroArchFolder: raFolder)
        message = "Moved \(o.moved) game\(o.moved == 1 ? "" : "s") into folders per system"
            + (o.renamed > 0 ? ", renaming \(o.renamed)" : "") + "."
            + (o.playlistEntries > 0 ? " Updated \(o.playlistEntries) RetroArch playlist entr\(o.playlistEntries == 1 ? "y" : "ies")." : "")
            + (o.skipped.isEmpty ? "" : " Left \(o.skipped.count) where they were: a file with that name is already there.")
        lastSortChanged()
        rescan()
    }

    func undoLastSort() {
        guard let record = Organize.lastSort() else { return }
        let a = NSAlert()
        a.messageText = "Undo the last sort?"
        a.informativeText = "Puts back the \(record.moves.count) file\(record.moves.count == 1 ? "" : "s") moved into folders per system in \(URL(fileURLWithPath: record.folder).lastPathComponent) on \(record.date.formatted(date: .abbreviated, time: .shortened)), with their old names. Files moved or deleted since then are left alone."
        a.addButton(withTitle: "Undo Sort")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let c = Converter.shared
        let raFolder = FileManager.default.fileExists(atPath: c.retroArchPlaylistFolder.path) ? c.retroArchPlaylistFolder : nil
        let r = Organize.undoLast(retroArchFolder: raFolder)
        message = "Put back \(r.restored) file\(r.restored == 1 ? "" : "s")." + (r.skipped > 0 ? " \(r.skipped) had moved or gone since, so were left alone." : "")
        lastSortChanged()
        rescan()
    }

    /// For the Undo Last Sort button.
    func lastSortChanged() { hasLastSort = Organize.lastSort() != nil }
}
