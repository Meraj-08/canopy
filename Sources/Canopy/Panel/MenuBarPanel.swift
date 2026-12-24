import CanopyBrainClient
import SwiftUI

/// The menu bar popover: the same field and task as the panel, then four ways on.
struct MenuBarPanel<Approval: View>: View {
    let state: PanelState
    @Binding var mode: PipMode
    @Binding var text: String
    let perform: (PanelAction) -> Void
    var notesLine: String? = nil
    var notesNotice: String? = nil
    var actTitle: String = "Act"
    var chooseExecutionMode: ((BrainExecutionMode) -> Void)? = nil
    @ViewBuilder let approval: Approval

    var body: some View {
        VStack(spacing: 0) {
            PanelContent(state: state, isCompact: true, mode: $mode, text: $text, perform: perform,
                         approval: approval, notesLine: notesLine, notesNotice: notesNotice, actTitle: actTitle,
                         chooseExecutionMode: chooseExecutionMode)
            RowDivider(inset: 0)
            VStack(spacing: 0) {
                MenuRow(title: "Open Pip", symbol: "cloud") { perform(.openPip) }
                MenuRow(title: "History", symbol: "clock.arrow.circlepath") { perform(.openHistory) }
                MenuRow(title: "Settings…", symbol: "gearshape") { perform(.openSettings) }
                RowDivider(inset: 0).padding(.horizontal, 8).padding(.vertical, 4)
                MenuRow(title: "Quit Canopy", symbol: "power") { perform(.quit) }
            }
            .padding(6)
        }
        .frame(width: 340)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Canopy")
    }
}

extension MenuBarPanel where Approval == EmptyView {
    init(state: PanelState, mode: Binding<PipMode>, text: Binding<String>, perform: @escaping (PanelAction) -> Void) {
        self.init(state: state, mode: mode, text: text, perform: perform) { EmptyView() }
    }
}

private struct MenuRow: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @KitState private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: Theme.Space.s) {
                Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.canopyTextSecondary).frame(width: 20)
                Text(title).font(.canopyBody).foregroundStyle(.canopyText)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 28)
            .background(hovering ? .canopyHover : .clear, in: .rect(cornerRadius: Theme.Radius.small, style: .continuous))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
