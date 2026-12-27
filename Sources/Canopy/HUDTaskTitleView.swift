import SwiftUI

struct HUDTaskTitleView: View {
    let title: HUDTaskTitle

    var body: some View {
        Text(verbatim: title.rawValue)
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: Capsule())
            .accessibilityLabel(Text("Task title"))
            .accessibilityValue(Text(verbatim: title.rawValue))
    }
}
