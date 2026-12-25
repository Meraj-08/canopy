import CoreGraphics
import CryptoKit
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
@Suite("P0.2 General desktop manipulation (offline deterministic)")
struct DesktopManipulationTests {
    // Mixed-DPI 3-display layout:
    // 1. Left external 1080p @ 1.0x (negative AX X)
    // 2. Middle MacBook Retina @ 2.0x with 38pt notch + aux menu regions + bottom Dock
    // 3. Right external 4K scaled @ 1.5x (negative AX Y)
    private let primaryTop: CGFloat = 982

    private var leftDisplay: WindowDisplay {
        WindowDisplay(
            cocoaBounds: CGRect(x: -1920, y: -98, width: 1920, height: 1080),
            visible: CGRect(x: -1920, y: -98, width: 1920, height: 1055),
            primaryTop: primaryTop,
            id: 101,
            scale: 1.0,
            rotationDegrees: 0,
            isPrimary: false,
            activeSpace: DisplaySpaceContext(spaceID: 1)
        )
    }

    private var middleRetina: WindowDisplay {
        WindowDisplay(
            cocoaBounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visible: CGRect(x: 0, y: 64, width: 1512, height: 894),
            primaryTop: primaryTop,
            id: 102,
            scale: 2.0,
            rotationDegrees: 0,
            isPrimary: true,
            notchTopInset: 38,
            auxiliaryTopLeft: CGRect(x: 0, y: 944, width: 650, height: 38),
            auxiliaryTopRight: CGRect(x: 862, y: 944, width: 650, height: 38),
            activeSpace: DisplaySpaceContext(spaceID: 2)
        )
    }

    private var rightExternal: WindowDisplay {
        WindowDisplay(
            cocoaBounds: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            visible: CGRect(x: 1512, y: 0, width: 2490, height: 1415),
            primaryTop: primaryTop,
            id: 103,
            scale: 1.5,
            rotationDegrees: 0,
            isPrimary: false,
            activeSpace: DisplaySpaceContext(spaceID: 3)
        )
    }

    private var threeDisplays: [WindowDisplay] { [leftDisplay, middleRetina, rightExternal] }

    private func makeAdmittedDriveAuthority() -> LiveExecutionAuthority {
        let authority = LiveExecutionAuthority(mode: .drive)
        let detector = HumanTakeoverDetector(revoking: authority)
        detector.arm()
        #expect(authority.admit { { detector.isArmed } })
        return authority
    }

    private func makeTarget(
        bundle: String = "com.apple.TextEdit",
        pid: pid_t = 1001,
        windowID: UInt32 = 501,
        bounds: CGRect = CGRect(x: 100, y: 100, width: 600, height: 500),
        doc: String? = "/Users/tester/Documents/a.txt",
        displayID: UInt32? = 102,
        generation: UInt64 = 3
    ) -> InputTargetIdentity {
        InputTargetIdentity(
            bundleID: bundle,
            pid: pid,
            windowID: windowID,
            windowBounds: bounds,
            documentPath: doc,
            requireDocumentIdentity: doc != nil,
            displayID: displayID,
            captureGeneration: generation
        )
    }

    // MARK: - Area 1: Cross-Window & Cross-Application Drag and Drop

    @Test func crossWindowAndCrossApplicationDragEnforcesIdentitySafetyGatesAndReadback() async throws {
        let transport = RecordingEventTransport(initialCursor: CGPoint(x: 120, y: 120))
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0)

        let finderSource = makeTarget(
            bundle: "com.apple.finder",
            pid: 2001,
            windowID: 801,
            bounds: CGRect(x: 50, y: 80, width: 500, height: 420),
            doc: "/Users/tester/Documents/Inbox",
            displayID: 102
        )
        let finderDest = makeTarget(
            bundle: "com.apple.finder",
            pid: 2001,
            windowID: 802,
            bounds: CGRect(x: 620, y: 80, width: 500, height: 420),
            doc: "/Users/tester/Documents/Archive",
            displayID: 102
        )
        let notesDest = makeTarget(
            bundle: "com.apple.Notes",
            pid: 2002,
            windowID: 901,
            bounds: CGRect(x: 640, y: 100, width: 520, height: 480),
            doc: nil,
            displayID: 102
        )
        let protectedDest = makeTarget(
            bundle: "com.apple.SecurityAgent",
            pid: 2099,
            windowID: 999,
            bounds: CGRect(x: 640, y: 100, width: 400, height: 300),
            doc: nil,
            displayID: 102
        )

        // 1. Cross-application drag is refused unless explicitly allowed AND approved
        let authority1 = makeAdmittedDriveAuthority()
        let unauthCrossApp = DragAndDropRequest(
            sourceTarget: finderSource,
            destinationTarget: notesDest,
            startPoint: CGPoint(x: 200, y: 200),
            endPoint: CGPoint(x: 800, y: 250),
            allowCrossApplication: false
        )
        let resUnauth = await driver.dragAndDrop(
            unauthCrossApp,
            authority: authority1,
            verifySourceTarget: { finderSource },
            verifyDestinationTarget: { notesDest }
        )
        #expect(!resUnauth.ok && resUnauth.dispatchCertainty == .notSent)
        #expect(transport.events.isEmpty)

        // 2. Protected destination is ALWAYS refused even with allowCrossApplication == true
        let protectedReq = DragAndDropRequest(
            sourceTarget: finderSource,
            destinationTarget: protectedDest,
            startPoint: CGPoint(x: 200, y: 200),
            endPoint: CGPoint(x: 750, y: 200),
            allowCrossApplication: true
        )
        let resProtected = await driver.dragAndDrop(
            protectedReq,
            authority: authority1,
            verifySourceTarget: { finderSource },
            verifyDestinationTarget: { protectedDest },
            confirm: { _ in true }
        )
        #expect(!resProtected.ok && resProtected.dispatchCertainty == .notSent)
        #expect(transport.events.isEmpty)

        // 3. Cross-application drag declined by user sends zero events
        let allowedCrossApp = DragAndDropRequest(
            sourceTarget: finderSource,
            destinationTarget: notesDest,
            startPoint: CGPoint(x: 200, y: 200),
            endPoint: CGPoint(x: 820, y: 280),
            allowCrossApplication: true,
            requireVerification: true
        )
        var promptReason: String?
        let resDeclined = await driver.dragAndDrop(
            allowedCrossApp,
            authority: authority1,
            verifySourceTarget: { finderSource },
            verifyDestinationTarget: { notesDest },
            confirm: { reason in promptReason = reason; return false }
        )
        #expect(!resDeclined.ok && resDeclined.dispatchCertainty == .notSent)
        #expect(promptReason?.contains("com.apple.finder") == true)
        #expect(transport.events.isEmpty)

        // 4. Approved cross-application drag with unobscured check + independent readback succeeds as verified
        var droppedIntoNotes = false
        transport.onPost = { record, _ in
            if case .mouseUp = record { droppedIntoNotes = true }
        }
        let resVerified = await driver.dragAndDrop(
            allowedCrossApp,
            authority: authority1,
            verifySourceTarget: { finderSource },
            verifyDestinationTarget: { notesDest },
            confirm: { _ in true },
            verifyUnobscured: { _, _ in true },
            verifyReadback: { droppedIntoNotes ? .verified("Attachment appeared in Notes window 901") : .unchanged }
        )
        #expect(resVerified.ok && resVerified.verified && resVerified.dispatchCertainty == .observedEffect)
        #expect(resVerified.evidence.contains("Notes window 901"))
        transport.onPost = nil

        // 5. Obscured destination blocks cross-window drag with zero events
        transport.clear()
        let crossWinReq = DragAndDropRequest(
            sourceTarget: finderSource,
            destinationTarget: finderDest,
            startPoint: CGPoint(x: 180, y: 200),
            endPoint: CGPoint(x: 780, y: 240),
            requireVerification: true
        )
        let resObscured = await driver.dragAndDrop(
            crossWinReq,
            authority: authority1,
            verifySourceTarget: { finderSource },
            verifyDestinationTarget: { finderDest },
            confirm: { _ in true },
            verifyUnobscured: { pt, _ in pt == CGPoint(x: 180, y: 200) } // destination obscured
        )
        #expect(!resObscured.ok && resObscured.dispatchCertainty == .notSent)
        if case .modalOrSecureBlocked = resObscured.error {} else {
            Issue.record("Expected modalOrSecureBlocked when destination drop point is obscured")
        }
        #expect(transport.events.isEmpty)

        // 6. Same-app cross-window drag (different documentPath or modifiers) MUST refuse when confirm is nil
        transport.clear()
        let diffDocCrossWinNoConfirm = await driver.dragAndDrop(
            crossWinReq,
            authority: authority1,
            verifySourceTarget: { finderSource },
            verifyDestinationTarget: { finderDest },
            confirm: nil
        )
        #expect(!diffDocCrossWinNoConfirm.ok && diffDocCrossWinNoConfirm.dispatchCertainty == .notSent)
        if case .unsafeOperation = diffDocCrossWinNoConfirm.error {} else {
            Issue.record("Expected unsafeOperation refusal when confirm is nil for cross-document cross-window drag")
        }
        #expect(transport.events.isEmpty)

        let sameDocModCrossWin = DragAndDropRequest(
            sourceTarget: makeTarget(bundle: "com.apple.finder", pid: 2001, windowID: 801, bounds: finderSource.windowBounds, doc: nil, displayID: 102),
            destinationTarget: makeTarget(bundle: "com.apple.finder", pid: 2001, windowID: 802, bounds: finderDest.windowBounds, doc: nil, displayID: 102),
            startPoint: CGPoint(x: 180, y: 200),
            endPoint: CGPoint(x: 780, y: 240),
            modifiers: ["alt"]
        )
        let modCrossWinNoConfirm = await driver.dragAndDrop(
            sameDocModCrossWin,
            authority: authority1,
            verifySourceTarget: { sameDocModCrossWin.sourceTarget },
            verifyDestinationTarget: { sameDocModCrossWin.destinationTarget },
            confirm: nil
        )
        #expect(!modCrossWinNoConfirm.ok && modCrossWinNoConfirm.dispatchCertainty == .notSent)
        if case .unsafeOperation = modCrossWinNoConfirm.error {} else {
            Issue.record("Expected unsafeOperation refusal when confirm is nil for modified cross-window drag")
        }
        #expect(transport.events.isEmpty)

        // 7. Cross-window drag where readback sees no change fails when requireVerification == true
        let resUnchanged = await driver.dragAndDrop(
            crossWinReq,
            authority: authority1,
            verifySourceTarget: { finderSource },
            verifyDestinationTarget: { finderDest },
            confirm: { _ in true },
            verifyReadback: { .unchanged }
        )
        #expect(!resUnchanged.ok && !resUnchanged.verified)
        if case .readbackMismatch = resUnchanged.error {} else {
            Issue.record("Expected readbackMismatch when verified cross-window drag reports unchanged")
        }

        // 7. Mid-drag destination window change immediately releases mouse AND held modifiers
        transport.clear()
        let modCrossWin = DragAndDropRequest(
            sourceTarget: finderSource,
            destinationTarget: finderDest,
            startPoint: CGPoint(x: 180, y: 200),
            endPoint: CGPoint(x: 780, y: 240),
            modifiers: ["alt"],
            speed: .calm,
            maxSteps: 16
        )
        var liveDest = finderDest
        var dragSteps = 0
        transport.onPost = { record, _ in
            if case .mouseDraggedModified = record {
                dragSteps += 1
                if dragSteps == 2 {
                    liveDest = self.makeTarget(
                        bundle: "com.apple.finder",
                        pid: 2001,
                        windowID: 899,
                        bounds: finderDest.windowBounds,
                        doc: "/Users/tester/Documents/Archive",
                        displayID: 102
                    )
                }
            }
        }
        let resDestSwap = await driver.dragAndDrop(
            modCrossWin,
            authority: authority1,
            verifySourceTarget: { finderSource },
            verifyDestinationTarget: { liveDest },
            confirm: { _ in true }
        )
        #expect(!resDestSwap.ok && resDestSwap.releasedHeldInputs == 2) // alt key + left mouse button
        if case .windowIdentityMismatch = resDestSwap.error {} else {
            Issue.record("Expected windowIdentityMismatch when destination swapped mid-drag")
        }
        #expect(transport.events.contains { if case .keyUp(58, _, _) = $0 { true } else { false } })
        if case .mouseUp("left", _, _, _) = transport.events.last {} else {
            Issue.record("Expected emergency mouseUp after mid-drag destination swap")
        }
    }

    // MARK: - Area 2: General Visual / Coordinate Control for Inaccessible Elements

    @Test func visualCoordinateControlValidatesBoundsAXFirstFreshnessApprovalAndExecutes() async throws {
        let transport = RecordingEventTransport(initialCursor: CGPoint(x: 50, y: 50))
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0)
        let authority = makeAdmittedDriveAuthority()

        let winBounds = CGRect(x: 100, y: 80, width: 800, height: 600)
        let scope = WindowCaptureScope(
            pid: 3001,
            bundle: "com.figma.Desktop",
            windowID: 700,
            bounds: winBounds,
            display: middleRetina.displayGeometry
        )
        let imageSize = CGSize(width: 1600, height: 1200) // 2.0x Retina

        func makeReq(
            pixel: CGPoint = CGPoint(x: 400, y: 300),
            op: VisualCoordinateOperation = .click(button: "right", clickCount: 1, modifiers: ["shift"]),
            desc: String = "Custom layer swatch"
        ) -> VisualCoordinateRequest {
            VisualCoordinateRequest(
                scope: scope,
                imageSizePx: imageSize,
                frameSeq: 42,
                captureGeneration: 7,
                layoutRevision: 3,
                frameTimestamp: 100.0,
                pixelPoint: pixel,
                operation: op,
                targetDescription: desc,
                requireVerification: true
            )
        }

        func makeSnap(
            now: Double = 100.4,
            unobscured: Bool = true,
            secureInWindow: Bool = false,
            namedAX: Bool = false,
            pixelsUnchanged: Bool = true,
            generation: UInt64 = 7,
            frontmost: Bool = true
        ) -> VisualTargetVerificationSnapshot {
            VisualTargetVerificationSnapshot(
                currentScope: scope,
                currentGeneration: generation,
                currentLayoutRevision: 3,
                nowTimestamp: now,
                isUnobscured: unobscured,
                hasSecureControlInWindow: secureInWindow,
                hitAccessibleRole: namedAX ? "AXButton" : "AXUnknown",
                hitAccessibleIsInteractiveNamedControl: namedAX,
                hitAccessibleIsSecure: false,
                framePixelsUnchanged: pixelsUnchanged,
                targetIsFrontmost: frontmost
            )
        }

        // 1. AX-first enforcement: refuse coordinate click when an accessible named control exists
        let axFirst = await driver.performVisualCoordinate(
            makeReq(),
            authority: authority,
            displays: threeDisplays,
            sampleSnapshot: { makeSnap(namedAX: true) },
            confirm: { _ in true }
        )
        #expect(!axFirst.ok && axFirst.dispatchCertainty == .notSent)
        if case .unsupportedControl = axFirst.error {} else {
            Issue.record("Expected AX-first refusal when named interactive control exists")
        }
        #expect(transport.events.isEmpty)

        // 2. Stale frame, secure control, obscured point, CAPTCHA description, and missing approval all refuse cleanly
        let stale = await driver.performVisualCoordinate(
            makeReq(), authority: authority, displays: threeDisplays,
            sampleSnapshot: { makeSnap(now: 105.0) }, confirm: { _ in true }
        )
        #expect(!stale.ok && stale.error != nil && transport.events.isEmpty)

        let secure = await driver.performVisualCoordinate(
            makeReq(), authority: authority, displays: threeDisplays,
            sampleSnapshot: { makeSnap(secureInWindow: true) }, confirm: { _ in true }
        )
        #expect(!secure.ok && transport.events.isEmpty)

        let obscured = await driver.performVisualCoordinate(
            makeReq(), authority: authority, displays: threeDisplays,
            sampleSnapshot: { makeSnap(unobscured: false) }, confirm: { _ in true }
        )
        #expect(!obscured.ok && transport.events.isEmpty)

        let captcha = await driver.performVisualCoordinate(
            makeReq(desc: "I am not a robot captcha checkbox"),
            authority: authority, displays: threeDisplays,
            sampleSnapshot: { makeSnap() }, confirm: { _ in true }
        )
        #expect(!captcha.ok && transport.events.isEmpty)

        let noApproval = await driver.performVisualCoordinate(
            makeReq(), authority: authority, displays: threeDisplays,
            sampleSnapshot: { makeSnap() }, confirm: nil
        )
        #expect(!noApproval.ok && transport.events.isEmpty)

        // 3. Pixels changing while approval prompt is open aborts post-approval with zero writes
        var samples = 0
        let shifted = await driver.performVisualCoordinate(
            makeReq(),
            authority: authority,
            displays: threeDisplays,
            sampleSnapshot: {
                samples += 1
                return makeSnap(pixelsUnchanged: samples == 1)
            },
            confirm: { _ in true }
        )
        #expect(!shifted.ok && shifted.dispatchCertainty == .notSent && transport.events.isEmpty)

        // 4. Verified visual right+shift click maps 2.0x pixel (400, 300) -> window local (200, 150) -> AX (300, 230)
        let okClick = await driver.performVisualCoordinate(
            makeReq(pixel: CGPoint(x: 400, y: 300), op: .click(button: "right", clickCount: 1, modifiers: ["shift"])),
            authority: authority,
            displays: threeDisplays,
            sampleSnapshot: { makeSnap() },
            confirm: { _ in true },
            verifyReadback: { .verified("Context menu opened on custom canvas swatch") }
        )
        #expect(okClick.ok && okClick.verified)
        let expectedPoint = CGPoint(x: 300, y: 230)
        #expect(transport.events.contains {
            if case .mouseDownModified("right", let pt, 1, let flags, _) = $0 {
                return pt == expectedPoint && flags == CGEventFlags.maskShift.rawValue
            }
            return false
        })

        // 5. Visual coordinate drag on inaccessible surface maps both endpoints and runs cleanly
        transport.clear()
        let okDrag = await driver.performVisualCoordinate(
            makeReq(
                pixel: CGPoint(x: 200, y: 200),
                op: .drag(endPixel: CGPoint(x: 600, y: 500), modifiers: ["alt"], speed: .quick),
                desc: "Duplicate custom vector node"
            ),
            authority: authority,
            displays: threeDisplays,
            sampleSnapshot: { makeSnap() },
            confirm: { _ in true },
            verifyReadback: { .verified("Node duplicated") }
        )
        #expect(okDrag.ok && okDrag.verified)
        #expect(transport.events.contains {
            if case .mouseDownModified("left", let pt, 1, let flags, _) = $0 {
                return pt == CGPoint(x: 200, y: 180) && flags == CGEventFlags.maskAlternate.rawValue
            }
            return false
        })
        #expect(transport.events.contains {
            if case .mouseUpModified("left", let pt, 1, let flags, _) = $0 {
                return pt == CGPoint(x: 400, y: 330) && flags == CGEventFlags.maskAlternate.rawValue
            }
            return false
        })
    }

    // MARK: - Area 3: Complex Keyboard/Mouse Combinations + URL & Folder Opening

    @Test func complexMouseKeyboardCombinationsAndChordScrollWorkAndCleanUpOnStop() async throws {
        let transport = RecordingEventTransport(initialCursor: CGPoint(x: 150, y: 150))
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0)
        let authority = makeAdmittedDriveAuthority()
        let target = makeTarget()

        // 1. Triple-click with Cmd+Shift modifiers
        let triple = await driver.click(
            MouseClickRequest(
                target: target,
                point: CGPoint(x: 250, y: 250),
                button: "left",
                clickCount: 3,
                modifiers: ["cmd", "shift"],
                speed: .quick
            ),
            authority: authority,
            verifyTarget: { target }
        )
        #expect(triple.ok && triple.stepsExecuted == 3)
        let expectedFlags = CGEventFlags([.maskCommand, .maskShift]).rawValue
        let clickStates = transport.events.compactMap { record -> Int64? in
            if case .mouseDownModified("left", _, let state, let flags, _) = record, flags == expectedFlags {
                return state
            }
            return nil
        }
        #expect(clickStates == [1, 2, 3])
        // Both modifier keys pressed and cleanly released
        #expect(transport.events.contains { if case .keyUp(55, _, _) = $0 { true } else { false } })
        #expect(transport.events.contains { if case .keyUp(56, _, _) = $0 { true } else { false } })

        // 2. Right-click and middle-click
        transport.clear()
        let rightClick = await driver.click(
            MouseClickRequest(target: target, point: CGPoint(x: 260, y: 260), button: "right", clickCount: 1, speed: .quick),
            authority: authority,
            verifyTarget: { target }
        )
        #expect(rightClick.ok)
        #expect(transport.events.contains { if case .mouseDown("right", _, 1, _) = $0 { true } else { false } })

        transport.clear()
        let middleClick = await driver.click(
            MouseClickRequest(target: target, point: CGPoint(x: 270, y: 270), button: "middle", clickCount: 1, speed: .quick),
            authority: authority,
            verifyTarget: { target }
        )
        #expect(middleClick.ok)
        #expect(transport.events.contains { if case .mouseDown("middle", _, 1, _) = $0 { true } else { false } })

        // 3. Chord+scroll (`cmd+scroll`) stamps flags, sums exact delta, and releases Cmd
        transport.clear()
        let chordScroll = await driver.smoothScroll(
            SmoothScrollRequest(target: target, dx: 0, dy: -120, steps: 4, durationMs: 80, modifiers: ["cmd"]),
            authority: authority,
            verifyTarget: { target }
        )
        #expect(chordScroll.ok && chordScroll.stepsExecuted == 4)
        let modScrollDeltas = transport.events.compactMap { record -> Int32? in
            if case .scrollWheelModified(0, let dy, _, let flags, _) = record {
                #expect(flags == CGEventFlags.maskCommand.rawValue)
                return dy
            }
            return nil
        }
        #expect(modScrollDeltas.count == 4 && modScrollDeltas.reduce(0, +) == -120)
        #expect(transport.events.contains { if case .keyUp(55, _, _) = $0 { true } else { false } })

        // 4. Stop mid-chord+scroll immediately releases held Cmd modifier and halts remaining steps
        transport.clear()
        var scrollCount = 0
        transport.onPost = { record, _ in
            if case .scrollWheelModified = record {
                scrollCount += 1
                if scrollCount == 2 { authority.revoke() }
            }
        }
        let abortedScroll = await driver.smoothScroll(
            SmoothScrollRequest(target: target, dx: 0, dy: -300, steps: 8, durationMs: 120, modifiers: ["ctrl"]),
            authority: authority,
            verifyTarget: { target }
        )
        #expect(!abortedScroll.ok && abortedScroll.error == .authorityRevoked)
        #expect(abortedScroll.stepsExecuted == 2 && abortedScroll.releasedHeldInputs == 1)
        #expect(transport.events.contains { if case .keyUp(59, _, _) = $0 { true } else { false } })
    }

    @Test func safeURLAndFolderOpenerEnforcesSchemeHostHomeSymlinkApprovalAndStopBoundaries() async {
        let home = "/Users/tester"
        let fs = InMemoryFolderValidationFileSystem(
            directories: [
                home,
                "\(home)/Documents",
                "\(home)/Documents/Reports",
                "\(home)/Library",
                "\(home)/library",
                "\(home)/public",
                "\(home)/applications",
                "\(home)/.ssh",
                "/etc"
            ],
            symlinks: [
                "\(home)/Documents/EscapeLink": "/etc"
            ],
            packages: [
                "\(home)/Desktop/Demo.app"
            ]
        )
        let openTransport = RecordingOpenTargetTransport()
        let opener = SafeTargetOpener(transport: openTransport, fileSystem: fs, homeDirectory: home)
        let authority = makeAdmittedDriveAuthority()

        // Unsafe URLs must fail before confirmation
        for badURL in [
            "",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "data:text/html,hi",
            "ssh://root@example.com",
            "https://user:pass@example.com/secret",
            "http://127.0.0.1:8080/admin",
            "http://127.1/",
            "http://2130706433/",
            "http://0x7f000001/",
            "http://0177.0.0.1/",
            "http://2852039166/",
            "http://localhost/internal",
            "http://localhost./",
            "http://metadata.google.internal./",
            "http://printer.local./",
            "http://sub.localhost./",
            "http://169.254.169.254/latest/meta-data",
            "http://[::1]:8080/admin",
            "http://[0:0:0:0:0:0:0:1]/admin",
            "http://[::]/",
            "http://[fe80::1]/",
            "http://[fe80::1%25en0]/",
            "http://[fc00::1]/",
            "http://[fd12:3456::1]/",
            "http://[::ffff:127.0.0.1]/",
            "http://[::ffff:7f00:1]/",
            "http://[::ffff:10.0.0.1]/",
            "http://[::ffff:169.254.169.254]/",
            "https://example.com/has space",
            "mailto:not-an-email"
        ] {
            let res = await opener.openURL(badURL, authority: authority, confirm: { _ in true })
            #expect(!res.ok && res.dispatchCertainty == .notSent, "Expected refusal for URL: \(badURL)")
        }
        #expect(openTransport.openedURLs.isEmpty)
        // Public IPv6 literal remains allowed (parity with Python ipaddress)
        #expect(!OpenTargetValidator.isPrivateOrLoopbackHost("2001:4860:4860::8888"))
        #expect(!OpenTargetValidator.isPrivateOrLoopbackHost("::ffff:8.8.8.8"))

        // Valid HTTPS URL declined by user opens nothing
        let declinedURL = await opener.openURL("https://example.com/docs", authority: authority, confirm: { _ in false })
        #expect(!declinedURL.ok && openTransport.openedURLs.isEmpty)

        // Valid HTTPS + mailto URLs approved by user succeed
        let okHTTPS = await opener.openURL("https://example.com/docs", authority: authority, confirm: { _ in true })
        #expect(okHTTPS.ok && okHTTPS.verified)
        let okMailto = await opener.openURL("mailto:team@example.com", authority: authority, confirm: { _ in true })
        #expect(okMailto.ok && okMailto.verified)
        #expect(openTransport.openedURLs.map(\.absoluteString) == ["https://example.com/docs", "mailto:team@example.com"])

        // Unsafe folders must fail before confirmation
        for badFolder in [
            "",
            "/etc",
            "\(home)/Documents/../../etc",
            "\(home)/Library",
            "\(home)/library",
            "~/library",
            "~/LIBRARY",
            "~/public",
            "~/applications",
            "~/Applications",
            "\(home)/.ssh",
            "~/Documents/EscapeLink",
            "~/Desktop/Demo.app",
            "~/Documents/DoesNotExist"
        ] {
            let res = await opener.openFolder(badFolder, authority: authority, confirm: { _ in true })
            #expect(!res.ok && res.dispatchCertainty == .notSent, "Expected refusal for folder: \(badFolder)")
        }
        #expect(openTransport.openedFolders.isEmpty)

        // Valid home folder approved succeeds
        let okFolder = await opener.openFolder("~/Documents/Reports", authority: authority, confirm: { _ in true })
        #expect(okFolder.ok && okFolder.verified)
        #expect(openTransport.openedFolders == ["\(home)/Documents/Reports"])

        // Background mode and revoked authority block both URL and folder opening
        let bgAuth = LiveExecutionAuthority(mode: .background)
        #expect(bgAuth.admit(detector: nil))
        let bgURL = await opener.openURL("https://example.com", authority: bgAuth, confirm: { _ in true })
        #expect(!bgURL.ok && bgURL.error == .requiresDriveMode("Opening URLs requires Drive mode."))

        authority.revoke()
        let revokedFolder = await opener.openFolder("~/Documents/Reports", authority: authority, confirm: { _ in true })
        #expect(!revokedFolder.ok && revokedFolder.error == .authorityRevoked)
    }

    // MARK: - Area 4: Canvas Manipulation Primitives

    @Test func canvasPrimitivesEnforceSafeBoundsApprovalsAndCleanStopRelease() async throws {
        let transport = RecordingEventTransport(initialCursor: CGPoint(x: 200, y: 200))
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0)
        let authority = makeAdmittedDriveAuthority()

        let winBounds = CGRect(x: 100, y: 80, width: 1000, height: 700)
        let canvasBounds = CGRect(x: 200, y: 140, width: 700, height: 500)
        let target = makeTarget(bundle: "com.figma.Desktop", pid: 4001, windowID: 601, bounds: winBounds, doc: nil, displayID: 102)
        let surface = CanvasSurface(target: target, canvasBounds: canvasBounds, safeInset: 4)

        // 1. Out-of-canvas waypoint is refused with zero events
        let outsideDraw = CanvasRequest(
            surface: surface,
            operation: .dragDraw(points: [CGPoint(x: 250, y: 250), CGPoint(x: 120, y: 250)], speed: .quick)
        )
        let resOut = await driver.performCanvas(outsideDraw, authority: authority, displays: threeDisplays, verifyTarget: { target }, confirm: { _ in true })
        #expect(!resOut.ok && resOut.dispatchCertainty == .notSent && transport.events.isEmpty)

        // 2. Canvas extending outside window bounds is refused
        let badSurface = CanvasSurface(target: target, canvasBounds: CGRect(x: 50, y: 140, width: 700, height: 500))
        let badRes = await driver.performCanvas(
            CanvasRequest(surface: badSurface, operation: .zoom(anchor: CGPoint(x: 300, y: 300), delta: 120)),
            authority: authority,
            verifyTarget: { target }
        )
        #expect(!badRes.ok && transport.events.isEmpty)

        // 3. Drag-draw requires confirmation (mutating); succeeds when approved with shift modifier
        let drawReq = CanvasRequest(
            surface: surface,
            operation: .dragDraw(
                points: [CGPoint(x: 260, y: 200), CGPoint(x: 400, y: 260), CGPoint(x: 520, y: 340)],
                modifiers: ["shift"],
                speed: .quick
            ),
            requireVerification: true
        )
        let drawNoConfirm = await driver.performCanvas(drawReq, authority: authority, verifyTarget: { target }, confirm: nil)
        #expect(!drawNoConfirm.ok && transport.events.isEmpty)

        let drawOK = await driver.performCanvas(
            drawReq, authority: authority, displays: threeDisplays,
            verifyTarget: { target }, confirm: { _ in true },
            verifyReadback: { .verified("Stroke committed on canvas") }
        )
        #expect(drawOK.ok && drawOK.verified)
        #expect(transport.events.contains { if case .mouseDownModified("left", CGPoint(x: 260, y: 200), 1, _, _) = $0 { true } else { false } })
        #expect(transport.events.contains { if case .mouseUpModified("left", CGPoint(x: 520, y: 340), 1, _, _) = $0 { true } else { false } })

        // 4. Canvas pan (space+drag, middle-drag, scroll-wheel)
        transport.clear()
        let spacePan = await driver.performCanvas(
            CanvasRequest(surface: surface, operation: .pan(start: CGPoint(x: 300, y: 300), end: CGPoint(x: 500, y: 350), mode: .spaceDrag, speed: .quick)),
            authority: authority, verifyTarget: { target }
        )
        #expect(spacePan.ok)
        #expect(transport.events.contains { if case .keyDown(49, _, _) = $0 { true } else { false } })
        #expect(transport.events.contains { if case .keyUp(49, _, _) = $0 { true } else { false } })

        transport.clear()
        let midPan = await driver.performCanvas(
            CanvasRequest(surface: surface, operation: .pan(start: CGPoint(x: 300, y: 300), end: CGPoint(x: 450, y: 380), mode: .middleDrag, speed: .quick)),
            authority: authority, verifyTarget: { target }
        )
        #expect(midPan.ok)
        #expect(transport.events.contains { if case .mouseDown("middle", _, 1, _) = $0 { true } else { false } })

        // 5. Canvas zoom (cmd+scroll) & invalid zoom modifier rejected
        transport.clear()
        let badZoom = await driver.performCanvas(
            CanvasRequest(surface: surface, operation: .zoom(anchor: CGPoint(x: 450, y: 350), delta: 150, steps: 4, modifier: "shift")),
            authority: authority, verifyTarget: { target }
        )
        #expect(!badZoom.ok && transport.events.isEmpty)

        let okZoom = await driver.performCanvas(
            CanvasRequest(surface: surface, operation: .zoom(anchor: CGPoint(x: 450, y: 350), delta: 150, steps: 5, modifier: "cmd")),
            authority: authority, verifyTarget: { target }
        )
        #expect(okZoom.ok && okZoom.stepsExecuted == 5)
        #expect(transport.events.contains { if case .scrollWheelModified(0, _, _, let f, _) = $0 { f == CGEventFlags.maskCommand.rawValue } else { false } })

        // 6. Canvas resize (requires confirmation) & marquee selection
        transport.clear()
        let resizeOK = await driver.performCanvas(
            CanvasRequest(surface: surface, operation: .resize(handleStart: CGPoint(x: 320, y: 240), handleEnd: CGPoint(x: 480, y: 400), modifiers: ["shift"], speed: .quick), requireVerification: true),
            authority: authority, verifyTarget: { target }, confirm: { _ in true },
            verifyReadback: { .verified("Layer resized to 160x160") }
        )
        #expect(resizeOK.ok && resizeOK.verified)

        transport.clear()
        let marqueeOK = await driver.performCanvas(
            CanvasRequest(surface: surface, operation: .marqueeSelect(origin: CGPoint(x: 240, y: 200), end: CGPoint(x: 600, y: 480), modifiers: ["shift"], speed: .quick)),
            authority: authority, verifyTarget: { target }
        )
        #expect(marqueeOK.ok)

        // 7. Stop mid-space+drag pan releases BOTH Space key and left mouse button immediately
        transport.clear()
        var panDrags = 0
        transport.onPost = { record, _ in
            if case .mouseDragged = record {
                panDrags += 1
                if panDrags == 2 { authority.revoke() }
            }
        }
        let stoppedPan = await driver.performCanvas(
            CanvasRequest(surface: surface, operation: .pan(start: CGPoint(x: 250, y: 250), end: CGPoint(x: 800, y: 550), mode: .spaceDrag, speed: .calm)),
            authority: authority, verifyTarget: { target }
        )
        #expect(!stoppedPan.ok && stoppedPan.error == .authorityRevoked)
        #expect(stoppedPan.releasedHeldInputs == 2) // Space key + left mouse button
        #expect(transport.events.contains { if case .keyUp(49, _, _) = $0 { true } else { false } })
        if case .mouseUp("left", _, _, _) = transport.events.last {} else {
            Issue.record("Expected emergency mouseUp on Stop during canvas space+drag pan")
        }
    }

    @Test func streamingDrawingValidatesEntireBatchAndStopsDuringLaterStroke() async throws {
        let target = makeTarget()
        let surface = CanvasSurface(target: target, canvasBounds: target.windowBounds)
        let bounds = CGRect(x: 160, y: 160, width: 160, height: 80)
        let handwriting = try CanvasStrokePlanner.handwriting("Hi!", in: bounds)
        let freehand = try CanvasStrokePlanner.freehand(
            points: [CGPoint(x: 240, y: 260), CGPoint(x: 260, y: 280), CGPoint(x: 310, y: 270)],
            in: surface.safeRect
        )
        let strokes = handwriting + freehand
        let transport = RecordingEventTransport(initialCursor: .zero)
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0)
        let authority = makeAdmittedDriveAuthority()
        var approvals = 0
        var readbacks = 0
        let request = CanvasRequest(surface: surface, operation: .drawStrokes(strokes: strokes), requireVerification: true)
        let invalid = CanvasRequest(surface: surface, operation: .drawStrokes(strokes: strokes + [[.zero, .zero]]))
        let refused = await driver.performCanvas(invalid, authority: authority, verifyTarget: { target }, confirm: { _ in
            approvals += 1
            return true
        })
        #expect(refused.dispatchCertainty == .notSent)
        #expect(approvals == 0 && transport.events.isEmpty)

        let completed = await driver.performCanvas(
            request, authority: authority, verifyTarget: { target },
            confirm: { _ in approvals += 1; return true },
            verifyReadback: { readbacks += 1; return .verified("Final canvas change") }
        )
        #expect(completed.verified)
        #expect(approvals == 1 && readbacks == 1)
        #expect(transport.events.compactMap { event in
            if case .mouseDown("left", let point, _, _) = event { return point }
            return nil
        } == strokes.compactMap(\.first))
        #expect(transport.events.contains {
            if case .mouseDragged("left", let point, _) = $0 {
                return (240..<260).contains(point.x) && (260..<280).contains(point.y)
            }
            return false
        })

        transport.clear()
        var penDowns = 0
        let stopAuthority = makeAdmittedDriveAuthority()
        transport.onPost = { event, _ in
            if case .mouseDown = event { penDowns += 1 }
            if case .mouseDragged = event, penDowns == 2 { stopAuthority.revoke() }
        }
        let stopped = await driver.performCanvas(
            request, authority: stopAuthority, verifyTarget: { target }, confirm: { _ in true },
            verifyReadback: { readbacks += 1; return .verified("Unexpected readback") }
        )
        #expect(stopped.error == .authorityRevoked)
        #expect(stopped.dispatchCertainty == .possiblySent)
        #expect(stopped.releasedHeldInputs == 1 && penDowns == 2 && readbacks == 1)
        if case .mouseUp("left", _, _, _) = transport.events.last {} else {
            Issue.record("Stop should release the mouse and finish the event stream.")
        }
    }

    @Test func handwritingShapesTextAndScalesInPointSpace() throws {
        let original = CGRect(x: 0, y: 0, width: 320, height: 180)
        let moved = CGRect(x: -400, y: 100, width: 640, height: 360)
        let text = "Café العربية 日本語 😀"
        let strokes = try CanvasStrokePlanner.handwriting(text, in: original)
        // Short labels use the same line breaks at both sizes.
        let larger = try CanvasStrokePlanner.handwriting(text, in: moved)
        #expect(!strokes.isEmpty && strokes.count == larger.count)
        #expect(try CanvasStrokePlanner.handwriting("😀", in: original).count > 0)
        // Dots keep a minimum length, so only longer strokes scale exactly.
        let exact = zip(strokes, larger).filter { stroke, _ in
            zip(stroke, stroke.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) } > 2.5
        }
        #expect(exact.count > strokes.count / 2)
        for (small, big) in exact.flatMap({ zip($0.0, $0.1) }) {
            #expect(abs(small.x * 2 + moved.minX - big.x) < 0.001)
            #expect(abs(small.y * 2 + moved.minY - big.y) < 0.001)
        }
        // One pen line per letter, not the two edges of each stem.
        #expect(try CanvasStrokePlanner.handwriting("l", in: original).count == 1)
        #expect(try CanvasStrokePlanner.handwriting("i", in: original).count == 2)
        let ring = try #require(try CanvasStrokePlanner.handwriting("o", in: original).first)
        let gap = hypot(ring[0].x - ring[ring.count - 1].x, ring[0].y - ring[ring.count - 1].y)
        #expect(gap < 12, "A round letter should close.")
        // Dots in small writing must still be long enough for the native driver.
        let small = CGRect(x: 200, y: 200, width: 60, height: 12)
        for stroke in try CanvasStrokePlanner.handwriting("i. j: ñ é ü", in: small) {
            let length = zip(stroke, stroke.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
            #expect(length >= 2 && stroke.allSatisfy { small.insetBy(dx: -0.01, dy: -0.01).contains($0) })
        }
        #expect(throws: NativeInputError.self) {
            try CanvasStrokePlanner.handwriting(" \n ", in: original)
        }
    }

    // MARK: - Area 5: Reliable Multi-Monitor Interaction

    @Test func multiMonitorCoordinateTransformsDisplayFocusClickAndCrossDisplayDrag() async throws {
        let displays = threeDisplays
        let rev = WindowDisplay.topologyRevision(for: displays)

        // 1. Mixed-DPI point round-trips across negative X, notched Retina, negative Y, and rotations
        for rot in [0, 90, 180, 270] {
            let rotated = WindowDisplay(
                cocoaBounds: CGRect(x: -1440, y: 0, width: 1440, height: 900),
                visible: CGRect(x: -1440, y: 0, width: 1440, height: 875),
                primaryTop: primaryTop,
                id: 505,
                scale: 1.5,
                rotationDegrees: rot
            )
            let pt = CGPoint(x: -900, y: 420)
            let px = rotated.axPointToBackingPixel(pt, cropOriginPx: CGPoint(x: 30, y: 45))
            let back = rotated.backingPixelToAXPoint(px, cropOriginPx: CGPoint(x: 30, y: 45))
            #expect(abs(back.x - pt.x) < 1e-6 && abs(back.y - pt.y) < 1e-6)
        }

        // Notch safety: center notch point rejected, auxiliary left/right menu area allowed
        #expect(!middleRetina.containsPointSafely(CGPoint(x: 756, y: 18)))
        #expect(middleRetina.containsPointSafely(CGPoint(x: 200, y: 18)))
        #expect(middleRetina.containsPointSafely(CGPoint(x: 756, y: 60)))

        // Strict point-to-display lookup never falls back to primary
        #expect(WindowDisplay.resolveDisplay(atAXPoint: CGPoint(x: -1200, y: 300), in: displays).display?.id == 101)
        #expect(WindowDisplay.resolveDisplay(atAXPoint: CGPoint(x: 2000, y: -200), in: displays).display?.id == 103)
        #expect(WindowDisplay.resolveDisplay(atAXPoint: CGPoint(x: 9999, y: 9999), in: displays).display == nil)

        // 2. Display-targeted focus on left monitor & refusal on ambiguous/changed topology
        let transport = RecordingEventTransport()
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0)
        let authority = makeAdmittedDriveAuthority()

        let leftWindow = makeTarget(
            bundle: "com.apple.Safari",
            pid: 5001,
            windowID: 1101,
            bounds: CGRect(x: -1700, y: 100, width: 1200, height: 800),
            doc: nil,
            displayID: 101
        )
        let rightWindow = makeTarget(
            bundle: "com.apple.Notes",
            pid: 5002,
            windowID: 1102,
            bounds: CGRect(x: 1700, y: -350, width: 1000, height: 800),
            doc: nil,
            displayID: 103
        )

        var focusedPair: (UInt32, UInt32)?
        let focusOK = driver.focusOnDisplay(
            DisplayTargetedFocusRequest(selector: "left monitor", target: leftWindow, expectedTopologyRevision: rev, requiredSpaceID: 1),
            displays: displays,
            authority: authority,
            verifyTarget: { leftWindow },
            performFocus: { tgt, disp in focusedPair = (tgt.windowID, disp.id); return true }
        )
        #expect(focusOK.ok && focusOK.verified)
        #expect(focusedPair?.0 == 1101 && focusedPair?.1 == 101)

        // Ambiguous "secondary" with 3 monitors refuses without touching primary!
        focusedPair = nil
        let ambigFocus = driver.focusOnDisplay(
            DisplayTargetedFocusRequest(selector: "secondary", target: leftWindow, expectedTopologyRevision: rev),
            displays: displays,
            authority: authority,
            verifyTarget: { leftWindow },
            performFocus: { tgt, disp in focusedPair = (tgt.windowID, disp.id); return true }
        )
        #expect(!ambigFocus.ok && focusedPair == nil)

        // 3. Display-targeted click on negative-Y right 1.5x monitor using display-local coords
        let clickRight = await driver.clickOnDisplay(
            DisplayTargetedClickRequest(
                selector: "right monitor",
                target: rightWindow,
                coordinate: .displayLocal(CGPoint(x: 400, y: 300)), // -> AX (1512+400, -458+300) = (1912, -158)
                button: "left",
                clickCount: 2,
                modifiers: ["cmd"],
                expectedTopologyRevision: rev,
                requiredSpaceID: 3,
                speed: .quick
            ),
            displaysProvider: { displays },
            authority: authority,
            verifyTarget: { rightWindow }
        )
        #expect(clickRight.ok && clickRight.stepsExecuted == 2)
        #expect(transport.events.contains {
            if case .mouseDownModified("left", let pt, 2, let f, _) = $0 {
                return pt == CGPoint(x: 1912, y: -158) && f == CGEventFlags.maskCommand.rawValue
            }
            return false
        })

        // 4. Cross-display, cross-application drag from 1.0x left monitor (-X) to 1.5x right monitor (-Y)
        transport.clear()
        let crossDrag = await driver.crossDisplayDrag(
            CrossDisplayDragRequest(
                sourceSelector: "left monitor",
                destinationSelector: "right monitor",
                sourceTarget: leftWindow,
                destinationTarget: rightWindow,
                sourceCoordinate: .displayLocal(CGPoint(x: 500, y: 300)), // AX (-1420, 300)
                destinationCoordinate: .displayLocal(CGPoint(x: 600, y: 400)), // AX (2112, -58)
                modifiers: [],
                speed: .quick,
                expectedTopologyRevision: rev,
                allowCrossApplication: true,
                requireVerification: true
            ),
            displaysProvider: { displays },
            authority: authority,
            verifySourceTarget: { leftWindow },
            verifyDestinationTarget: { rightWindow },
            confirm: { _ in true },
            verifyReadback: { .verified("Link dropped from Safari (display 101) to Notes (display 103)") }
        )
        #expect(crossDrag.ok && crossDrag.verified)
        #expect(transport.events.contains { if case .mouseDown("left", CGPoint(x: -1420, y: 300), 1, _) = $0 { true } else { false } })
        #expect(transport.events.contains { if case .mouseUp("left", CGPoint(x: 2112, y: -58), 1, _) = $0 { true } else { false } })

        // 5. Mid-drag display hotplug / topology change aborts and releases held mouse button
        transport.clear()
        var currentDisplays = displays
        var dragSteps = 0
        transport.onPost = { record, _ in
            if case .mouseDragged = record {
                dragSteps += 1
                if dragSteps == 1 {
                    // Disconnect right monitor mid-drag
                    currentDisplays = [self.leftDisplay, self.middleRetina]
                }
            }
        }
        let hotplugDrag = await driver.crossDisplayDrag(
            CrossDisplayDragRequest(
                sourceSelector: "left monitor",
                destinationSelector: "right monitor",
                sourceTarget: leftWindow,
                destinationTarget: rightWindow,
                sourceCoordinate: .displayLocal(CGPoint(x: 500, y: 300)),
                destinationCoordinate: .displayLocal(CGPoint(x: 600, y: 400)),
                modifiers: [],
                speed: .calm,
                expectedTopologyRevision: rev,
                allowCrossApplication: true
            ),
            displaysProvider: { currentDisplays },
            authority: authority,
            verifySourceTarget: { leftWindow },
            verifyDestinationTarget: { rightWindow },
            confirm: { _ in true }
        )
        #expect(!hotplugDrag.ok && hotplugDrag.releasedHeldInputs == 1)
        if case .mouseUp("left", _, _, _) = transport.events.last {} else {
            Issue.record("Expected emergency mouseUp when display topology changes mid-drag")
        }
    }

    // MARK: - Protocol & HMAC Proof Parity for Extended Manipulation Arguments

    @Test func extendedManipulationArgsAreAuthenticatedInActionProofAndTamperingIsRejected() throws {
        let token = "owner-secret-token-32-bytes-long!"
        let sessionID = "sess-p02"
        let cmdID = "cmd-0001"
        let bundle = "com.apple.finder"
        let now = 1_750_000_000.0
        let expires = now + 30.0
        let permitID = "permit123456"

        let key = SymmetricKey(data: Data(token.utf8))
        let expiryStr = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), expires)
        let permitPayload = [permitID, sessionID, cmdID, bundle, "0", expiryStr].joined(separator: "|")
        let permitSig = HMAC<SHA256>.authenticationCode(for: Data(permitPayload.utf8), using: key)
            .map { String(format: "%02x", $0) }.joined()

        let baseWire: [String: Any] = [
            "cmd_id": cmdID,
            "kind": "cross_drag",
            "args": [
                "x": 100, "y": 200, "dx": 900, "dy": 400,
                "app": "Finder", "dest_app": "Notes",
                "modifiers": "alt", "display": "left monitor", "dest_display": "right monitor"
            ],
            "permit": [
                "permit_id": permitID, "session_id": sessionID, "cmd_id": cmdID,
                "target_app": bundle, "frame_seq": 0, "issued_at": now,
                "expires_at": expires, "signature": permitSig
            ]
        ]
        let unsignedAction = try JSONDecoder().decode(
            DesktopAction.self,
            from: JSONSerialization.data(withJSONObject: baseWire)
        )
        let proofHex = HMAC<SHA256>.authenticationCode(
            for: unsignedAction.signedContent(signature: permitSig),
            using: key
        ).map { String(format: "%02x", $0) }.joined()

        var signedWire = baseWire
        signedWire["action_proof"] = proofHex
        let signedAction = try JSONDecoder().decode(
            DesktopAction.self,
            from: JSONSerialization.data(withJSONObject: signedWire)
        )
        var guard1 = LocalPermitGuard()
        let authorized1 = guard1.authorize(signedAction, ownerToken: token, sessionID: sessionID, bundleID: bundle, now: now)
        #expect(authorized1)

        // Tampering with dest_app or modifiers MUST fail authorization
        var tamperedArgs = baseWire["args"] as! [String: Any]
        tamperedArgs["dest_app"] = "Terminal"
        var tamperedWire = signedWire
        tamperedWire["args"] = tamperedArgs
        let tamperedAction = try JSONDecoder().decode(
            DesktopAction.self,
            from: JSONSerialization.data(withJSONObject: tamperedWire)
        )
        var guard2 = LocalPermitGuard()
        let authorized2 = guard2.authorize(tamperedAction, ownerToken: token, sessionID: sessionID, bundleID: bundle, now: now)
        #expect(!authorized2)
    }
}
