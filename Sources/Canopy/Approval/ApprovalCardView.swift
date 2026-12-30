import AppKit
import SwiftUI

/// The one card for every question. The heading, the warning, the time left and
/// both buttons stay in view. Only the part between them scrolls.
///
/// Neither button has a shortcut or starts out chosen, and both look alike.
struct ApprovalCardView: View {
    static let maxHeight: CGFloat = 500
    @ObservedObject var session: ApprovalSession
    var actionsAbove = false
    var allowOnLeft = false
    @KitState private var pressing = false

    private var card: ApprovalCard { session.card }

    static func width(_ card: ApprovalCard) -> CGFloat {
        if case .position = card.situation { Theme.Size.approvalWidthWithPicture } else { Theme.Size.approvalWidth }
    }

    var body: some View {
        ApprovalStack(maxHeight: Self.maxHeight) {
            if actionsAbove { actions }
            heading
            if !card.details.isEmpty { reading.layoutValue(key: ApprovalStack.Scrolls.self, value: true) }
            footer
        }
        .frame(width: Self.width(card))
        .canopyPanelSurface(radius: Theme.Radius.dialog)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Canopy asks")
    }

    /// The button draws itself and answers assistive tools. Clicks go to the
    /// surface over it, which can tell where they come from.
    private var yesButton: some View {
        let phase = session.editPhase
        return Button(card.yes) { session.sayYes(phase: phase) }
            .disabled(!session.canSayYes)
            .accessibilityHint(session.mustScroll ? "Read to the end first."
                               : card.yesAnswer == .allowed ? "Needs a mouse or trackpad click." : "")
            .opacity(pressing ? 0.7 : 1)
            .overlay {
                // A double-click on Finish review must not carry into Insert once.
                ApprovalClickSurface(isEnabled: session.canSayYes, singleClickOnly: card.isDraftInsertion || card.isPointerMove,
                                     pressing: { pressing = $0 },
                                     click: { session.sayYes(.realClick, phase: phase) })
            }
    }

    private var heading: some View {
        HStack(alignment: .top, spacing: Theme.Space.m) {
            Pip(.waitingApproval, width: 44)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(verbatim: card.title).font(.canopyTitle).foregroundStyle(.canopyText)
                    .accessibilityAddTraits(.isHeader)
                if let place = card.place {
                    Text(verbatim: place).font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                }
                if card.cannotBeUndone { Tag("Can’t be undone", tone: .danger).padding(.top, 2) }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(Theme.Space.l)
        .clipped()
    }

    private var reading: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                ForEach(Array(card.details.enumerated()), id: \.offset) { ApprovalDetailView(detail: $0.element) }
            }
            .padding(.horizontal, Theme.Space.l)
            .padding(.bottom, Theme.Space.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: ApprovalReach.self) { proxy in
                let shown = proxy.bounds(of: .scrollView) ?? .zero
                return ApprovalReach(length: proxy.size.height, seenTo: shown.maxY, visible: shown.height)
            } action: { reach in
                session.read(length: reach.length, seenTo: reach.seenTo, visible: reach.visible)
            }
        }
        .clipped()
    }

    private var actions: some View {
        HStack(spacing: Theme.Space.s) {
            if allowOnLeft { yesButton.id(session.editPhase) }
            else { Button(card.no) { session.sayNo() } }
            Spacer(minLength: Theme.Space.s)
            // Between the buttons, so the card keeps its height when the hint goes.
            VStack(spacing: 2) {
                if session.mustScroll {
                    Text("Scroll to see everything")
                        .font(.canopyCallout.weight(.medium)).foregroundStyle(.canopyAccentText)
                }
                Text(verbatim: ApprovalCard.timeLeft(session.secondsLeft))
                    .font(.canopyCaption).foregroundStyle(.canopyTextSecondary)
                    .accessibilityHidden(true)
            }
            .lineLimit(1)
            .fixedSize()
            .frame(height: 34)
            Spacer(minLength: Theme.Space.s)
            if allowOnLeft { Button(card.no) { session.sayNo() } }
            else { yesButton.id(session.editPhase) }
        }
        .buttonStyle(.canopySecondary)
        .controlSize(.large)
        .padding(Theme.Space.l)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !card.warnings.isEmpty {
                MessageCard(message: card.warnings.joined(separator: "\n"), tone: card.cannotBeUndone ? .danger : .caution)
                    .padding(.horizontal, Theme.Space.l)
                    .padding(.vertical, Theme.Space.m)
            }
            if let phase = session.editPhase {
                HStack {
                    Text(session.isWaiting ? "Waiting. The timer is still running." : "Wait keeps the timer running.")
                        .font(.canopyCallout)
                    Spacer()
                    Button(session.isWaiting ? "Continue" : "Wait") { session.toggleEditWait(for: phase) }
                        .buttonStyle(.canopySecondary)
                }
                .padding(.horizontal, Theme.Space.l)
                .padding(.bottom, Theme.Space.s)
            }
            CountdownBar(secondsLeft: session.secondsLeft, total: card.limit / .seconds(1))
            if !actionsAbove { actions }
        }
        // A line of its own, so scrolled text never seems to belong to the warning.
        .overlay(alignment: .top) { RowDivider(inset: 0) }
    }
}

struct ApprovalReach: Equatable {
    let length, seenTo, visible: CGFloat
}

/// Gives the heading and the footer all the height they ask for, and the part
/// that scrolls what is left.
struct ApprovalStack: Layout {
    struct Scrolls: LayoutValueKey { static let defaultValue = false }
    let maxHeight: CGFloat
    /// Enough for a few lines, however tall the rest is.
    var leastScroll: CGFloat = 110

    private func heights(_ width: CGFloat?, _ subviews: Subviews) -> [CGFloat] {
        let ideal = subviews.map { $0.sizeThatFits(.init(width: width, height: nil)).height }
        let fixed = zip(subviews, ideal).reduce(0) { $1.0[Scrolls.self] ? $0 : $0 + $1.1 }
        return zip(subviews, ideal).map { $0[Scrolls.self] ? min($1, max(leastScroll, maxHeight - fixed)) : $1 }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? Theme.Size.approvalWidth, height: heights(proposal.width, subviews).reduce(0, +))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for (view, height) in zip(subviews, heights(bounds.width, subviews)) {
            view.place(at: CGPoint(x: bounds.minX, y: y), proposal: .init(width: bounds.width, height: height))
            y += height
        }
    }
}

private struct ApprovalDetailView: View {
    let detail: ApprovalCard.Detail

    var body: some View {
        switch detail {
        case .facts(let facts):
            VStack(spacing: 0) {
                ForEach(Array(facts.enumerated()), id: \.offset) { index, fact in
                    if index > 0 { RowDivider() }
                    ApprovalFactRow(fact: fact)
                }
            }
            .canopyCard()
        case .text(let text, let title):
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                if let title {
                    Text(title).font(.canopyCallout.weight(.medium)).foregroundStyle(.canopyTextSecondary)
                }
                ApprovalExactText(text: text)
            }
        case .picture(let picture): ApprovalPictureView(picture: picture)
        case .steps(let steps):
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    if index > 0 { RowDivider() }
                    ApprovalStepView(number: index + 1, step: step)
                }
            }
            .canopyCard()
        }
    }
}

private struct ApprovalExactText: View {
    let text: String

    var body: some View {
        Text(verbatim: text.isEmpty ? "Empty" : text)
            .font(text.isEmpty ? .canopyCallout : .canopyMono)
            .foregroundStyle(text.isEmpty ? .canopyTextSecondary : .canopyText)
            .fixedSize(horizontal: false, vertical: true)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .canopyWell()
    }
}

/// Side by side while it is short. A long address gets the whole width.
private struct ApprovalFactRow: View {
    let fact: ApprovalCard.Fact

    var body: some View {
        if let value = fact.value, value.count > 36 {
            VStack(alignment: .leading, spacing: 3) {
                Text(fact.name).font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                Text(verbatim: value).font(.canopyBodyMedium).foregroundStyle(.canopyText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .accessibilityElement(children: .combine)
        } else {
            FactRow(fact.name, fact.value ?? "Pip can’t read this")
        }
    }
}

private struct ApprovalStepView: View {
    let number: Int
    let step: ApprovalCard.Step

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: "\(number)").font(.canopyCaption).foregroundStyle(.canopyTextSecondary)
                .frame(width: 14, alignment: .trailing)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Text(verbatim: step.title).font(.canopyBodyMedium).foregroundStyle(.canopyText)
                Text(verbatim: step.place).font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                if case .type(let text, _, let isFromRequest, _) = step.action {
                    ApprovalExactText(text: ApprovalText.exact(text))
                    if !isFromRequest { Tag("Written by Canopy", tone: .accent, symbol: "pencil") }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
    }
}

/// The whole picture with the spot marked, and the spot itself at full size.
private struct ApprovalPictureView: View {
    let picture: ApprovalCard.Picture

    var body: some View {
        if let image = NSImage(data: picture.data) {
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                Image(nsImage: image).resizable()
                    .aspectRatio(picture.size.width / picture.size.height, contentMode: .fit)
                    .overlay {
                        GeometryReader { area in
                            mark.position(x: picture.point.x * area.size.width / picture.size.width,
                                          y: picture.point.y * area.size.height / picture.size.height)
                        }
                    }
                    .clipShape(.rect(cornerRadius: Theme.Radius.control, style: .continuous))
                    .frame(maxWidth: .infinity, maxHeight: 190)
                    .accessibilityLabel("Picture of the window with the spot marked")
                Color.clear.frame(height: 76)
                    .overlay {
                        Image(nsImage: image).resizable()
                            .frame(width: picture.size.width, height: picture.size.height)
                            .offset(x: picture.size.width / 2 - picture.point.x, y: picture.size.height / 2 - picture.point.y)
                    }
                    .overlay { mark }
                    .clipShape(.rect(cornerRadius: Theme.Radius.control, style: .continuous))
                    .canopyWell()
                    .accessibilityLabel("The spot, close up")
            }
        }
    }

    /// Dark and light rings, so it shows on any picture.
    private var mark: some View {
        ZStack {
            Circle().stroke(.black, lineWidth: 5)
            Circle().stroke(.white, lineWidth: 3.5)
            Circle().stroke(.canopyTarget, lineWidth: 2.5)
        }
        .frame(width: 22, height: 22)
    }
}
