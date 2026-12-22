import SwiftUI

/// The source list in Settings and History. It is the system's own list, so the
/// material, selection colour, arrow keys and VoiceOver come from macOS.
///
///     NavigationSplitView {
///         CanopySidebar(selection: $page, groups: [pages, [advanced]]) { … header … }
///     } detail: { … }
struct CanopySidebar<Item: Hashable, Header: View>: View {
    struct Entry: Identifiable {
        let id: Item
        let title: String
        let symbol: String
        init(_ id: Item, _ title: String, symbol: String) {
            self.id = id
            self.title = title
            self.symbol = symbol
        }
    }

    @Binding private var selection: Item?
    private let groups: [[Entry]]
    private let width: CGFloat
    private let header: Header

    init(selection: Binding<Item?>, groups: [[Entry]], width: CGFloat = Theme.Size.settingsSidebar,
         @ViewBuilder header: () -> Header) {
        _selection = selection
        self.groups = groups
        self.width = width
        self.header = header()
    }

    var body: some View {
        List(selection: $selection) {
            ForEach(Array(groups.enumerated()), id: \.offset) { index, entries in
                if index > 0 { Divider().padding(.vertical, 2) }
                ForEach(entries) { entry in
                    Label { Text(entry.title) } icon: { SidebarSymbol(name: entry.symbol, isSelected: entry.id == selection) }
                        .font(.canopyBody)
                        .tag(entry.id)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top, spacing: 0) {
            header.frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, Theme.Space.l)
                .padding(.vertical, Theme.Space.s)
        }
        .navigationSplitViewColumnWidth(width)
    }
}

private struct SidebarSymbol: View {
    let name: String
    let isSelected: Bool
    /// Raised when macOS fills the selected row with the accent colour.
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        Image(systemName: name)
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(prominence == .increased ? .canopyOnAccent : isSelected ? .canopyAccentText : .canopyTextSecondary)
    }
}
