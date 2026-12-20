import CanopyBrainClient
import SwiftUI

struct PointerToleranceSetting: View {
    @AppStorage(PointerTolerance.defaultsKey) private var storedValue = PointerTolerance.standard.rawValue

    var body: some View {
        Picker("Pointer Tolerance", selection: Binding(
            get: { PointerTolerance(storedValue: storedValue) },
            set: { storedValue = $0.rawValue }
        )) {
            Text("Standard").tag(PointerTolerance.standard)
            Text("Assistive").tag(PointerTolerance.assistive)
        }
        Text("Assistive allows small pointer jitter while watching for gradual drift. Applies the next time you start Drive.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}
