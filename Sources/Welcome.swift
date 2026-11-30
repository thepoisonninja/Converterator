// The welcome screen, shown the first time the app opens (and from Help → Welcome to Converterator).
import SwiftUI
import AppKit

struct WelcomeView: View {
    var done: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 72, height: 72)
                Text("Welcome to Converterator").font(.title.weight(.semibold))
                Text("Disc images in, smaller games out.").foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 14) {
                item("opticaldisc", "Convert disc images",
                     "Drop games or whole folders on the window to make CHDs (RVZ for GameCube and Wii). For a PSP, PS2, PS Vita or Xbox, pick another format in the Make menu.")
                item("bandage", "Translations and patches",
                     "Drop a patch with its game, or choose a patches folder in Settings, and the CHD you get is the patched game.")
                item("checkmark.seal", "Checked against Redump",
                     "Each disc is checked against Redump's list of known good dumps as it's converted. Choose which systems' lists to download in Settings.")
                item("books.vertical", "Look after your library",
                     "File → Library shows what's converted, how much of each system you have, copies, damaged files, and box art for your frontend.")
            }
            .frame(maxWidth: 440)
            HStack {
                SettingsLink { Text("Open Settings…") }
                    .simultaneousGesture(TapGesture().onEnded { done() })
                Spacer()
                Button("Get Started", action: done)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .frame(maxWidth: 440)
        }
        .padding(28)
        .frame(width: 520)
    }

    private func item(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.title2).foregroundStyle(Color.accentColor).frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
