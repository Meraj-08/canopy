import Foundation

enum WindowPreviewRecovery {
    static func documentPath(_ location: String?) -> String? {
        guard let location, let url = URL(string: location), url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost",
              url.path.hasPrefix("/"), !url.path.isEmpty else { return nil }
        return url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Geometry may change while the preview is visible, but it cannot be used
    /// as evidence of identity. Recover only with a unique document in the same
    /// reviewed AX window and stable new geometry.
    static func startFrame(live: CGRect, secondRead: CGRect,
                           matchingDocuments: Int, includesReviewedWindow: Bool) throws -> CGRect {
        guard live == secondRead, WindowInspection.valid(live),
              matchingDocuments == 1, includesReviewedWindow else { throw DesktopError.focus }
        return live
    }
}
