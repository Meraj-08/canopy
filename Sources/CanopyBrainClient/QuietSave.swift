import Foundation

/// Section 6: saving a never-saved TextEdit document made by this task to a new
/// file in a private Desktop, Documents or Downloads folder.
/// Save As on an existing file and plain Save over an existing file always ask.
enum QuietSave {
    struct Facts: Equatable, Sendable {
        var bundle = ""
        var appleSigned = false
        /// The document window was created by this task and has never been saved.
        var madeByTask = false
        var documentWasNeverSaved = false
        /// The native Save sheet/panel on that window, with no Replace alert.
        var isNativeSavePanel = false
        var hasReplaceAlert = false
        var buttonLabel = ""
        var folder: URL?
        var fileName: String?
        /// Extension the panel will append if omitted (e.g. "txt" or "rtf").
        var panelExtension: String?
        var home: URL = FileManager.default.homeDirectoryForCurrentUser
        /// Override for testing path existence checks cleanly.
        var folderFactsOverride: PrivatePlace.Facts?
    }

    private static let allowedRoots: Set<String> = ["Desktop", "Documents", "Downloads"]
    private static let allowedExtensions: Set<String> = ["txt", "rtf"]

    static func risk(_ facts: Facts) -> ActionRisk {
        guard facts.bundle == "com.apple.TextEdit", facts.appleSigned,
              facts.madeByTask, facts.documentWasNeverSaved,
              facts.isNativeSavePanel, !facts.hasReplaceAlert,
              facts.buttonLabel == "Save",
              let folder = facts.folder,
              let fileName = facts.fileName else {
            return .ask("Saving can create or replace a file. Review this step first.")
        }
        let placeFacts = facts.folderFactsOverride ?? PrivatePlace.facts(folder, home: facts.home)
        guard PrivatePlace.isPrivate(placeFacts),
              let parts = placeFacts.parts, let root = parts.first,
              allowedRoots.contains(root),
              !parts.contains(where: { $0.hasPrefix(".") || $0.caseInsensitiveCompare("Library") == .orderedSame }) else {
            return .ask("Canopy can only save quietly inside a private Desktop, Documents or Downloads folder.")
        }
        guard let candidates = candidatePaths(folder: folder, fileName: fileName, panelExtension: facts.panelExtension),
              !candidates.isEmpty else {
            return .ask("Check the file name and extension before saving.")
        }
        for path in candidates {
            guard MadeFolder.isFree(path) else {
                return .ask("A file with that name already exists.")
            }
        }
        return .run
    }

    /// Returns all paths that must not exist before pressing Save, including
    /// the extension the app may append. Returns nil if the name is invalid.
    static func candidatePaths(folder: URL, fileName: String, panelExtension: String?) -> [URL]? {
        let trimmed = fileName
        guard !trimmed.isEmpty, trimmed.utf8.count <= 200,
              !trimmed.hasPrefix("."), !trimmed.contains("/"), !trimmed.contains(":"),
              trimmed.first?.isWhitespace == false, trimmed.last?.isWhitespace == false,
              PromptInjectionFilter().redactSecrets(trimmed).redactionCount == 0 else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: false
            default: true
            }
        }) else { return nil }

        let ns = trimmed as NSString
        let ext = ns.pathExtension.lowercased()
        let normalizedPanelExt = panelExtension?.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased()
        if !ext.isEmpty {
            guard allowedExtensions.contains(ext) else { return nil }
            let base = ns.deletingPathExtension
            guard !base.isEmpty, !base.hasPrefix(".") else { return nil }
            var paths = [folder.appending(path: trimmed)]
            if let normalizedPanelExt, allowedExtensions.contains(normalizedPanelExt), normalizedPanelExt != ext {
                paths.append(folder.appending(path: trimmed + "." + normalizedPanelExt))
            }
            return paths
        }
        guard let normalizedPanelExt, allowedExtensions.contains(normalizedPanelExt) else { return nil }
        return [folder.appending(path: trimmed), folder.appending(path: trimmed + "." + normalizedPanelExt)]
    }

    /// Readback: the new file exists on disk as a regular file and the window now shows that path.
    static func verifySaved(expectedPath: URL, windowDocument: String?) -> Bool {
        var st = stat()
        guard lstat(expectedPath.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return false }
        guard let windowDocument,
              let docURL = windowDocument.hasPrefix("/") ? URL(fileURLWithPath: windowDocument) : URL(string: windowDocument),
              docURL.isFileURL else { return false }
        return docURL.resolvingSymlinksInPath().standardizedFileURL == expectedPath.resolvingSymlinksInPath().standardizedFileURL
    }
}
