import Foundation

/// Closed vocabulary for diagnostics that are safe to include in receipts.
/// Never derive a code by splitting localized or user-provided text.
public enum RunIssue: String, Codable, Sendable {
    case cancelled, timeout, duplicateAction, missingEvidence, budget, declined
    case permission, missingApplication, focusChanged, unsupportedWindow, partialWindow
    case webHumanCheck, webLoad, webTargetChanged, webNoEvidence, webBusy, invalidRequest
    case missingControl, multipleControls, staleControl, incompleteScan, uncertainInput
    case other
}

/// What the native adapter can attest about an effect crossing the input boundary.
/// `not_sent` is only for a proven zero-input path. `possibly_sent` stays unresolved
/// until an authorized readback. `observed_effect` requires independent evidence.
public enum DispatchCertainty: String, Codable, Equatable, Sendable {
    case notSent = "not_sent"
    case possiblySent = "possibly_sent"
    case observedEffect = "observed_effect"
}

/// The execution engine has no dependency on a platform, browser or app error type.
public protocol ClassifiedIssue: Error {
    var runIssue: RunIssue { get }
}
