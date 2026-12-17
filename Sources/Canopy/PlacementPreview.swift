import SwiftUI
import CanopyDesktop

struct PlacementPreview: View {
    let app: MacApp
    let placement: Placement
    let work: CGRect

    var body: some View {
        let target = placement.frame(in: work)
        GeometryReader { geometry in
            let sx = geometry.size.width / work.width
            let sy = geometry.size.height / work.height
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 5).fill(.secondary.opacity(0.12))
                RoundedRectangle(cornerRadius: 5)
                    .fill(.blue.opacity(0.18))
                    .overlay { RoundedRectangle(cornerRadius: 5).stroke(.blue) }
                    .overlay { Text(app.rawValue).font(.caption).lineLimit(1).padding(3) }
                    .frame(width: target.width * sx, height: target.height * sy)
                    .offset(x: (target.minX - work.minX) * sx, y: (target.minY - work.minY) * sy)
            }
        }
        .aspectRatio(work.width / work.height, contentMode: .fit)
        .frame(maxHeight: 120)
        .accessibilityLabel("Proposed position of " + app.rawValue + " · " + placement.rawValue)
    }
}
