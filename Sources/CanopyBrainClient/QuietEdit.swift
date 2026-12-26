import AppKit
import Security

/// Text that may be typed without a question. The Mac decides from its own
/// facts, and any fact it cannot read means it asks. Nothing a planner writes
/// is an input here except the text itself, which can only add a question.
struct QuietEdit: Equatable, Sendable {
    enum Place: Equatable, Sendable {
        /// The document this task created. It has never been saved.
        case madeByTask
        /// A saved plain `.txt` document that nobody else can see.
        case privatePlainText
        /// A saved `.rtf` document that nobody else can see (insert only, never replace).
        case privateFile
        /// The name of a folder this task just made. The new name is free.
        case newFolderName
        /// Subject or body of a recipientless Mail draft this task created.
        case newMailDraft(QuietMail.Recipients)
        case unknown
    }

    var place = Place.unknown
    /// Apple's own code signature, not only the bundle ID.
    var appleSigned = false
    /// The whole window was read and holds no secure field, sheet or web page.
    var windowClear = false
    /// True when the TextEdit document is plain text (not rich text).
    var isPlainText = false
    /// Number of existing characters that would be replaced (must be <= 2048).
    var replacedCharacters = 0
    /// Whether the user can get replaced text back. Stays false until Canopy shows a Restore
    /// that outlives the executor, so replacing text always asks.
    var restoreAvailable = false

    func allows(_ text: String, into field: RiskControl, replaces: Bool) -> Bool {
        guard place != .unknown, appleSigned, windowClear else { return false }
        if place == .newFolderName {
            // Only the name the Finder made up is replaced.
            return field.bundle == "com.apple.finder" && field.role == "AXTextField" && field.surface == .window &&
                !field.web && field.page == nil && !field.secure && MadeFolder.isPlainName(text)
        }
        if case .newMailDraft(let recipients) = place {
            return QuietMail.allowsText(text, into: field, replaces: replaces, madeByTask: true,
                                        appleSigned: appleSigned, windowClear: windowClear, recipients: recipients)
        }
        guard field.bundle == "com.apple.TextEdit", field.role == "AXTextArea", field.surface == .window,
              !field.web, field.page == nil, !field.secure, !field.sensitiveWord else { return false }
        if replaces {
            // Section 4: plain text only (.txt in a private place, or plain-text made by task),
            // working Restore exists, and at most 2,048 characters replaced.
            let plainPlace = place == .privatePlainText || (place == .madeByTask && isPlainText)
            guard plainPlace, restoreAvailable, replacedCharacters > 0, replacedCharacters <= 2048 else { return false }
        }
        // This field is a document, so a new line cannot submit it. Tabs and
        // other separators still ask. So do codes, secrets and long text.
        let line = text.replacingOccurrences(of: "\n", with: " ")
        return ActionRisk.isRoutineEditableText(line, into: field, replaces: false)
    }
}

/// Whether nobody else can see a file. Anything unreadable is not private.
enum PrivatePlace {
    struct Facts: Equatable, Sendable {
        var isLocalVolume: Bool?
        var isCloudItem: Bool?
        /// Path parts below the home folder, after links are resolved. Nil when elsewhere.
        var parts: [String]?
    }

    /// Folders that other people, sync services or apps can read, as they are usually named.
    private static let shared = ["cloudstorage", "mobile documents", "library", "public", "dropbox", "google drive", "onedrive",
                                 "box", "box sync", "icloud drive", "nextcloud", "owncloud", "syncthing", "sync", "mega", "pcloud drive"]

    static func isPrivate(_ facts: Facts) -> Bool {
        guard facts.isLocalVolume == true, facts.isCloudItem == false, let parts = facts.parts, !parts.isEmpty else { return false }
        return !parts.contains { part in
            let name = part.lowercased()
            return name.hasPrefix(".") || shared.contains { name == $0 || name.hasPrefix($0 + " ") || name.hasPrefix($0 + "-") }
        }
    }

    static func facts(_ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Facts {
        let file = url.resolvingSymlinksInPath().standardizedFileURL
        var st = stat()
        guard lstat(file.path, &st) == 0 else { return Facts() }
        let homeURL = home.resolvingSymlinksInPath().standardizedFileURL
        let base = homeURL.pathComponents
        let path = file.pathComponents
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .isUbiquitousItemKey,
                                         .ubiquitousItemIsSharedKey, .ubiquitousItemDownloadingStatusKey]
        guard let values = try? file.resourceValues(forKeys: keys) else { return Facts() }
        var cloud = values.isUbiquitousItem == true || values.ubiquitousItemIsShared == true ||
            values.ubiquitousItemDownloadingStatus != nil || FileManager.default.isUbiquitousItem(at: file)
        let insideHome = path.count > base.count && Array(path.prefix(base.count)) == base
        if !cloud, insideHome {
            var ancestor = file.deletingLastPathComponent()
            while ancestor.pathComponents.count > base.count {
                guard let parentValues = try? ancestor.resourceValues(forKeys: keys) else {
                    return Facts(isLocalVolume: values.volumeIsLocal, isCloudItem: nil, parts: Array(path.dropFirst(base.count)))
                }
                if parentValues.volumeIsLocal != true || parentValues.isUbiquitousItem == true ||
                    parentValues.ubiquitousItemIsShared == true || parentValues.ubiquitousItemDownloadingStatus != nil ||
                    FileManager.default.isUbiquitousItem(at: ancestor) {
                    cloud = true
                    break
                }
                ancestor = ancestor.deletingLastPathComponent()
            }
        }
        return Facts(isLocalVolume: values.volumeIsLocal, isCloudItem: cloud,
                     parts: insideHome ? Array(path.dropFirst(base.count)) : nil)
    }

    /// Plain documents only. A script or page can run or publish what is typed into it.
    static func isPrivateDocument(_ reference: String?) -> Bool {
        privateDocumentExtension(reference) != nil
    }

    /// Returns "txt" or "rtf" when the reference is a proven private plain/rich TextEdit document.
    static func privateDocumentExtension(_ reference: String?) -> String? {
        guard let reference, let url = reference.hasPrefix("/") ? URL(fileURLWithPath: reference) : URL(string: reference),
              url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? "") else { return nil }
        let ext = url.pathExtension.lowercased()
        guard ["txt", "rtf"].contains(ext), isPrivate(facts(url)) else { return nil }
        return ext
    }
}

/// A bundle ID can be copied. Apple's signature cannot.
enum AppleSignature {
    static func matches(pid: pid_t, bundle: String) -> Bool {
        guard pid > 0, bundle.hasPrefix("com.apple."),
              bundle.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || $0 == "." || ("0"..."9").contains($0)) })
        else { return false }
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess,
              let code, SecRequirementCreateWithString("anchor apple and identifier \"\(bundle)\"" as CFString, [],
                                                       &requirement) == errSecSuccess, let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}
