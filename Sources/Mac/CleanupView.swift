// Converterator — the Clean Up Originals window (the matching and moving is in Core/Cleanup.swift).
import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct CleanupView: View {
    @ObservedObject private var m = Cleanup.shared
    @ObservedObject private var c = Converter.shared
    @State private var confirm = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Find disc images that already have their CHDs, and move them to the Trash.")
                .foregroundStyle(.secondary)
            HStack {
                Text(m.folder?.path(percentEncoded: false) ?? "No folder chosen")
                    .lineLimit(1).truncationMode(.head)
                    .foregroundStyle(m.folder == nil ? .secondary : .primary)
                Spacer()
                Button("Choose Folder…", action: chooseFolder)
                    .disabled(m.phase == .scanning || m.phase == .working)
            }
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(16)
        .frame(minWidth: 560, minHeight: 420)
        .alert("Move \(m.selected.count) item\(m.selected.count == 1 ? "" : "s") (\(formatBytes(m.selectedBytes))) to the Trash?",
               isPresented: $confirm) {
            Button("Move to Trash", role: .destructive) { m.run() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(m.verifyFirst
                 ? "Each CHD is verified first. Anything whose CHD fails is kept. You can put files back from the Trash."
                 : "You can put them back from the Trash.")
        }
    }

    @ViewBuilder private var content: some View {
        switch m.phase {
        case .idle:
            Text("Choose a folder to look in. Subfolders are included. A file counts as converted when its CHD (or, for a multi-disc PBP, every CHD in its .m3u) is next to it\(c.outputDir == nil ? "" : " or in your Save to: folder").")
                .foregroundStyle(.secondary)
        case .scanning:
            HStack { ProgressView().controlSize(.small); Text(m.status) }
        case .review:
            if m.items.isEmpty {
                Text("Nothing to clean up: no disc images here have a matching CHD.").foregroundStyle(.secondary)
            } else {
                review
            }
        case .working:
            VStack(alignment: .leading, spacing: 8) {
                Text(m.status).lineLimit(1).truncationMode(.middle)
                ProgressView(value: m.progress)
                Button("Stop") { m.cancel() }
            }
        case .done:
            VStack(alignment: .leading, spacing: 8) {
                Text(m.summary)
                HStack {
                    Button("Back to Converterator", action: backToMain)
                        .keyboardShortcut(.defaultAction)
                    Button("Clean Up Another Folder…", action: chooseFolder)
                }
                if !m.items.isEmpty { review }
            }
        }
    }

    private var review: some View {
        VStack(alignment: .leading, spacing: 8) {
            if m.ambiguous > 0 {
                Text("\(m.ambiguous) more left out: they share a CHD name with another file, so it's unclear which one the CHD was made from.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("\(m.items.count) converted item\(m.items.count == 1 ? "" : "s") found. \(m.selected.count) selected, \(formatBytes(m.selectedBytes)).")
                Spacer()
                Button("Select All") { for i in m.items.indices { m.items[i].include = true } }
                Button("Select None") { for i in m.items.indices { m.items[i].include = false } }
            }
            .font(.callout)
            List {
                ForEach($m.items) { $item in
                    Toggle(isOn: $item.include) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.source.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Text(itemDetail(item)).font(.caption)
                                .foregroundStyle(item.problem == nil ? Color.secondary : Color.red)
                                .lineLimit(1).truncationMode(.middle)
                        }
                    }
                    .contextMenu {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.source]) }
                        Button("Show CHD in Finder") { NSWorkspace.shared.activateFileViewerSelecting(item.chds) }
                    }
                }
            }
            HStack {
                Toggle("Verify each CHD before moving its originals", isOn: $m.verifyFirst)
                Spacer()
                Button("Move to Trash…") { confirm = true }
                    .disabled(m.selected.isEmpty || c.isRunning || (m.verifyFirst && c.chdman == nil))
                    // Return means "Back to Converterator" once the cleanup is done.
                    .keyboardShortcut(m.phase == .review ? .defaultAction : nil)
            }
            if c.isRunning {
                Text("Wait for the current batch to finish before cleaning up.").font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func itemDetail(_ item: Cleanup.Item) -> String {
        if let p = item.problem { return p }
        let extra = item.files.count - 1
        let files = extra > 0 ? " + \(extra) track file\(extra == 1 ? "" : "s")" : ""
        let chd = item.chds.count == 1 ? item.chds[0].lastPathComponent : "\(item.chds.count) CHDs"
        return "\(formatBytes(item.bytes))\(files) · converted to \(chd)"
    }

    /// Brings the main window forward (reopening it if it was closed) and closes this one.
    private func backToMain() {
        m.reset()   // next time, the window starts fresh
        openWindow(id: "main")
        dismissWindow(id: "library")
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.prompt = "Look Here"
        panel.message = "Choose a folder to look for disc images that already have CHDs"
        let window = NSApp.keyWindow
        let done: (NSApplication.ModalResponse) -> Void = { if $0 == .OK, let url = panel.url { m.scan(url) } }
        if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }
}
