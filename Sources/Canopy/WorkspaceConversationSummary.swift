import Foundation
import SwiftUI

struct WorkspaceConversationSummary: View {
    let summary: ConversationSummary
    let expanded: Bool
    let openSource: (UUID) -> Void
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Earlier conversation")
                    .font(.callout.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(expanded ? "Collapse earlier turns" : "Show all \(summary.compactedCount) earlier turns", action: toggle)
                    .buttonStyle(.link)
            }
            if !expanded {
                ForEach(summary.sections) { section in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: section.id.rawValue)
                            .font(.caption.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        ForEach(section.items) { item in
                            HStack(alignment: .firstTextBaseline) {
                                VStack(alignment: .leading, spacing: 2) {
                                    if let goal = item.goal, goal != item.detail { Text(verbatim: goal) }
                                    Text(verbatim: item.detail).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 12)
                                Button("Turn \(item.turn)") { openSource(item.id) }
                                    .buttonStyle(.link)
                                    .accessibilityLabel("Open source turn \(item.turn)")
                            }
                            .font(.callout)
                        }
                        if section.count > section.items.count {
                            Text("\(section.count - section.items.count) more in earlier turns")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
    }
}
