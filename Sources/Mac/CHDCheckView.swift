// Converterator — the Check Against Redump window (the checking itself is in Core/CHDCheck.swift).
import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct CHDCheckView: View {
    @ObservedObject private var m = CHDCheck.shared
    @ObservedObject private var redump = RedumpDB.shared
    @ObservedObject private var c = Converter.shared
    @State private var confirmRename = false
    @State private var dropTargeted = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Check CHDs and GameCube/Wii RVZs you already have against Redump's list of known good dumps. Each CHD is unpacked to a temporary folder, checked, and the temporary files deleted, so it takes a little while and needs free space for one disc. An RVZ is checked without unpacking (turn on GameCube and Wii in Settings → Redump DAT files).")
                .foregroundStyle(.secondary)
            if redump.index.isEmpty {
                HStack {
                    Label(redump.isLoading || redump.isDownloading ? "Loading Redump DATs…" : "No Redump DATs loaded yet.",
                          systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    SettingsLink { Text("Open Settings…") }
                }
            }
            HStack {
                Button("Add Files…") { pick(folders: false) }
                Button("Choose Folder…") { pick(folders: true) }
                Button("Clear") { m.clear() }.disabled(m.isRunning || m.items.isEmpty)
                Spacer()
                Toggle("Check again if checked before", isOn: $m.recheck).disabled(m.isRunning)
                if m.isRunning {
                    Button("Stop") { m.cancel() }
                } else {
                    Button("Check") { m.start() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!m.items.contains { $0.state == .waiting } || redump.index.isEmpty || c.chdman == nil)
                }
            }
            .disabled(false)
            list
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 3).opacity(dropTargeted ? 1 : 0))
                .dropDestination(for: URL.self) { urls, _ in m.add(urls); return true } isTargeted: { dropTargeted = $0 }
            if !m.message.isEmpty { Text(m.message).font(.callout) }
            HStack {
                Button("Rename \(m.renameable.count) to Redump Names…") { confirmRename = true }
                    .disabled(m.renameable.isEmpty || m.isRunning)
                Spacer()
                Button("Back to Converterator") {
                    openWindow(id: "main")
                    dismissWindow(id: "library")
                }
            }
        }
        .padding(16)
        .frame(minWidth: 600, minHeight: 440)
        .alert("Rename \(m.renameable.count) CHD\(m.renameable.count == 1 ? "" : "s") to their Redump names?", isPresented: $confirmRename) {
            Button("Rename") { m.renameMatches() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Each matching CHD or RVZ gets its Redump game's name, for example “Armored Core (USA).chd”. Any .m3u playlist next to it is updated. A file is left alone if one with the new name already exists.")
        }
    }

    private var list: some View {
        List {
            if m.items.isEmpty {
                Text("Drop .chd files or folders here.").foregroundStyle(.secondary)
            }
            ForEach(m.items) { item in
                HStack(spacing: 10) {
                    icon(item).frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        if item.state == .checking { ProgressView(value: item.progress).controlSize(.small) }
                        Text(detail(item)).font(.caption)
                            .foregroundStyle(item.state == .failed ? Color.red : Color.secondary)
                            .lineLimit(2)
                    }
                }
                .contextMenu { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } }
            }
        }
    }

    @ViewBuilder private func icon(_ item: CHDCheck.Item) -> some View {
        switch item.state {
        case .waiting: Image(systemName: "clock").foregroundStyle(.secondary)
        case .checking: ProgressView().controlSize(.small)
        case .failed: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .done:
            if item.result?.isMatch == true { Image(systemName: "checkmark.seal.fill").foregroundStyle(.green) }
            else { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
        }
    }

    private func detail(_ item: CHDCheck.Item) -> String {
        switch item.state {
        case .waiting: return "Waiting"
        case .checking: return item.progress < 0.6 ? "Unpacking — \(Int(item.progress / 0.6 * 100))%" : "Checking — \(Int((item.progress - 0.6) / 0.4 * 100))%"
        case .failed: return item.error ?? "Failed"
        case .done:
            guard let r = item.result else { return "" }
            var text = r.long.replacingOccurrences(of: "Redump: ", with: "")
            if item.remembered { text += " · checked before" }
            if let n = item.suggestedName { text += " · can be renamed to “\(n).chd”" }
            return text
        }
    }

    private func pick(folders: Bool) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = !folders
        panel.canChooseDirectories = folders
        if !folders { panel.allowedContentTypes = [UTType(filenameExtension: "chd"), UTType(filenameExtension: "rvz")].compactMap { $0 } }
        panel.message = folders ? "Choose a folder of CHDs and RVZs (subfolders are included)" : "Choose CHD or RVZ files to check"
        let done: (NSApplication.ModalResponse) -> Void = { if $0 == .OK { m.add(panel.urls) } }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }
}
