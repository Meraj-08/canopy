import AppKit
import CanopyBrainClient
import CanopyCore
import SwiftUI
import Testing
@testable import Canopy

struct ContrastTests {
    private typealias RGB = (Double, Double, Double)
    private struct Mode: CustomStringConvertible {
        let dark: Bool, contrast: Bool
        var description: String { (dark ? "dark" : "light") + (contrast ? ", more contrast" : "") }
    }
    private static let modes = [false, true].flatMap { dark in [false, true].map { Mode(dark: dark, contrast: $0) } }

    private func over(_ top: ThemeColor, _ base: RGB, _ mode: Mode) -> RGB {
        let c = top.value(dark: mode.dark, highContrast: mode.contrast)
        func mix(_ a: Double, _ b: Double) -> Double { a * c.alpha + b * (1 - c.alpha) }
        return (mix(c.red, base.0), mix(c.green, base.1), mix(c.blue, base.2))
    }

    private func ratio(_ a: RGB, _ b: RGB) -> Double {
        func light(_ c: RGB) -> Double {
            func f(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * f(c.0) + 0.7152 * f(c.1) + 0.0722 * f(c.2)
        }
        let (x, y) = (light(a), light(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// Every surface words can sit on. The floating panel is measured over the
    /// worst possible window behind it: black in light mode, white in dark.
    private func surfaces(_ mode: Mode) -> [(String, RGB)] {
        let black: RGB = (0, 0, 0), white: RGB = (1, 1, 1)
        let canvas = over(.canvas, black, mode), surface = over(.surface, black, mode)
        let panel = over(.panel, mode.dark ? white : black, mode)
        var all: [(String, RGB)] = [("canvas", canvas), ("surface", surface), ("panel", panel),
                                    ("sidebar", over(.sidebar, canvas, mode))]
        for (name, base) in [("canvas", canvas), ("surface", surface)] {
            for top in [ThemeColor.well, .hover, .accentTint] { all.append(("\(top) on \(name)", over(top, base, mode))) }
        }
        return all
    }

    @Test func everyTextColourIsReadableOnEverySurface() {
        for mode in Self.modes {
            for (name, surface) in surfaces(mode) {
                for text in [ThemeColor.text, .textSecondary, .textTertiary, .accentText] {
                    let value = ratio(over(text, surface, mode), surface)
                    #expect(value >= 4.5, "\(text) on \(name), \(mode): \(value)")
                }
            }
        }
    }

    @Test func statusWordsAreReadableOnTheirOwnTint() {
        let pairs: [(ThemeColor, ThemeColor)] = [(.accentText, .accentTint), (.success, .successTint),
                                                 (.caution, .cautionTint), (.danger, .dangerTint)]
        for mode in Self.modes {
            for (name, surface) in surfaces(mode) where !name.hasPrefix("accentTint") {
                for (text, tint) in pairs {
                    let base = over(tint, surface, mode)
                    let value = ratio(over(text, base, mode), base)
                    #expect(value >= 4.5, "\(text) on \(tint) on \(name), \(mode): \(value)")
                    let secondary = ratio(over(.textSecondary, base, mode), base)
                    #expect(secondary >= 4.5, "textSecondary on \(tint) on \(name), \(mode): \(secondary)")
                }
            }
        }
    }

    @Test func buttonsAndControlOutlinesStandOut() {
        for mode in Self.modes {
            let fill = over(.accentFill, (0, 0, 0), mode)
            #expect(ratio(over(.onAccent, fill, mode), fill) >= 4.5)
            for name in [ThemeColor.canvas, .surface] {
                let surface = over(name, (0, 0, 0), mode)
                for line in [ThemeColor.controlBorder, .accent, .target] {
                    let value = ratio(over(line, surface, mode), surface)
                    #expect(value >= 3, "\(line) on \(name), \(mode): \(value)")
                }
            }
        }
    }
}

@MainActor
@Suite(.serialized)
struct DesignRenderTests {
    nonisolated private static let looks: [RenderSupport.Look] = [.light, .dark, .init(reduceTransparency: true),
                                                                      .init(dark: true, reduceMotion: false),
                                                      .init(highContrast: true, reduceTransparency: true),
                                                      .init(dark: true, highContrast: true, reduceTransparency: true)]

    @Test func coloursFollowTheAppearance() throws {
        for look in Self.looks {
            for token in [ThemeColor.canvas, .surface, .text, .textSecondary, .danger] {
                let image = try RenderSupport.image(of: Rectangle().fill(Color(nsColor: token.nsColor)),
                                                    size: CGSize(width: 8, height: 8), look: look, settle: 0)
                let got = RenderSupport.pixel(image, x: 8, y: 8)
                let want = token.value(dark: look.dark, highContrast: look.highContrast)
                #expect(abs(Double(got.red) - want.red * 255) <= 2 && abs(Double(got.green) - want.green * 255) <= 2
                        && abs(Double(got.blue) - want.blue * 255) <= 2, "\(token) in \(look.name): \(got)")
            }
        }
    }

    @Test(arguments: looks)
    func componentSheet(look: RenderSupport.Look) throws {
        let image = try RenderSupport.image(of: ComponentSheet(), look: look)
        try RenderSupport.save(image, "components-\(look.name)")
        #expect(image.pixelsWide >= 1600)
        #expect(RenderSupport.colourCount(image) > 60)
    }

    /// Dark + Increase Contrast must keep the selected mode pill dark behind light text.
    @Test func selectedModePillStaysReadableInDarkHighContrast() throws {
        let look = RenderSupport.Look(dark: true, highContrast: true, reduceTransparency: true)
        let view = SegmentPicker.modes(.constant(.act)).padding(12).background(.canopyCanvas)
        let image = try RenderSupport.image(of: view, look: look, settle: 0)
        var dark = 0
        var total = 0
        for y in 28..<(image.pixelsHigh - 28) {
            for x in 28..<(image.pixelsWide / 3) {
                let c = RenderSupport.pixel(image, x: x, y: y)
                if max(c.red, c.green, c.blue) < 80 { dark += 1 }
                total += 1
            }
        }
        #expect(total > 0 && Double(dark) / Double(total) > 0.5)
    }

    /// An off switch must not look like an on switch in the pictures we review.
    @Test func switchesShowTheirColour() throws {
        let image = try RenderSupport.image(of: ToggleRow("Sounds", isOn: .constant(true)), size: CGSize(width: 200, height: 44))
        var blue = 0
        for y in 0..<image.pixelsHigh {
            for x in 300..<image.pixelsWide {
                let c = RenderSupport.pixel(image, x: x, y: y)
                if c.blue > c.red + 80 { blue += 1 }
            }
        }
        #expect(blue > 100)
    }

    @Test func sidebarSheet() throws {
        for image in try RenderSupport.pictures("sidebar", of: SidebarSheet(), size: Theme.Size.settings) {
            #expect(RenderSupport.colourCount(image) > 20)
        }
    }

    @Test func emptyStateSheet() throws {
        for image in try RenderSupport.pictures("empty-state", of: EmptyStateSheet(), size: CGSize(width: 480, height: 640)) {
            #expect(RenderSupport.colourCount(image) > 60)
        }
    }

    @Test func menuBarIconIsATemplateWithThreeDifferentShapes() throws {
        var shapes = Set<Data>()
        for style in PipMenuBarIcon.Style.allCases {
            let icon = PipMenuBarIcon.image(style)
            #expect(icon.isTemplate && icon.size.height <= 18)
            let image = try RenderSupport.image(of: Image(nsImage: icon), size: icon.size, settle: 0)
            shapes.insert(try #require(image.tiffRepresentation))
        }
        #expect(shapes.count == 3)
        #expect(PipMenuBarIcon.image(for: .noModel).accessibilityDescription == "Canopy, No model connected")
        for look in RenderSupport.Look.both {
            let image = try RenderSupport.image(of: MenuBarSheet(), look: look, settle: 0)
            try RenderSupport.save(image, "menu-bar-icon-\(look.name)")
        }
    }

    /// Wrapped text once pushed the whole view outside the picture.
    @Test func helperKeepsWrappedTextInsideThePicture() throws {
        let view = EmptyState("Pip", message: String(repeating: "wrapped words ", count: 12)) { Pip(.idle) } actions: {}
        let image = try RenderSupport.image(of: view, size: CGSize(width: 480, height: 300), settle: 0)
        #expect(RenderSupport.colourCount(image) > 60)
    }

    @Test func helperDrawsAtTheSizeAndScaleAsked() throws {
        let image = try RenderSupport.image(of: Color.red, size: CGSize(width: 30, height: 20), settle: 0)
        #expect(image.pixelsWide == 60 && image.pixelsHigh == 40)
    }

    /// Nothing the kit draws may need a window on screen or take the keyboard.
    @Test func renderingShowsNoWindow() throws {
        let before = NSApplication.shared.windows.filter(\.isVisible).count
        _ = try RenderSupport.image(of: Text("Pip"), settle: 0)
        #expect(NSApplication.shared.windows.filter(\.isVisible).count == before)
    }
}

private struct MenuBarSheet: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 16) {
                Image(systemName: "wifi"); Image(systemName: "battery.75percent")
                ForEach(PipMenuBarIcon.Style.allCases, id: \.self) { Image(nsImage: PipMenuBarIcon.image($0)) }
                Image(systemName: "magnifyingglass"); Text("Tue 22 Dec 14:05")
            }
            .font(.system(size: 13, weight: .medium))
            HStack(spacing: 30) {
                ForEach(PipMenuBarIcon.Style.allCases, id: \.self) {
                    Image(nsImage: PipMenuBarIcon.image($0)).resizable().frame(width: 84, height: 64)
                }
            }
        }
        .foregroundStyle(.canopyText)
        .padding(20)
        .background(.canopyCanvas)
    }
}

/// The kit put together: Pip over the panel, with nothing connected.
private struct EmptyStateSheet: View {
    @KitState private var mode = PipMode.act
    @KitState private var goal = ""

    var body: some View {
        VStack(spacing: 28) {
            EmptyState("No model connected", message: "Pip needs an AI model to work. Connect one you already use, or run one on this Mac.") {
                Pip(.noModel, width: 104, halo: true).padding(40)
            } actions: {
                Button("Connect a model") {}.buttonStyle(.canopyPrimary).controlSize(.large)
            }
            VStack(spacing: 6) {
                Pip(.idle, width: 56)
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        SegmentPicker.modes($mode)
                        Spacer()
                        ModelTag(place: .thisMac(model: "Qwen3-VL")) {}
                    }
                    TextField("Task", text: $goal, prompt: Text("Type a task").foregroundStyle(.canopyTextTertiary)).canopyField(isFocused: true)
                    Text("In Notes").font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                }
                .padding(16)
                .frame(width: Theme.Size.panelWidth)
                .canopyPanelSurface(shadow: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.canopyCanvas)
    }
}

private struct SidebarSheet: View {
    @KitState private var page: String? = "Models"

    var body: some View {
        HStack(spacing: 0) {
            CanopySidebar(selection: $page, groups: [
                [.init("General", "General", symbol: "gearshape"), .init("Models", "Models", symbol: "cpu"),
                 .init("Privacy", "Privacy", symbol: "hand.raised"), .init("Safety", "Safety", symbol: "shield.lefthalf.filled"),
                 .init("Voice", "Voice", symbol: "mic"), .init("History", "History", symbol: "clock.arrow.circlepath")],
                [.init("Advanced", "Advanced", symbol: "wrench.and.screwdriver")]
            ]) {
                Text("Canopy").font(.canopyHeadline)
            }
            .frame(width: Theme.Size.settingsSidebar)
            Divider()
            VStack(alignment: .leading, spacing: Theme.Space.xl) {
                Text("Models").font(.canopyTitle).foregroundStyle(.canopyText)
                CardSection("On this Mac", note: "Nothing leaves your Mac") {
                    ChoiceRow("Qwen3-VL · Ollama", detail: "Slower on a Mac with 16 GB of memory",
                              tags: [Tag("Ready", tone: .success)], isSelected: true, select: {})
                }
                Spacer()
            }
            .padding(Theme.Space.xl)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(.canopyCanvas)
        }
    }
}

private struct ComponentSheet: View {
    @KitState private var mode = PipMode.act
    @KitState private var on = true
    @KitState private var off = false
    @KitState private var goal = "Rename these notes by date"
    @KitState private var hindi = "मेरे नोट्स को तारीख़ के हिसाब से नाम दो"

    var body: some View {
        HStack(alignment: .top, spacing: 28) {
            VStack(alignment: .leading, spacing: 22) {
                type
                buttons
                tags
                fields
                CardSection("Steps") {
                    VStack(alignment: .leading, spacing: 10) {
                        StepRow("Opened Notes", mark: .checked)
                        StepRow("Typing “कल सुबह दस बजे मीटिंग”", mark: .working)
                        StepRow("Pressed Return", mark: .sent)
                        StepRow("Changed the title", detail: "Pip could not read it back", mark: .unsure)
                        StepRow("Close the window", mark: .skipped)
                        StepRow("Open the attachment", mark: .failed)
                    }
                    .padding(14)
                }
            }
            .frame(width: 400)
            VStack(alignment: .leading, spacing: 22) {
                CardSection("Models", note: "Switch any time", footer: "Pip asks only the model you pick.") {
                    ChoiceRow("Codex", detail: "Uses your Codex sign-in on this Mac",
                              tags: [Tag("Recommended", tone: .accent), Tag("Ready", tone: .success)],
                              isSelected: true, select: {}) {
                        Button("Check") {}.buttonStyle(.canopySecondary).controlSize(.small)
                    }
                    RowDivider(inset: 42)
                    ChoiceRow("Gemini", tags: [Tag("Sign in needed", tone: .caution)], isSelected: false, select: {}) {
                        Button("Sign in") {}.buttonStyle(.canopySecondary).controlSize(.small)
                    }
                    RowDivider(inset: 42)
                    ChoiceRow("Grok", tags: [Tag("Not installed")], isSelected: false, select: {}).disabled(true)
                }
                CardSection {
                    ToggleRow("Open at login", detail: "Pip waits in the menu bar", isOn: $on)
                    RowDivider()
                    ToggleRow("Share file names with OpenAI", isOn: $off)
                    RowDivider()
                    SettingRow("Accessibility", detail: "Lets Pip click and type in your apps", symbol: "accessibility") {
                        Tag("Allowed", tone: .success)
                    }
                }
                MessageCard(message: "OpenAI gets your request and the names of buttons and fields. It does not get your files, page text or pictures of the screen.",
                            symbol: "cloud.fill")
                MessageCard("Ollama is not running", message: "Nothing was changed. Start Ollama, or pick another model.",
                            tone: .caution) {
                    Button("Try again") {}.buttonStyle(.canopySecondary)
                    Button("Pick a model") {}.buttonStyle(.canopyQuiet)
                }
                approval
            }
            .frame(width: 440)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.canopyCanvas)
    }

    private var type: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Meet Pip").font(.canopyLargeTitle)
            Text("Send this email? · ईमेल भेजें?").font(.canopyTitle)
            Text("On this Mac").font(.canopyHeadline)
            Text("Tell Pip what you want in your own words.").font(.canopyBody)
            Text("You can stop it at any moment.").font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
            Text("Today, 14:05 · 00:42").font(.canopyCaption).foregroundStyle(.canopyTextTertiary)
        }
        .foregroundStyle(.canopyText)
    }

    private var buttons: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button("Continue") {}.buttonStyle(.canopyPrimary).controlSize(.large)
                Button("Not now") {}.buttonStyle(.canopySecondary).controlSize(.large)
                Button("Skip") {}.buttonStyle(.canopyQuiet).controlSize(.large)
            }
            HStack(spacing: 8) {
                Button("Allow once") {}.buttonStyle(.canopyPrimary)
                Button("Decline") {}.buttonStyle(.canopySecondary)
                Button("Clear history…") {}.buttonStyle(.canopyDanger)
                StopButton {}
            }
            HStack(spacing: 8) {
                Button("Connect") {}.buttonStyle(.canopyPrimary).disabled(true)
                Button("Use") {}.buttonStyle(.canopySecondary).controlSize(.small)
                Button {} label: { Label("Speak", systemImage: "mic.fill") }.buttonStyle(.canopyIcon)
                Button {} label: { Label("More", systemImage: "ellipsis") }.buttonStyle(.canopyIcon)
                Keycap("⌃"); Keycap("Space"); Keycap("Esc")
            }
        }
    }

    private var tags: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Tag("Not signed in"); Tag("Review edit", tone: .accent); Tag("Ready", tone: .success)
            }
            HStack(spacing: 6) {
                Tag("Not allowed", tone: .caution); Tag("Can’t be undone", tone: .danger)
                BusyRing(); LiveDot()
            }
            HStack(spacing: 2) {
                ModelTag(place: .thisMac(model: "Qwen3-VL")) {}
                ModelTag(place: .online(model: "GPT-6 Luna", company: "OpenAI")) {}
                ModelTag(place: .none) {}
            }
            StepDots(current: 2, total: 4)
        }
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 10) {
            SegmentPicker.modes($mode)
            TextField("Type a task", text: $goal).canopyField(isFocused: false)
            TextField("Type a task", text: $hindi).canopyField(isFocused: true)
        }
    }

    private var approval: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Tag("Can’t be undone", tone: .danger)
                Text("Send this email?").font(.canopyTitle).foregroundStyle(.canopyText)
                VStack(spacing: 0) {
                    FactRow("To", "team@example.com")
                    RowDivider()
                    FactRow("Subject", "मंगलवार की योजना")
                }
                .canopyCard()
                Text("Hi all, the plan for Tuesday is attached.").font(.canopyMono).foregroundStyle(.canopyText)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading).canopyWell()
            }
            .padding(Theme.Space.l)
            CountdownBar(secondsLeft: 21, total: 30)
            HStack {
                Text("21 seconds left").font(.canopyCallout.monospacedDigit()).foregroundStyle(.canopyTextSecondary)
                Spacer()
                Button {} label: { HStack(spacing: 6) { Text("Decline"); Keycap("Esc") } }.buttonStyle(.canopySecondary)
                Button("Allow once") {}.buttonStyle(.canopyPrimary)
            }
            .padding(Theme.Space.l)
        }
        .canopyPanelSurface(radius: Theme.Radius.dialog, shadow: true)
    }
}
