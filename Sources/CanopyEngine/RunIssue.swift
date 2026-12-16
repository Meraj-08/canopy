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

/// The execution engine has no dependency on a platform, browser or app error type.
public protocol ClassifiedIssue: Error {
    var runIssue: RunIssue { get }
}
