import CanopyEngine
import CanopyBrowser
import CanopyDesktop

extension WebTaskError: ClassifiedIssue {
    public var runIssue: RunIssue {
        switch self {
        case .humanCheck: .webHumanCheck
        case .unavailable: .webLoad
        case .invalidRequest: .invalidRequest
        case .cancelled: .cancelled
        case .busy: .webBusy
        case .navigationChanged: .webTargetChanged
        case .noEvidence: .webNoEvidence
        }
    }
}

extension DesktopError: ClassifiedIssue {
    public var runIssue: RunIssue {
        switch self {
        case .missing: .missingApplication
        case .activation, .focus: .focusChanged
        case .permission: .permission
        case .unsupported: .unsupportedWindow
        case .partial: .partialWindow
        }
    }
}

extension ControlError: ClassifiedIssue {
    public var runIssue: RunIssue {
        switch self {
        case .missing: .missingControl
        case .ambiguous: .multipleControls
        case .stale: .staleControl
        case .blocked: .declined
        case .incomplete: .incompleteScan
        case .uncertain: .uncertainInput
        }
    }
}

extension WindowReader.Failure: ClassifiedIssue {
    public var runIssue: RunIssue {
        switch self {
        case .unsupported: .unsupportedWindow
        case .permission: .permission
        case .inactive, .changed: .focusChanged
        case .unsafe: .declined
        case .unavailable: .missingEvidence
        case .exhausted: .incompleteScan
        }
    }
}

extension WindowInspection.Failure: ClassifiedIssue {
    public var runIssue: RunIssue {
        switch self {
        case .inactive, .changed: .focusChanged
        case .unavailable: .missingEvidence
        }
    }
}
