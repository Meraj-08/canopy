import AppKit
import Combine
import CryptoKit
import CanopyBrainClient
import CanopyOverlay
import CanopySpeech
import Foundation
import os
import SwiftUI

extension LiveSessionController {
    var voiceDraftPrivacyAllowed: Bool {
        activeMode != .drive && defaults.bool(forKey: "canopy.localOnly") &&
            !conversations.isPrivate && !external && hudVisible != false
    }

    func prepareVoiceDraftRecovery(route: VoiceRoute, target: DesktopTarget?) -> Bool {
        revokeVoiceDraftRecovery()
        guard route.language == "en", voiceDraftPrivacyAllowed, let target,
              let window = target.window, foreground() == target,
              WindowCaptureScope.focused(pid: target.pid, bundle: target.bundle, observedWindow: window) != nil else {
            return false
        }
        let binding = VoiceDraftBinding(recording: route.recording, captureGeneration: mediaGeneration,
                                        screenGeneration: screenGeneration, target: target)
        guard let remove = PipWatchFocus.install(pid: target.pid, observeElement: true, changed: { [weak self] in
            guard let self, self.voiceDraftBinding == binding else { return }
            self.revokeVoiceDraftRecovery()
        }) else { return false }
        removeVoiceDraftFocus = remove
        voiceDraftBinding = binding
        let recording = binding.recording
        voiceDraftActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.voiceDraftBinding?.recording == recording else { return }
                self.revokeVoiceDraftRecovery()
            }
        }
        return true
    }

    func currentVoiceDraftBinding(recheckPrivacy: Bool = false) -> VoiceDraftBinding? {
        guard voiceDraftPrivacyAllowed, isLiveStreaming, micEnabled, authority?.isActive == true,
              let binding = voiceDraftBinding, boundTarget == binding.target, let window = binding.target.window,
              binding.matches(recording: confirmedVoice?.recording, generation: mediaGeneration,
                              screenGeneration: screenGeneration, target: foreground())
        else { return nil }
        if recheckPrivacy && WindowCaptureScope.focused(
            pid: binding.target.pid, bundle: binding.target.bundle, observedWindow: window
        ) == nil { return nil }
        return binding
    }

    func presentVoiceDraftOffer(_ command: VoiceDraftCommand, recording: UUID, currentRecording: UUID?,
                                canStage: () -> Bool) {
        guard isLiveStreaming, recording == currentRecording else { return }
        guard activeMode != .drive, !isRunning, !nativeActionPending, !reviewedVoice.isActive,
              draft.pendingTranscript == nil, draft.text.isEmpty, voiceDraftReview.stage != .editing,
              canStage() else {
            updateVoiceFeedback(Self.voiceDraftRetry)
            return
        }
        voiceDraftReview.offer(command, now: .now)
        presentVoiceFeedback(Self.voiceDraftPrompt)
    }

    func updateVoiceFeedback(_ message: String) {
        presentVoiceFeedback(message)
        if voiceDraftReview.stage == .available { discardVoiceDraft() }
    }

    func expireVoiceDraft(now: ContinuousClock.Instant) {
        if !voiceDraftReview.isCurrent(now: now) { discardVoiceDraft() }
    }

    func revealVoiceDraft() -> Bool {
        guard !isRunning, !nativeActionPending, !reviewedVoice.isActive, draft.text.isEmpty, draft.pendingTranscript == nil,
              currentVoiceDraftBinding(recheckPrivacy: true) != nil,
              let text = voiceDraftReview.reveal(now: .now) else {
            discardVoiceDraft()
            return false
        }
        draft.load(text)
        draft.reviewingVoice = true
        return true
    }

    func discardVoiceDraft() {
        guard voiceDraftReview.stage != .idle else { return }
        if voiceDraftReview.stage == .editing {
            draft.text = ""
            draft.notice = ""
            draft.resetVoiceReview()
        }
        voiceDraftReview = VoiceDraftReview()
        if statusLine == Self.voiceDraftPrompt { statusLine = Self.voiceDraftRetry }
        if companion.statusText == Self.voiceDraftPrompt {
            companion.displayVoiceFeedback(Self.voiceDraftRetry)
            overlayController.update(annotations: annotationStore.items, companion: companion)
        }
    }

    func revokeVoiceDraftRecovery() {
        voiceDraftBinding = nil
        if let voiceDraftActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(voiceDraftActivationObserver)
            self.voiceDraftActivationObserver = nil
        }
        removeVoiceDraftFocus?()
        removeVoiceDraftFocus = nil
        discardVoiceDraft()
    }

    func presentVoiceFeedback(_ message: String) {
        guard isLiveStreaming,
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        statusLine = message
        companion.displayVoiceFeedback(message)
        overlayController.update(annotations: annotationStore.items, companion: companion)
    }
}
