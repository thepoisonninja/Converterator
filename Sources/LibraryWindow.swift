// The Library window: the Library Report split into pages, and the library tools (Check Against Redump,
// Check for Damaged Files, Clean Up Originals), in one window with a sidebar.
import SwiftUI

enum LibraryPage: String, CaseIterable, Identifiable, Hashable {
    case overview, collection, copies, tidy, redump, damage, cleanup, artwork
    var id: String { rawValue }
    var title: String {
        switch self {
        case .overview: return "Overview"
        case .collection: return "Collection"
        case .copies: return "Copies and Versions"
        case .tidy: return "To Tidy Up"
        case .redump: return "Check Against Redump"
        case .damage: return "Check for Damage"
        case .artwork: return "Download Artwork"
        case .cleanup: return "Clean Up Originals"
        }
    }
    var symbol: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .collection: return "books.vertical"
        case .copies: return "doc.on.doc"
        case .tidy: return "checklist"
        case .redump: return "checkmark.seal"
        case .damage: return "waveform.path.ecg"
        case .artwork: return "photo.on.rectangle"
        case .cleanup: return "trash"
        }
    }
    var isReport: Bool { [.overview, .collection, .copies, .tidy].contains(self) }
}

/// Which page the Library window shows, so menus and buttons elsewhere can open it at the right one.
@MainActor
final class LibraryNav: ObservableObject {
    static let shared = LibraryNav()
    @Published var page: LibraryPage? = .overview
}

extension OpenWindowAction {
    /// Opens the Library window at a page.
    @MainActor func library(_ page: LibraryPage) {
        LibraryNav.shared.page = page
        self(id: "library")
    }
}

struct LibraryWindow: View {
    @ObservedObject private var nav = LibraryNav.shared
    @ObservedObject private var m = Library.shared
    @ObservedObject private var redumpCheck = CHDCheck.shared
    @ObservedObject private var damage = DamageCheck.shared

    var body: some View {
        NavigationSplitView {
            List(selection: $nav.page) {
                Section("Library Report") {
                    ForEach(LibraryPage.allCases.filter(\.isReport)) { p in
                        Label(p.title, systemImage: p.symbol).tag(p).badge(badge(p))
                    }
                }
                Section("Tools") {
                    ForEach(LibraryPage.allCases.filter { !$0.isReport }) { p in
                        Label(p.title, systemImage: p.symbol).tag(p).badge(badge(p))
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 210)
        } detail: {
            Group {
                switch nav.page ?? .overview {
                case .redump: CHDCheckView()
                case .damage: DamageCheckView()
                case .artwork: ArtworkView()
                case .cleanup: CleanupView()
                case let p: LibraryView(page: p)
                }
            }
            .navigationTitle((nav.page ?? .overview).title)
        }
        .frame(minWidth: 860, minHeight: 540)
    }

    /// How many things a page lists, from the last report (0 shows no badge).
    private func badge(_ p: LibraryPage) -> Int {
        switch p {
        case .overview: return m.report?.damaged.count ?? 0
        case .copies: return (m.report?.identical.count ?? 0) + (m.report?.versions.count ?? 0)
        case .tidy:
            guard let r = m.report else { return 0 }
            return r.unconverted.count + r.leftovers.count + r.missingDiscs.count + r.patchOffers.count + r.needsPlaylist.count + r.missingSBI.count
        case .redump: return redumpCheck.isRunning ? redumpCheck.items.filter { $0.state == .waiting }.count : 0
        case .damage: return damage.items.filter { $0.state == .damaged }.count
        default: return 0
        }
    }
}
