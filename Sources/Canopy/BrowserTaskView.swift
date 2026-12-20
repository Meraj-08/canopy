import CanopyBrowser
import SwiftUI

/// Presented only from the workspace's explicit Browser lookup action.
struct BrowserTaskView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .padding([.top, .trailing], 18)
            VideoLookupView()
        }
    }
}
