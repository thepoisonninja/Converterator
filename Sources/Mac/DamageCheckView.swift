// Converterator — the Check for Damaged Files window (the checking is in Core/DamageCheck.swift).
import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct DamageCheckView: View {
    @ObservedObject private var m = DamageCheck.shared
    @ObservedObject private var c = Converter.shared
    @State private var dropTargeted = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Reads each CHD and GameCube/Wii disc (RVZ, WIA, GCZ) all the way through, to find damage from a failing drive, a bad copy or a bad download. Nothing is changed.")
                .foregroundStyle(.secondary)
            Text("A CHD carries checksums of everything in it, so any damage is found. A GameCube or Wii disc is compared with Redump when it matched before, and with what it was at its last check here. CSO, ZSO and PBP files carry no checksums, so they can't be checked.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Add Files…") { pick(folders: false) }
                Button("Choose Folder…") { pick(folders: true) }
                Button("Clear") { m.clear() }.disabled(m.isRunning || m.items.isEmpty)
                Spacer()
                Toggle("Check again if checked in the last \(DamageCheck.recentDays) days", isOn: $m.recheck).disabled(m.isRunning)
                if m.isRunning {
                    Button("Stop") { m.cancel() }
                } else {
                    Button("Check") { m.start() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!m.items.contains { $0.state == .waiting } || c.chdman == nil)
                }
            }
            list
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: 3).opacity(dropTargeted ? 1 : 0))
                .dropDestination(for: URL.self) { urls, _ in m.add(urls); return true } isTargeted: { dropTargeted = $0 }
            if !m.message.isEmpty { Text(m.message).font(.callout) }
            HStack {
                Button("Show \(m.damaged.count) Damaged in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(m.damaged.map(\.url))
                }
                .disabled(m.damaged.isEmpty)
                Spacer()
                Button("Back to Converterator") {
                    openWindow(id: "main")
                    dismissWindow(id: "library")
                }
            }
        }
        .padding(16)
        .frame(minWidth: 640, minHeight: 440)
    }

    private var list: some View {
        List {
            if m.items.isEmpty {
                Text("Drop CHD, RVZ, WIA or GCZ files or folders here.").foregroundStyle(.secondary)
            }
            ForEach(m.items) { item in
                HStack(spacing: 10) {
                    icon(item).frame(width: 20)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        if item.state == .checking {
                            if let p = item.progress { ProgressView(value: p).controlSize(.small) } else { ProgressView().progressViewStyle(.linear).controlSize(.small) }
                        }
                        Text(detail(item)).font(.caption)
                            .foregroundStyle(item.state == .damaged ? Color.red : Color.secondary)
                            .lineLimit(2)
                    }
                }
                .contextMenu { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) } }
            }
        }
    }

    @ViewBuilder private func icon(_ item: DamageCheck.Item) -> some View {
        switch item.state {
        case .waiting: Image(systemName: "clock").foregroundStyle(.secondary)
        case .checking: ProgressView().controlSize(.small)
        case .ok: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .damaged: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private func detail(_ item: DamageCheck.Item) -> String {
        switch item.state {
        case .waiting: return "Waiting · " + formatBytes(totalSize([item.url]))
        case .checking: return item.progress.map { "Reading — \(Int($0 * 100))%" } ?? "Reading…"
        case .ok:
            return item.remembered.map { "Undamaged when checked on \($0.formatted(date: .abbreviated, time: .omitted))" } ?? "Undamaged"
        case .damaged: return "Damaged: " + (item.why ?? "")
        case .failed: return "Couldn't check: " + (item.why ?? "")
        }
    }

    private func pick(folders: Bool) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = !folders
        panel.canChooseDirectories = folders
        if !folders { panel.allowedContentTypes = DamageCheck.extensions.compactMap { UTType(filenameExtension: $0) } }
        panel.message = folders ? "Choose a folder of games (subfolders are included)" : "Choose CHD, RVZ, WIA or GCZ files to check"
        let done: (NSApplication.ModalResponse) -> Void = { if $0 == .OK { m.add(panel.urls) } }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: done) } else { done(panel.runModal()) }
    }
}
