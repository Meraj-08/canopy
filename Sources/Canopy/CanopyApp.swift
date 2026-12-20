import AppKit
import SwiftUI

@MainActor
final class MenuBarPopoverModel: ObservableObject {
    @Published var commandText = ""
}

@main
struct CanopyApp: App {
    @StateObject private var popover = MenuBarPopoverModel()
    @StateObject private var liveSession = LiveSessionController()
    @StateObject private var telemetryModel = TelemetryDashboardModel()

    init() {
        if CommandLine.arguments.contains("--mascot-render-test") {
            exit(CanopyMascot.renderSmokeTest() ? 0 : 1)
        }
    }

    var body: some Scene {
        Window("Canopy", id: "main") {
            WorkspaceView(liveSession: liveSession)
                .onAppear { NSApp.activate(ignoringOtherApps: true) }
        }.windowResizability(.contentSize)

        Window("Canopy Setup", id: "onboarding") {
            OnboardingView {
                NSApp.keyWindow?.close()
            }
        }.windowResizability(.contentSize)

        Window("Canopy Telemetry & Safety", id: "telemetry") {
            TelemetryDashboardView(model: telemetryModel) {
                liveSession.emergencyStop()
            }
            .onAppear {
                telemetryModel.syncFromLiveSession(
                    spentUSD: liveSession.spentUSD,
                    maxUSD: liveSession.maxUSD,
                    redactionCount: liveSession.redactionCount
                )
            }
        }.windowResizability(.contentSize)

        Settings {
            CanopySettingsView(liveSession: liveSession)
        }

        MenuBarExtra("Canopy", systemImage: "leaf.fill") {
            MenuBarHost(popover: popover, liveSession: liveSession)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarHost: View {
    @ObservedObject var popover: MenuBarPopoverModel
    @ObservedObject var liveSession: LiveSessionController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            MenuBarPopoverView(
                commandText: $popover.commandText,
                executionMode: Binding(
                    get: { liveSession.activeMode },
                    set: { liveSession.selectMode($0) }
                ),
                micEnabled: Binding(
                    get: { liveSession.micEnabled },
                    set: { liveSession.setMicrophoneEnabled($0) }
                ),
                screenCaptureEnabled: Binding(
                    get: { liveSession.screenCaptureEnabled },
                    set: { liveSession.setScreenCaptureEnabled($0) }
                ),
                isRunning: liveSession.isRunning,
                spentUSD: liveSession.spentUSD,
                maxUSD: liveSession.maxUSD,
                redactionCount: liveSession.redactionCount,
                onRun: {
                    let trimmed = popover.commandText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, !liveSession.isRunning else { return }
                    liveSession.sendCommand(trimmed, mode: liveSession.activeMode)
                    popover.commandText = ""
                },
                onUndo: { liveSession.requestUndo() },
                onStop: { liveSession.emergencyStop() },
                onOpenMain: {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                },
                onOpenOnboarding: {
                    openWindow(id: "onboarding")
                    NSApp.activate(ignoringOtherApps: true)
                }
            )
            PlannerModelPicker(session: liveSession)
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
            if !liveSession.statusLine.isEmpty {
                Text(liveSession.statusLine)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
            }
            Divider()
            HStack {
                Spacer()
                Button("Quit Canopy") {
                    liveSession.shutdownOnQuit()
                    NSApp.terminate(nil)
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }
}
