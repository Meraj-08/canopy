import AppKit
import CoreGraphics
import Darwin
import Foundation

// MARK: - 1. Cross-Window & Cross-Application Drag Safety Policy

public enum CrossDragSafetyPolicy {
    /// Classifies the native risk of a same-window, cross-window, or cross-application drag.
    /// Protected source/destination apps are always refused. Cross-application drags always require
    /// explicit confirmation and never run silently.
    static func evaluate(
        _ request: DragAndDropRequest,
        confirmationsEnabled: Bool = true,
        reviewRequired: Bool = false
    ) -> ActionRisk {
        if ActionRisk.protected(request.sourceTarget.bundleID) ||
            ActionRisk.protected(request.destinationTarget.bundleID) {
            return .refuse("Drag-and-drop involving a protected application is forbidden.")
        }
        guard request.sourceTarget.hasStrictIdentity, request.destinationTarget.hasStrictIdentity else {
            return .refuse("Drag-and-drop requires strict source and destination window identities.")
        }
        if request.isCrossApplication {
            guard request.allowCrossApplication else {
                return .refuse("Cross-application drag-and-drop is not authorized for this request.")
            }
            let reason = "This drags content from \(request.sourceTarget.bundleID) into \(request.destinationTarget.bundleID)."
            return confirmationsEnabled
                ? .ask(reason)
                : .refuse(reason + " Canopy must ask first, and approvals are turned off.")
        }
        if request.isCrossWindow {
            let docsDiffer = request.sourceTarget.documentPath != request.destinationTarget.documentPath
            if docsDiffer || !request.modifiers.isEmpty || reviewRequired {
                let reason = docsDiffer
                    ? "This drags content across two different documents in \(request.sourceTarget.bundleID)."
                    : "This drags content into another window of \(request.sourceTarget.bundleID)."
                return confirmationsEnabled
                    ? .ask(reason)
                    : .refuse(reason + " Canopy must ask first, and approvals are turned off.")
            }
            return .run
        }
        if reviewRequired {
            return confirmationsEnabled
                ? .ask("This drag step was flagged for your approval.")
                : .refuse("Approval required, and approvals are turned off.")
        }
        return .run
    }
}

// MARK: - 2. General Visual / Coordinate Control for Inaccessible Elements

public enum VisualCoordinateOperation: Sendable, Equatable {
    case click(button: String = "left", clickCount: Int = 1, modifiers: [String] = [])
    case move
    case drag(endPixel: CGPoint, modifiers: [String] = [], speed: CursorSpeedPreset = .standard)
    case scroll(dx: Double, dy: Double, steps: Int = 8, modifiers: [String] = [])
}

public struct VisualCoordinateRequest: Sendable, Equatable {
    public static let defaultMaxFrameAgeSeconds: Double = 1.5
    public static let maxDescriptionLength: Int = 96

    public let scope: WindowCaptureScope
    public let imageSizePx: CGSize
    public let frameSeq: UInt32
    public let captureGeneration: UInt64
    public let layoutRevision: UInt64
    public let frameTimestamp: Double
    public let pixelPoint: CGPoint
    public let windowCrop: CGRect?
    public let imageContent: CGRect?
    public let operation: VisualCoordinateOperation
    public let targetDescription: String
    public let maxFrameAgeSeconds: Double
    public let requireVerification: Bool

    public init(
        scope: WindowCaptureScope,
        imageSizePx: CGSize,
        frameSeq: UInt32,
        captureGeneration: UInt64,
        layoutRevision: UInt64,
        frameTimestamp: Double,
        pixelPoint: CGPoint,
        windowCrop: CGRect? = nil,
        imageContent: CGRect? = nil,
        operation: VisualCoordinateOperation,
        targetDescription: String,
        maxFrameAgeSeconds: Double = defaultMaxFrameAgeSeconds,
        requireVerification: Bool = false
    ) {
        self.scope = scope
        self.imageSizePx = imageSizePx
        self.frameSeq = frameSeq
        self.captureGeneration = captureGeneration
        self.layoutRevision = layoutRevision
        self.frameTimestamp = frameTimestamp
        self.pixelPoint = pixelPoint
        self.windowCrop = windowCrop
        self.imageContent = imageContent
        self.operation = operation
        self.targetDescription = targetDescription
        self.maxFrameAgeSeconds = maxFrameAgeSeconds
        self.requireVerification = requireVerification
    }
}

/// Live target state sampled right before and after user approval for a visual coordinate operation.
public struct VisualTargetVerificationSnapshot: Sendable, Equatable {
    public let currentScope: WindowCaptureScope
    public let currentGeneration: UInt64
    public let currentLayoutRevision: UInt64
    public let nowTimestamp: Double
    public let isUnobscured: Bool
    public let hasSecureControlInWindow: Bool
    public let hitAccessibleRole: String?
    public let hitAccessibleIsInteractiveNamedControl: Bool
    public let hitAccessibleIsSecure: Bool
    public let framePixelsUnchanged: Bool
    public let targetIsFrontmost: Bool
    public let matchingFrameTimestamp: Double?

    public init(
        currentScope: WindowCaptureScope,
        currentGeneration: UInt64,
        currentLayoutRevision: UInt64,
        nowTimestamp: Double,
        isUnobscured: Bool = true,
        hasSecureControlInWindow: Bool = false,
        hitAccessibleRole: String? = "AXUnknown",
        hitAccessibleIsInteractiveNamedControl: Bool = false,
        hitAccessibleIsSecure: Bool = false,
        framePixelsUnchanged: Bool = true,
        targetIsFrontmost: Bool = true,
        matchingFrameTimestamp: Double? = nil
    ) {
        self.currentScope = currentScope
        self.currentGeneration = currentGeneration
        self.currentLayoutRevision = currentLayoutRevision
        self.nowTimestamp = nowTimestamp
        self.isUnobscured = isUnobscured
        self.hasSecureControlInWindow = hasSecureControlInWindow
        self.hitAccessibleRole = hitAccessibleRole
        self.hitAccessibleIsInteractiveNamedControl = hitAccessibleIsInteractiveNamedControl
        self.hitAccessibleIsSecure = hitAccessibleIsSecure
        self.framePixelsUnchanged = framePixelsUnchanged
        self.targetIsFrontmost = targetIsFrontmost
        self.matchingFrameTimestamp = matchingFrameTimestamp
    }
}

public struct VisualCoordinateResolution: Sendable, Equatable {
    public let startAXPoint: CGPoint
    public let endAXPoint: CGPoint?
    public let display: WindowDisplay
}

public enum VisualCoordinateValidator {
    /// Enforces all coordinate, frame freshness, bounds, display, occlusion, secure-field,
    /// and AX-first boundaries before any visual/coordinate input may be posted.
    public static func validate(
        _ request: VisualCoordinateRequest,
        against snapshot: VisualTargetVerificationSnapshot,
        displays: [WindowDisplay]
    ) -> Result<VisualCoordinateResolution, NativeInputError> {
        validate(request, against: snapshot, displays: displays, verifyAppearance: true)
    }

    static func validate(
        _ request: VisualCoordinateRequest,
        against snapshot: VisualTargetVerificationSnapshot,
        displays: [WindowDisplay],
        verifyAppearance: Bool
    ) -> Result<VisualCoordinateResolution, NativeInputError> {
        guard !ActionRisk.protected(request.scope.bundle) else {
            return .failure(.unsafeOperation("Canopy does not operate protected app '\(request.scope.bundle)'."))
        }
        guard request.scope.pid > 0, request.scope.windowID > 0 else {
            return .failure(.processOnlyFallbackForbidden("Visual coordinate control requires a bound window ID."))
        }
        guard request.frameSeq > 0, request.captureGeneration > 0 else {
            return .failure(.staleCaptureGeneration("Visual coordinate control requires a matched frame sequence and generation."))
        }
        let desc = request.targetDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !desc.isEmpty, desc.count <= VisualCoordinateRequest.maxDescriptionLength,
              desc.rangeOfCharacter(from: .controlCharacters) == nil else {
            return .failure(.invalidBounds("Visual coordinate target description is empty or invalid."))
        }
        guard !AXControlPolicy.humanCheck(in: desc) else {
            return .failure(.unsafeOperation("Complete human verification yourself."))
        }
        guard WindowCaptureScope.allowsText(desc) else {
            return .failure(.modalOrSecureBlocked("Visual target description references private or blocked content."))
        }
        guard snapshot.targetIsFrontmost else {
            return .failure(.targetMismatch("Bound window is not frontmost."))
        }
        guard !snapshot.hasSecureControlInWindow, !snapshot.hitAccessibleIsSecure else {
            return .failure(.modalOrSecureBlocked("Secure control detected; visual coordinate control is blocked."))
        }
        guard snapshot.isUnobscured else {
            return .failure(.modalOrSecureBlocked("Another window obscures the visual target point."))
        }
        guard snapshot.currentGeneration == request.captureGeneration,
              snapshot.currentLayoutRevision == request.layoutRevision else {
            return .failure(.staleCaptureGeneration("Window capture generation or layout changed before dispatch."))
        }
        guard !verifyAppearance || snapshot.framePixelsUnchanged else {
            return .failure(.staleCaptureGeneration("Captured window pixels changed before dispatch."))
        }
        let timestamp = snapshot.matchingFrameTimestamp ?? request.frameTimestamp
        guard !verifyAppearance || (request.maxFrameAgeSeconds > 0 && timestamp >= request.frameTimestamp &&
            (0...request.maxFrameAgeSeconds).contains(snapshot.nowTimestamp - timestamp)) else {
            return .failure(.staleCaptureGeneration("Captured frame expired before visual coordinate dispatch."))
        }
        if let invalidation = request.scope.invalidationReason(comparedTo: snapshot.currentScope) {
            return .failure(.windowBoundsChanged("Capture scope invalidated: \(invalidation.rawValue)."))
        }
        // AX-first invariant: if a named interactive AX control exists at the point, do not bypass AX.
        if snapshot.hitAccessibleIsInteractiveNamedControl {
            return .failure(.unsupportedControl("An accessible named control exists at this point; use semantic AX targeting."))
        }

        guard let startAX = request.scope.axPoint(
            fromImagePixel: request.pixelPoint,
            imageSizePx: request.imageSizePx,
            windowCrop: request.windowCrop,
            imageContent: request.imageContent
        ) else {
            return .failure(.invalidBounds("Visual pixel coordinate lies outside the captured image or window."))
        }
        guard request.scope.bounds.contains(startAX) else {
            return .failure(.invalidBounds("Mapped AX coordinate lies outside the bound window frame."))
        }
        guard let boundDisplay = request.scope.display else {
            return .failure(.displayMismatch("Visual coordinate control requires a bound display geometry."))
        }
        guard case .resolved(let display, _) = WindowDisplay.resolveDisplay(id: boundDisplay.id, in: displays) else {
            return .failure(.displayMismatch("Bound display \(boundDisplay.id) is unavailable or ambiguous."))
        }
        guard display.bounds.contains(request.scope.bounds) else {
            return .failure(.displayMismatch("Bound window extends outside its assigned display."))
        }
        guard display.containsPointSafely(startAX) else {
            return .failure(.invalidBounds("Mapped AX coordinate falls outside the display or inside a notch cutout."))
        }

        var endAX: CGPoint?
        switch request.operation {
        case .click(let button, let clickCount, let modifiers):
            guard MouseClickRequest.allowedButtons.contains(button.lowercased()) else {
                return .failure(.unsupportedControl("Unsupported visual click button '\(button)'."))
            }
            guard (1...MouseClickRequest.maxClickCount).contains(clickCount) else {
                return .failure(.invalidBounds("Visual click count must be in 1...\(MouseClickRequest.maxClickCount)."))
            }
            guard MacKeyMapper.parseModifiers(modifiers) != nil else {
                return .failure(.unsupportedControl("Unsupported or duplicate visual click modifiers."))
            }
        case .move:
            break
        case .drag(let endPixel, let modifiers, _):
            guard MacKeyMapper.parseModifiers(modifiers) != nil else {
                return .failure(.unsupportedControl("Unsupported or duplicate visual drag modifiers."))
            }
            guard let mappedEnd = request.scope.axPoint(
                fromImagePixel: endPixel,
                imageSizePx: request.imageSizePx,
                windowCrop: request.windowCrop,
                imageContent: request.imageContent
            ) else {
                return .failure(.invalidBounds("Visual drag end pixel lies outside the captured image or window."))
            }
            guard request.scope.bounds.contains(mappedEnd), display.containsPointSafely(mappedEnd) else {
                return .failure(.invalidBounds("Mapped visual drag end coordinate lies outside safe window/display bounds."))
            }
            let dist = hypot(Double(mappedEnd.x - startAX.x), Double(mappedEnd.y - startAX.y))
            guard dist >= 2.0, dist <= DragAndDropRequest.maxDistancePt else {
                return .failure(.invalidBounds("Visual drag distance \(Int(dist))pt is outside bounded range."))
            }
            endAX = mappedEnd
        case .scroll(let dx, let dy, let steps, let modifiers):
            guard MacKeyMapper.parseModifiers(modifiers) != nil else {
                return .failure(.unsupportedControl("Unsupported or duplicate visual scroll modifiers."))
            }
            guard dx.isFinite, dy.isFinite, (dx != 0 || dy != 0),
                  abs(dx) <= SmoothScrollRequest.maxDeltaPt, abs(dy) <= SmoothScrollRequest.maxDeltaPt,
                  (1...SmoothScrollRequest.maxSteps).contains(steps) else {
                return .failure(.invalidBounds("Visual scroll delta or step count is out of bounds."))
            }
        }
        return .success(VisualCoordinateResolution(startAXPoint: startAX, endAXPoint: endAX, display: display))
    }
}

// MARK: - 3. Safe URL and Folder Opening

public enum OpenTargetError: Error, LocalizedError, Sendable, Equatable {
    case emptyTarget
    case unsafeCharacters
    case unsupportedScheme(String)
    case credentialsForbidden
    case invalidURL(String)
    case privateOrLoopbackHost(String)
    case outsideHomeDirectory(String)
    case protectedLocation(String)
    case symlinkOrTraversalForbidden(String)
    case packageForbidden(String)
    case notADirectory(String)
    case denied(String)
    case authorityRevoked
    case openFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyTarget: "Target URL or folder path is empty."
        case .unsafeCharacters: "Target contains control characters or disallowed characters."
        case .unsupportedScheme(let s): "URL scheme '\(s)' is not allowed; only http, https, and mailto are supported."
        case .credentialsForbidden: "URLs with embedded username or password credentials are forbidden."
        case .invalidURL(let s): "Invalid URL: \(s)"
        case .privateOrLoopbackHost(let h): "Opening loopback or private network address '\(h)' is blocked."
        case .outsideHomeDirectory(let p): "Folder '\(p)' lies outside the user's home directory."
        case .protectedLocation(let p): "Folder '\(p)' is a protected or hidden location."
        case .symlinkOrTraversalForbidden(let p): "Folder '\(p)' uses path traversal or a symbolic link."
        case .packageForbidden(let p): "Path '\(p)' is an application bundle or file package, not an ordinary folder."
        case .notADirectory(let p): "Path '\(p)' is not an existing directory."
        case .denied(let s): s
        case .authorityRevoked: "Execution authority was revoked before opening the target."
        case .openFailed(let s): s
        }
    }
}

public protocol FolderValidationFileSystem: Sendable {
    func realPath(of path: String) -> String?
    func isSymlink(at path: String) -> Bool
    func isDirectory(at path: String) -> Bool
    func isFilePackage(at path: String) -> Bool
}

public struct LiveFolderValidationFileSystem: FolderValidationFileSystem {
    public init() {}

    public func realPath(of path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    public func isSymlink(at path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFLNK
    }

    public func isDirectory(at path: String) -> Bool {
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFDIR
    }

    public func isFilePackage(at path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["app", "bundle", "pkg", "framework", "kext", "xcodeproj", "xcworkspace", "photoslibrary"].contains(ext)
    }
}

/// Deterministic in-memory filesystem double for offline folder-opening tests.
public struct InMemoryFolderValidationFileSystem: FolderValidationFileSystem {
    public var directories: Set<String>
    public var symlinks: [String: String]
    public var packages: Set<String>

    public init(directories: Set<String> = [], symlinks: [String: String] = [:], packages: Set<String> = []) {
        self.directories = directories
        self.symlinks = symlinks
        self.packages = packages
    }

    public func realPath(of path: String) -> String? {
        if let target = symlinks[path] { return target }
        if directories.contains(path) || packages.contains(path) { return path }
        return nil
    }

    public func isSymlink(at path: String) -> Bool {
        symlinks[path] != nil
    }

    public func isDirectory(at path: String) -> Bool {
        directories.contains(path)
    }

    public func isFilePackage(at path: String) -> Bool {
        packages.contains(path)
    }
}

public enum OpenTargetValidator {
    public static let maxURLLength = 2048
    public static let maxPathLength = 1024
    public static let allowedURLSchemes: Set<String> = ["http", "https", "mailto"]
    public static let protectedTopLevelHomeDirs: Set<String> = ["Library", "Public", "Applications"]
    private static let protectedTopLevelHomeDirsLowercased: Set<String> = Set(protectedTopLevelHomeDirs.map { $0.lowercased() })
    private static let blockedHosts: Set<String> = [
        "localhost", "localhost.localdomain", "0.0.0.0", "127.0.0.1", "::1", "169.254.169.254", "metadata.google.internal"
    ]

    public static func validateURL(_ raw: String, allowLoopback: Bool = false) -> Result<URL, OpenTargetError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.emptyTarget) }
        guard trimmed.utf8.count <= maxURLLength else {
            return .failure(.invalidURL("URL exceeds maximum length of \(maxURLLength) bytes."))
        }
        guard trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
              !trimmed.contains(where: { $0.isWhitespace }) else {
            return .failure(.unsafeCharacters)
        }
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(), !scheme.isEmpty else {
            return .failure(.invalidURL("Malformed URL or missing scheme."))
        }
        guard allowedURLSchemes.contains(scheme) else {
            return .failure(.unsupportedScheme(scheme))
        }
        guard components.user == nil, components.password == nil else {
            return .failure(.credentialsForbidden)
        }
        if scheme == "mailto" {
            let recipient = components.path.trimmingCharacters(in: .whitespacesAndNewlines)
            let parts = recipient.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, !parts[0].isEmpty, parts[1].contains("."),
                  !parts[1].hasPrefix("."), !parts[1].hasSuffix(".") else {
                return .failure(.invalidURL("Malformed mailto recipient."))
            }
        } else {
            guard let host = components.host?.lowercased(), !host.isEmpty else {
                return .failure(.invalidURL("HTTP/HTTPS URL requires a valid host."))
            }
            guard !host.contains(".."), host.allSatisfy({ $0.isASCII }) else {
                return .failure(.invalidURL("Unsupported or malformed host '\(host)'."))
            }
            if !allowLoopback && isPrivateOrLoopbackHost(host) {
                return .failure(.privateOrLoopbackHost(host))
            }
        }
        guard let url = components.url else {
            return .failure(.invalidURL("Could not construct normalized URL."))
        }
        return .success(url)
    }

    public static func isPrivateOrLoopbackHost(_ host: String) -> Bool {
        var clean = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
        if let zoneIndex = clean.firstIndex(of: "%") {
            clean = String(clean[..<zoneIndex])
        }
        while clean.hasSuffix(".") {
            clean.removeLast()
        }
        if clean.isEmpty || blockedHosts.contains(clean)
            || clean.hasSuffix(".local") || clean.hasSuffix(".internal") || clean.hasSuffix(".localhost") {
            return true
        }
        if let addr = parseNonCanonicalIPv4(clean),
           isPrivateOrReservedIPv4(
               UInt8((addr >> 24) & 0xff),
               UInt8((addr >> 16) & 0xff),
               UInt8((addr >> 8) & 0xff),
               UInt8(addr & 0xff)
           ) {
            return true
        }
        var ipv4 = in_addr()
        if inet_pton(AF_INET, clean, &ipv4) == 1 {
            let addr = UInt32(bigEndian: ipv4.s_addr)
            if isPrivateOrReservedIPv4(
                UInt8((addr >> 24) & 0xff),
                UInt8((addr >> 16) & 0xff),
                UInt8((addr >> 8) & 0xff),
                UInt8(addr & 0xff)
            ) {
                return true
            }
        }
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, clean, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
            guard bytes.count == 16 else { return true }
            return isPrivateOrReservedIPv6(bytes)
        }
        return false
    }

    /// Parses WHATWG / BSD `inet_aton` 1–4 part decimal, octal (`0...`), or hex (`0x...`) IPv4 literals.
    private static func parseNonCanonicalIPv4(_ host: String) -> UInt32? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count), parts.allSatisfy({ !$0.isEmpty }) else { return nil }
        var numbers: [UInt64] = []
        numbers.reserveCapacity(parts.count)
        for part in parts {
            let s = String(part)
            let value: UInt64?
            if s.hasPrefix("0x") || s.hasPrefix("0X") {
                let digits = String(s.dropFirst(2))
                guard digits.isEmpty || digits.allSatisfy(\.isHexDigit) else { return nil }
                value = digits.isEmpty ? 0 : UInt64(digits, radix: 16)
            } else if s.count > 1 && s.hasPrefix("0") {
                guard s.allSatisfy({ ("0"..."7").contains($0) }) else { return nil }
                value = UInt64(s, radix: 8)
            } else {
                guard s.allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
                value = UInt64(s, radix: 10)
            }
            guard let parsed = value else { return nil }
            numbers.append(parsed)
        }
        for leading in numbers.dropLast() {
            guard leading <= 255 else { return nil }
        }
        let maxLast: UInt64 = 1 << UInt64(8 * (5 - numbers.count))
        guard let last = numbers.last, last < maxLast else { return nil }
        var result = last
        for (index, part) in numbers.dropLast().enumerated() {
            result += part << UInt64(8 * (3 - index))
        }
        guard result <= UInt64(UInt32.max) else { return nil }
        return UInt32(result)
    }

    private static func isPrivateOrReservedIPv4(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
        if a == 0 || a == 10 || a == 127 { return true }                       // 0.0.0.0/8, 10.0.0.0/8, 127.0.0.0/8
        if a == 100 && (64...127).contains(b) { return true }                  // 100.64.0.0/10 (CGNAT)
        if a == 169 && b == 254 { return true }                                // 169.254.0.0/16 (link-local / metadata)
        if a == 172 && (16...31).contains(b) { return true }                   // 172.16.0.0/12
        if a == 192 && b == 0 && (c == 0 || c == 2) { return true }            // 192.0.0.0/24, 192.0.2.0/24
        if a == 192 && b == 168 { return true }                                // 192.168.0.0/16
        if a == 198 && (b == 18 || b == 19) { return true }                    // 198.18.0.0/15
        if a == 198 && b == 51 && c == 100 { return true }                     // 198.51.100.0/24
        if a == 203 && b == 0 && c == 113 { return true }                      // 203.0.113.0/24
        if a >= 224 { return true }                                            // 224.0.0.0/4 multicast, 240.0.0.0/4 reserved
        _ = d
        return false
    }

    private static func isPrivateOrReservedIPv6(_ bytes: [UInt8]) -> Bool {
        // :: (unspecified) and ::1 (loopback) and ::/96 (IPv4-compatible / reserved)
        if bytes[0..<12].allSatisfy({ $0 == 0 }) {
            return true
        }
        // ::ffff:0:0/96 (IPv4-mapped IPv6, e.g., ::ffff:127.0.0.1 or ::ffff:7f00:1)
        if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
            return isPrivateOrReservedIPv4(bytes[12], bytes[13], bytes[14], bytes[15])
        }
        // fc00::/7 (unique local)
        if (bytes[0] & 0xfe) == 0xfc { return true }
        // fe80::/10 (link-local) and fec0::/10 (site-local)
        if bytes[0] == 0xfe && ((bytes[1] & 0xc0) == 0x80 || (bytes[1] & 0xc0) == 0xc0) { return true }
        // ff00::/8 (multicast)
        if bytes[0] == 0xff { return true }
        // 2001:db8::/32 (documentation)
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 { return true }
        // 2002::/16 (6to4 carrying embedded IPv4)
        if bytes[0] == 0x20 && bytes[1] == 0x02 {
            return isPrivateOrReservedIPv4(bytes[2], bytes[3], bytes[4], bytes[5])
        }
        return false
    }

    public static func validateFolder(
        _ raw: String,
        homeDirectory: String = NSHomeDirectory(),
        fileSystem: any FolderValidationFileSystem = LiveFolderValidationFileSystem()
    ) -> Result<String, OpenTargetError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failure(.emptyTarget) }
        guard trimmed.utf8.count <= maxPathLength else {
            return .failure(.protectedLocation("Folder path exceeds maximum length."))
        }
        guard trimmed.rangeOfCharacter(from: .controlCharacters) == nil, !trimmed.contains("\0") else {
            return .failure(.unsafeCharacters)
        }
        let normalizedHome = homeDirectory.hasSuffix("/") && homeDirectory.count > 1
            ? String(homeDirectory.dropLast())
            : homeDirectory
        let expanded: String
        if trimmed == "~" {
            expanded = normalizedHome
        } else if trimmed.hasPrefix("~/") {
            expanded = normalizedHome + "/" + trimmed.dropFirst(2)
        } else {
            expanded = trimmed
        }
        guard expanded.hasPrefix("/") else {
            return .failure(.outsideHomeDirectory(trimmed))
        }
        let rawSegments = expanded.split(separator: "/").map(String.init)
        if rawSegments.contains("..") || rawSegments.contains(".") {
            return .failure(.symlinkOrTraversalForbidden(trimmed))
        }
        let canonical = expanded.count > 1 && expanded.hasSuffix("/") ? String(expanded.dropLast()) : expanded
        guard canonical == normalizedHome || canonical.hasPrefix(normalizedHome + "/") else {
            return .failure(.outsideHomeDirectory(canonical))
        }
        if canonical != normalizedHome {
            let relative = canonical.dropFirst(normalizedHome.count + 1)
            let parts = relative.split(separator: "/").map(String.init)
            if let top = parts.first, protectedTopLevelHomeDirsLowercased.contains(top.lowercased()) {
                return .failure(.protectedLocation(canonical))
            }
            if parts.contains(where: { $0.hasPrefix(".") }) {
                return .failure(.protectedLocation(canonical))
            }
        }
        guard !fileSystem.isSymlink(at: canonical) else {
            return .failure(.symlinkOrTraversalForbidden(canonical))
        }
        guard let real = fileSystem.realPath(of: canonical), real == canonical else {
            return .failure(.symlinkOrTraversalForbidden(canonical))
        }
        guard !fileSystem.isFilePackage(at: canonical) else {
            return .failure(.packageForbidden(canonical))
        }
        // Ensure no ancestor inside home is a package or symlink.
        var parent = (canonical as NSString).deletingLastPathComponent
        while parent.count > normalizedHome.count {
            if fileSystem.isSymlink(at: parent) {
                return .failure(.symlinkOrTraversalForbidden(parent))
            }
            if fileSystem.isFilePackage(at: parent) {
                return .failure(.packageForbidden(parent))
            }
            let next = (parent as NSString).deletingLastPathComponent
            if next == parent { break }
            parent = next
        }
        guard fileSystem.isDirectory(at: canonical) else {
            return .failure(.notADirectory(canonical))
        }
        return .success(canonical)
    }
}

@MainActor
public protocol OpenTargetTransport: AnyObject {
    func openURL(_ url: URL) -> Bool
    func openFolder(at path: String) -> Bool
}

@MainActor
public final class LiveOpenTargetTransport: OpenTargetTransport {
    public init() {}
    public func openURL(_ url: URL) -> Bool { NSWorkspace.shared.open(url) }
    public func openFolder(at path: String) -> Bool { NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true)) }
}

@MainActor
public final class RecordingOpenTargetTransport: OpenTargetTransport {
    public private(set) var openedURLs: [URL] = []
    public private(set) var openedFolders: [String] = []
    public var shouldSucceed = true
    public var onBeforeOpen: (() -> Void)?

    public init() {}

    public func openURL(_ url: URL) -> Bool {
        onBeforeOpen?()
        guard shouldSucceed else { return false }
        openedURLs.append(url)
        return true
    }

    public func openFolder(at path: String) -> Bool {
        onBeforeOpen?()
        guard shouldSucceed else { return false }
        openedFolders.append(path)
        return true
    }
}

@MainActor
public final class SafeTargetOpener {
    private let transport: any OpenTargetTransport
    private let fileSystem: any FolderValidationFileSystem
    private let homeDirectory: String

    public init(
        transport: (any OpenTargetTransport)? = nil,
        fileSystem: any FolderValidationFileSystem = LiveFolderValidationFileSystem(),
        homeDirectory: String = NSHomeDirectory()
    ) {
        self.transport = transport ?? LiveOpenTargetTransport()
        self.fileSystem = fileSystem
        self.homeDirectory = homeDirectory
    }

    public func openURL(
        _ raw: String,
        authority: LiveExecutionAuthority,
        allowLoopback: Bool = false,
        confirm: ((String) async -> Bool)?
    ) async -> NativeInputOutcome {
        guard authority.mode == .drive else {
            return .refused(.requiresDriveMode("Opening URLs requires Drive mode."))
        }
        guard authority.isActive, !Task.isCancelled else {
            return .refused(.authorityRevoked)
        }
        let validatedURL: URL
        switch OpenTargetValidator.validateURL(raw, allowLoopback: allowLoopback) {
        case .success(let url): validatedURL = url
        case .failure(let err): return .refused(.unsafeOperation(err.localizedDescription))
        }
        let risk = ActionRisk.openURL(validatedURL)
        switch risk {
        case .refuse(let reason):
            return .refused(.unsafeOperation(reason))
        case .ask(let reason):
            guard let confirm else {
                return .refused(.unsafeOperation(reason + " Canopy must ask first, and approvals are turned off."))
            }
            guard await confirm(reason) else {
                return .refused(.unsafeOperation("You did not approve opening this URL."))
            }
        case .run:
            break
        }
        guard !Task.isCancelled, authority.isActive, authority.commitWrite() else {
            return .refused(.authorityRevoked)
        }
        guard transport.openURL(validatedURL) else {
            return .interrupted(.readbackMismatch("macOS could not open URL '\(validatedURL.absoluteString)'."),
                                stepsExecuted: 1, releasedInputs: 0)
        }
        return .verifiedSuccess("Opened validated URL: \(validatedURL.scheme ?? "https")://\(validatedURL.host ?? validatedURL.path)")
    }

    public func openFolder(
        _ raw: String,
        authority: LiveExecutionAuthority,
        confirm: ((String) async -> Bool)?
    ) async -> NativeInputOutcome {
        guard authority.mode == .drive else {
            return .refused(.requiresDriveMode("Opening folders requires Drive mode."))
        }
        guard authority.isActive, !Task.isCancelled else {
            return .refused(.authorityRevoked)
        }
        let validatedPath: String
        switch OpenTargetValidator.validateFolder(raw, homeDirectory: homeDirectory, fileSystem: fileSystem) {
        case .success(let path): validatedPath = path
        case .failure(let err): return .refused(.unsafeOperation(err.localizedDescription))
        }
        let risk = ActionRisk.openFolder(validatedPath)
        switch risk {
        case .refuse(let reason):
            return .refused(.unsafeOperation(reason))
        case .ask(let reason):
            guard let confirm else {
                return .refused(.unsafeOperation(reason + " Canopy must ask first, and approvals are turned off."))
            }
            guard await confirm(reason) else {
                return .refused(.unsafeOperation("You did not approve opening this folder."))
            }
        case .run:
            break
        }
        // Re-validate immediately after approval to guard against TOCTOU symlink swaps.
        guard case .success(let recheckedPath) = OpenTargetValidator.validateFolder(
            raw, homeDirectory: homeDirectory, fileSystem: fileSystem
        ), recheckedPath == validatedPath else {
            return .refused(.unsafeOperation("Folder changed before opening. Nothing was opened."))
        }
        guard !Task.isCancelled, authority.isActive, authority.commitWrite() else {
            return .refused(.authorityRevoked)
        }
        guard transport.openFolder(at: recheckedPath) else {
            return .interrupted(.readbackMismatch("macOS could not open folder '\(recheckedPath)'."),
                                stepsExecuted: 1, releasedInputs: 0)
        }
        return .verifiedSuccess("Opened validated folder: \(recheckedPath)")
    }
}

// MARK: - 4. Canvas Manipulation Primitives

public enum CanvasPanMode: Sendable, Equatable {
    case spaceDrag
    case middleDrag
    case scrollWheel(steps: Int = 10)
}

/// Safe interactive canvas region clamped inside a strictly identified window and display.
public struct CanvasSurface: Sendable, Equatable {
    public static let minDimensionPt: CGFloat = 16

    public let target: InputTargetIdentity
    public let canvasBounds: CGRect
    public let safeInset: CGFloat

    public init(target: InputTargetIdentity, canvasBounds: CGRect, safeInset: CGFloat = 2.0) {
        self.target = target
        self.canvasBounds = canvasBounds
        self.safeInset = max(0, safeInset)
    }

    public var safeRect: CGRect {
        canvasBounds.insetBy(dx: safeInset, dy: safeInset)
    }

    public func contains(_ point: CGPoint) -> Bool {
        point.x.isFinite && point.y.isFinite && safeRect.contains(point)
    }

    public func validate(in displays: [WindowDisplay]? = nil) -> Result<Void, NativeInputError> {
        guard target.hasStrictIdentity else {
            return .failure(.processOnlyFallbackForbidden("Canvas manipulation requires strict window/document identity."))
        }
        guard !ActionRisk.protected(target.bundleID) else {
            return .failure(.unsafeOperation("Canopy does not manipulate canvases in protected app '\(target.bundleID)'."))
        }
        guard !canvasBounds.isEmpty, !canvasBounds.isNull, !canvasBounds.isInfinite,
              canvasBounds.minX.isFinite, canvasBounds.minY.isFinite,
              canvasBounds.width >= Self.minDimensionPt, canvasBounds.height >= Self.minDimensionPt else {
            return .failure(.invalidBounds("Canvas bounds are empty, non-finite, or smaller than \(Int(Self.minDimensionPt))pt."))
        }
        guard target.windowBounds.contains(canvasBounds) else {
            return .failure(.invalidBounds("Canvas bounds extend outside the bound target window."))
        }
        guard !safeRect.isEmpty, safeRect.width > 0, safeRect.height > 0 else {
            return .failure(.invalidBounds("Canvas safe inset leaves no usable interior area."))
        }
        if let displays {
            guard case .resolved(let display, _) = WindowDisplay.resolveDisplay(containing: canvasBounds, in: displays) else {
                return .failure(.displayMismatch("Canvas surface does not resolve unambiguously to a connected display."))
            }
            guard display.bounds.contains(canvasBounds) else {
                return .failure(.displayMismatch("Canvas surface extends outside its host display."))
            }
        }
        return .success(())
    }
}

public enum CanvasOperation: Sendable, Equatable {
    case drawStrokes(strokes: [[CGPoint]], modifiers: [String] = [], speed: CursorSpeedPreset = .standard)
    case dragDraw(points: [CGPoint], modifiers: [String] = [], speed: CursorSpeedPreset = .standard)
    case pan(start: CGPoint, end: CGPoint, mode: CanvasPanMode = .spaceDrag, speed: CursorSpeedPreset = .standard)
    case zoom(anchor: CGPoint, delta: Double, steps: Int = 6, modifier: String = "cmd")
    case resize(handleStart: CGPoint, handleEnd: CGPoint, modifiers: [String] = [], speed: CursorSpeedPreset = .standard)
    case marqueeSelect(origin: CGPoint, end: CGPoint, modifiers: [String] = [], speed: CursorSpeedPreset = .standard)

    public var isMutatingContent: Bool {
        switch self {
        case .drawStrokes, .dragDraw, .resize: true
        case .pan, .zoom, .marqueeSelect: false
        }
    }
}

public struct CanvasRequest: Sendable, Equatable {
    public static let maxDrawPoints = 256
    public static let maxZoomDelta: Double = 2000
    public static let maxZoomSteps = 60
    public static let allowedZoomModifiers: Set<String> = ["cmd", "command", "ctrl", "control", "alt", "opt", "option"]

    public let surface: CanvasSurface
    public let operation: CanvasOperation
    public let requireVerification: Bool
    public let reviewRequired: Bool

    public init(
        surface: CanvasSurface,
        operation: CanvasOperation,
        requireVerification: Bool = false,
        reviewRequired: Bool = false
    ) {
        self.surface = surface
        self.operation = operation
        self.requireVerification = requireVerification
        self.reviewRequired = reviewRequired
    }

    public func validate(in displays: [WindowDisplay]? = nil) -> Result<Void, NativeInputError> {
        if case .failure(let err) = surface.validate(in: displays) {
            return .failure(err)
        }
        switch operation {
        case .drawStrokes(let strokes, let modifiers, _):
            guard (1...CanvasStrokePlanner.maxStrokes).contains(strokes.count),
                  strokes.reduce(0, { $0 + $1.count }) <= CanvasStrokePlanner.maxPoints else {
                return .failure(.invalidBounds("Canvas drawing exceeds the stroke or waypoint budget."))
            }
            for points in strokes {
                if let error = validateStroke(points, modifiers: modifiers) { return .failure(error) }
            }

        case .dragDraw(let points, let modifiers, _):
            if let error = validateStroke(points, modifiers: modifiers) { return .failure(error) }

        case .pan(let start, let end, let mode, _):
            guard surface.contains(start), surface.contains(end) else {
                return .failure(.invalidBounds("Canvas pan start/end point lies outside safe canvas bounds."))
            }
            let dist = hypot(Double(end.x - start.x), Double(end.y - start.y))
            guard dist >= 2.0, dist <= DragAndDropRequest.maxDistancePt else {
                return .failure(.invalidBounds("Canvas pan distance is outside bounded range."))
            }
            if case .scrollWheel(let steps) = mode {
                guard (1...SmoothScrollRequest.maxSteps).contains(steps) else {
                    return .failure(.invalidBounds("Canvas scroll-pan steps out of range."))
                }
            }

        case .zoom(let anchor, let delta, let steps, let modifier):
            guard surface.contains(anchor) else {
                return .failure(.invalidBounds("Canvas zoom anchor lies outside safe canvas bounds."))
            }
            guard delta.isFinite, delta != 0, abs(delta) <= Self.maxZoomDelta else {
                return .failure(.invalidBounds("Canvas zoom delta must be finite, non-zero, and within ±\(Int(Self.maxZoomDelta))."))
            }
            guard (1...Self.maxZoomSteps).contains(steps) else {
                return .failure(.invalidBounds("Canvas zoom steps must be in 1...\(Self.maxZoomSteps)."))
            }
            let normalizedMod = modifier.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard Self.allowedZoomModifiers.contains(normalizedMod),
                  MacKeyMapper.parseModifiers([normalizedMod]) != nil else {
                return .failure(.unsupportedControl("Canvas zoom requires cmd, ctrl, or alt modifier."))
            }

        case .resize(let handleStart, let handleEnd, let modifiers, _):
            guard surface.contains(handleStart), surface.contains(handleEnd) else {
                return .failure(.invalidBounds("Canvas resize endpoints lie outside safe canvas bounds."))
            }
            guard MacKeyMapper.parseModifiers(modifiers) != nil else {
                return .failure(.unsupportedControl("Unsupported or duplicate canvas resize modifiers."))
            }
            let dist = hypot(Double(handleEnd.x - handleStart.x), Double(handleEnd.y - handleStart.y))
            guard dist >= 2.0, dist <= DragAndDropRequest.maxDistancePt else {
                return .failure(.invalidBounds("Canvas resize drag distance is outside bounded range."))
            }

        case .marqueeSelect(let origin, let end, let modifiers, _):
            guard surface.contains(origin), surface.contains(end) else {
                return .failure(.invalidBounds("Canvas marquee corners lie outside safe canvas bounds."))
            }
            guard MacKeyMapper.parseModifiers(modifiers) != nil else {
                return .failure(.unsupportedControl("Unsupported or duplicate marquee selection modifiers."))
            }
            let w = abs(end.x - origin.x)
            let h = abs(end.y - origin.y)
            guard max(w, h) >= 2.0 else {
                return .failure(.invalidBounds("Canvas marquee selection box is too small."))
            }
        }
        return .success(())
    }

    private func validateStroke(_ points: [CGPoint], modifiers: [String]) -> NativeInputError? {
        guard (2...Self.maxDrawPoints).contains(points.count) else {
            return .invalidBounds("Canvas draw requires 2...\(Self.maxDrawPoints) waypoints per stroke.")
        }
        guard MacKeyMapper.parseModifiers(modifiers) != nil else {
            return .unsupportedControl("Unsupported or duplicate canvas draw modifiers.")
        }
        guard points.allSatisfy(surface.contains) else {
            return .invalidBounds("Canvas draw waypoint lies outside safe canvas bounds.")
        }
        let length = zip(points, points.dropFirst()).reduce(0.0) {
            $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y)
        }
        guard length >= 2, length <= DragAndDropRequest.maxDistancePt else {
            return .invalidBounds("Canvas stroke length is outside bounded range.")
        }
        return nil
    }
}

// MARK: - 5. Multi-Monitor Interaction Requests

public enum DisplayCoordinate: Sendable, Equatable {
    case axPoint(CGPoint)
    case displayLocal(CGPoint)
    case normalized(nx: Double, ny: Double, withinWorkArea: Bool = true)
    case imagePixel(CGPoint, imageSizePx: CGSize, windowCrop: CGRect? = nil, imageContent: CGRect? = nil)
}

public struct DisplayTargetedFocusRequest: Sendable, Equatable {
    public let selector: String
    public let target: InputTargetIdentity
    public let expectedTopologyRevision: UInt64
    public let requiredSpaceID: UInt64?

    public init(
        selector: String,
        target: InputTargetIdentity,
        expectedTopologyRevision: UInt64,
        requiredSpaceID: UInt64? = nil
    ) {
        self.selector = selector
        self.target = target
        self.expectedTopologyRevision = expectedTopologyRevision
        self.requiredSpaceID = requiredSpaceID
    }
}

public struct DisplayTargetedClickRequest: Sendable, Equatable {
    public let selector: String
    public let target: InputTargetIdentity
    public let coordinate: DisplayCoordinate
    public let button: String
    public let clickCount: Int
    public let modifiers: [String]
    public let expectedTopologyRevision: UInt64
    public let requiredSpaceID: UInt64?
    public let speed: CursorSpeedPreset
    public let requireVerification: Bool

    public init(
        selector: String,
        target: InputTargetIdentity,
        coordinate: DisplayCoordinate,
        button: String = "left",
        clickCount: Int = 1,
        modifiers: [String] = [],
        expectedTopologyRevision: UInt64,
        requiredSpaceID: UInt64? = nil,
        speed: CursorSpeedPreset = .standard,
        requireVerification: Bool = false
    ) {
        self.selector = selector
        self.target = target
        self.coordinate = coordinate
        self.button = button
        self.clickCount = clickCount
        self.modifiers = modifiers
        self.expectedTopologyRevision = expectedTopologyRevision
        self.requiredSpaceID = requiredSpaceID
        self.speed = speed
        self.requireVerification = requireVerification
    }
}

public struct CrossDisplayDragRequest: Sendable, Equatable {
    public let sourceSelector: String
    public let destinationSelector: String
    public let sourceTarget: InputTargetIdentity
    public let destinationTarget: InputTargetIdentity
    public let sourceCoordinate: DisplayCoordinate
    public let destinationCoordinate: DisplayCoordinate
    public let modifiers: [String]
    public let speed: CursorSpeedPreset
    public let expectedTopologyRevision: UInt64
    public let requiredSourceSpaceID: UInt64?
    public let requiredDestinationSpaceID: UInt64?
    public let allowCrossApplication: Bool
    public let requireVerification: Bool

    public init(
        sourceSelector: String,
        destinationSelector: String,
        sourceTarget: InputTargetIdentity,
        destinationTarget: InputTargetIdentity,
        sourceCoordinate: DisplayCoordinate,
        destinationCoordinate: DisplayCoordinate,
        modifiers: [String] = [],
        speed: CursorSpeedPreset = .standard,
        expectedTopologyRevision: UInt64,
        requiredSourceSpaceID: UInt64? = nil,
        requiredDestinationSpaceID: UInt64? = nil,
        allowCrossApplication: Bool = false,
        requireVerification: Bool = false
    ) {
        self.sourceSelector = sourceSelector
        self.destinationSelector = destinationSelector
        self.sourceTarget = sourceTarget
        self.destinationTarget = destinationTarget
        self.sourceCoordinate = sourceCoordinate
        self.destinationCoordinate = destinationCoordinate
        self.modifiers = modifiers
        self.speed = speed
        self.expectedTopologyRevision = expectedTopologyRevision
        self.requiredSourceSpaceID = requiredSourceSpaceID
        self.requiredDestinationSpaceID = requiredDestinationSpaceID
        self.allowCrossApplication = allowCrossApplication
        self.requireVerification = requireVerification
    }
}

public enum MultiDisplayCoordinateResolver {
    /// Resolves a `DisplayCoordinate` on a strictly identified `WindowDisplay` and verifies
    /// containment inside both `display` (outside notch cutouts) and `target.windowBounds`.
    public static func resolvePoint(
        _ coordinate: DisplayCoordinate,
        on display: WindowDisplay,
        target: InputTargetIdentity
    ) -> Result<CGPoint, NativeInputError> {
        let point: CGPoint?
        switch coordinate {
        case .axPoint(let pt):
            point = pt
        case .displayLocal(let local):
            guard local.x.isFinite, local.y.isFinite else {
                return .failure(.invalidBounds("Display-local coordinates must be finite."))
            }
            point = DisplayCoordinateTransform.displayLocalPointToAX(local, displayBounds: display.bounds)
        case .normalized(let nx, let ny, let withinWorkArea):
            point = DisplayCoordinateTransform.normalizedToAXPoint(nx: nx, ny: ny, on: display, withinWorkArea: withinWorkArea)
        case .imagePixel(let px, let imageSizePx, let windowCrop, let imageContent):
            point = DisplayCoordinateTransform.imagePixelToAXPoint(
                px,
                imageSizePx: imageSizePx,
                windowBounds: target.windowBounds,
                display: display,
                windowCrop: windowCrop,
                imageContent: imageContent
            )
        }
        guard let resolved = point, resolved.x.isFinite, resolved.y.isFinite else {
            return .failure(.invalidBounds("Could not map coordinate onto display \(display.id)."))
        }
        guard display.containsPointSafely(resolved) else {
            return .failure(.invalidBounds("Resolved point lies outside display \(display.id) or inside its notch cutout."))
        }
        guard target.windowBounds.contains(resolved) else {
            return .failure(.invalidBounds("Resolved point lies outside target window bounds on display \(display.id)."))
        }
        return .success(resolved)
    }

    public static func resolveTargetDisplay(
        selector: String,
        target: InputTargetIdentity,
        displays: [WindowDisplay],
        expectedTopologyRevision: UInt64,
        requiredSpaceID: UInt64? = nil
    ) -> Result<WindowDisplay, NativeInputError> {
        guard target.hasStrictIdentity else {
            return .failure(.processOnlyFallbackForbidden("Display-targeted interaction requires strict window identity."))
        }
        guard !ActionRisk.protected(target.bundleID) else {
            return .failure(.unsafeOperation("Canopy does not operate protected app '\(target.bundleID)'."))
        }
        let currentRev = WindowDisplay.topologyRevision(for: displays)
        guard currentRev == expectedTopologyRevision else {
            return .failure(.displayMismatch("Display topology changed (expected \(expectedTopologyRevision), got \(currentRev))."))
        }
        let resolution = WindowDisplay.resolveSelector(
            selector,
            window: target.windowBounds,
            displays: displays,
            requiredSpaceID: requiredSpaceID
        )
        let display: WindowDisplay
        switch resolution {
        case .resolved(let d, _):
            display = d
        case .ambiguous(let msg):
            return .failure(.displayMismatch(msg))
        case .unavailable(let msg):
            return .failure(.displayMismatch(msg))
        }
        if let boundDisplayID = target.displayID, boundDisplayID != display.id {
            return .failure(.displayMismatch("Target window is bound to display \(boundDisplayID), not \(display.id)."))
        }
        guard display.bounds.intersects(target.windowBounds) else {
            return .failure(.displayMismatch("Target window does not reside on resolved display \(display.id)."))
        }
        return .success(display)
    }
}
