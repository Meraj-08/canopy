import AppKit
import ApplicationServices

@MainActor
struct EverydayAccessibility {
    let root, window: AXUIElement
    let scanWindow: (AXUIElement) -> [AXUIElement]?
    let name: (AXUIElement) -> String?
    let nativeInWindow: (AXUIElement, AXUIElement) -> Bool

    private func controls() -> [AXUIElement]? { scanWindow(window) }
    private func native(_ node: AXUIElement) -> Bool { nativeInWindow(node, window) }

    struct Step {
        let control: AXUIElement
        let title: String
        let detail: String
        let text: String?
        let current: () -> Bool
        let write: (() -> Bool) -> GeneralAction.Delivery
        let verified: () -> Bool
        var transfer: FinderTransfer? = nil
        var selection: NoteSelectionGuard<AXUIElement>? = nil
        var textEditSelection: TextEditSelection? = nil
        var replacement: String? = nil
    }

    private struct List {
        let node: AXUIElement
        let rows, selected: [AXUIElement]
        var links: [AXUIElement] = []
        init?(_ node: AXUIElement) {
            guard let count = node.read(kAXRowCountAttribute) as? NSNumber,
                  (0...256).contains(count.intValue),
                  let rows = node.read(kAXRowsAttribute) as? [AXUIElement], count.intValue == rows.count,
                  Set(rows).count == rows.count,
                  let selected = node.read(kAXSelectedRowsAttribute) as? [AXUIElement],
                  selected.allSatisfy(rows.contains) else { return nil }
            self.node = node
            self.rows = rows
            self.selected = selected
        }

        func select(_ row: AXUIElement) -> Bool {
            AXUIElementSetAttributeValue(node, kAXSelectedRowsAttribute as CFString, [row] as CFArray) == .success
        }
    }

    private func lists(_ nodes: [AXUIElement]) -> [List] {
        nodes.filter { [kAXTableRole, kAXOutlineRole].contains($0.string(kAXRoleAttribute)) && native($0) }
            .compactMap(List.init)
    }

    private func finder() -> (FinderView, List)? {
        guard let folder = finderFolder(window), let nodes = controls() else { return nil }
        let tables = lists(nodes).filter { list in
            QuietRowSelection.container(bundle: "com.apple.finder", label: list.node.rawLabel,
                identifier: list.node.string(kAXIdentifierAttribute)) == .listView
        }
        guard tables.count == 1, var list = tables.first else { return nil }
        var view = FinderView(folder: folder, rows: [])
        for row in list.rows {
            guard native(row), !row.sensitive else { return nil }
            let cells = row.read(kAXChildrenAttribute) as? [AXUIElement] ?? []
            let nodes = [row] + cells + cells.flatMap { $0.read(kAXChildrenAttribute) as? [AXUIElement] ?? [] }
            let links = nodes.compactMap { node in (node.read(kAXURLAttribute) as? URL).map { (node, $0) } }
            guard Set(links.map { $0.1 }).count == 1, let (link, raw) = links.first, raw.isFileURL,
                  let url = (raw as NSURL).filePathURL, ["", "localhost"].contains(url.host ?? "") else { return nil }
            list.links.append(link)
            view.rows.append(url)
            if list.selected.contains(row) { view.selected.append(url) }
        }
        return (view, list)
    }

    func finderStep(_ intent: EverydayIntent) throws -> Step {
        guard let (view, list) = finder(), list.selected.count <= 1 else {
            throw EverydayFailure("Show one Finder list with readable file names.")
        }
        switch intent {
        case .move, .copy, .moveOther, .copyOther:
            guard let windows = otherWindows(source: view.folder) else {
                throw EverydayFailure("Check the open Finder windows.")
            }
            if let destination = try Window.choose(intent, from: windows) {
                return try transferStep(intent, view, list, destination)
            }
        default: break
        }
        let plan = try FinderPlan(intent, view)
        let index = view.rows.firstIndex(of: plan.source)
        let destinationRow: AXUIElement?
        switch intent {
        case .move, .copy:
            guard let parent = plan.destination?.deletingLastPathComponent(),
                  let position = view.rows.firstIndex(where: { $0.path == parent.path }),
                  list.rows[position].bool(kAXDisclosingAttribute) == true else {
                throw EverydayFailure("Expand the destination folder in Finder first.")
            }
            destinationRow = list.rows[position]
        default: destinationRow = nil
        }
        if case .select = intent {
            guard index != nil, list.node.accepts(kAXSelectedRowsAttribute), view.selected != [plan.source] else {
                throw EverydayFailure("Check the current Finder selection.")
            }
        }
        return Step(control: index.map { list.rows[$0] } ?? list.node, title: plan.title,
                    detail: "Check the file and folder names.", text: nil, current: {
            guard let (fresh, now) = finder() else { return false }
            return now.node == list.node && now.rows == list.rows && plan.current(fresh) &&
                (destinationRow == nil || destinationRow?.bool(kAXDisclosingAttribute) == true)
        }, write: { authorize in
            do {
                try plan.apply(select: { _ in
                    guard let index, list.select(list.rows[index]) else { throw FinderPlanError.selection }
                }, trash: { url in
                    var result: NSURL?
                    try FileManager.default.trashItem(at: url, resultingItemURL: &result)
                    guard let result else { throw FinderPlanError.trash }
                    return result as URL
                }, authorize: authorize)
                return .delivered
            } catch { return .unknown }
        }, verified: {
            guard let (fresh, now) = finder(), now.node == list.node else { return false }
            return plan.proves(fresh)
        })
    }

    private func transferStep(_ intent: EverydayIntent, _ view: FinderView, _ list: List,
                              _ destination: Window) throws -> Step {
        let missing = EverydayFailure("Show both folders in Finder list view.")
        guard let scope = FinderDestinationScope.read(destination.id, root: root) else { throw missing }
        try FinderPlan.checkWindowFolder(destination.folder)
        let adapter = EverydayAccessibility(root: root, window: destination.id, scanWindow: { node in
            guard node == destination.id, FinderDestinationScope.read(node, root: root) == scope,
                  finderFolder(node) == destination.folder, let nodes = scanWindow(node),
                  !nodes.contains(where: { $0.sensitive || $0.string(kAXRoleAttribute) == kAXSheetRole }) else { return nil }
            return nodes
        }, name: name, nativeInWindow: nativeInWindow)
        guard let (other, table) = adapter.finder(), other.folder == destination.folder,
              let frame = AXTreeCrawler.frameAttribute(table.node), !frame.isEmpty else { throw missing }
        let plan = try FinderPlan(intent, view, other: other)
        guard let index = view.rows.firstIndex(of: plan.source) else { throw missing }
        guard list.selected == [list.rows[index]] else { throw EverydayFailure("Select the file in Finder first.") }
        let approved = FinderLiveRead(frontmost: scope.scope.pid, focused: window, source: view.folder,
                                      destination: other.folder, selected: list.selected, item: plan.source)
        func matches() -> Bool {
            scope.unchanged(destination.id) &&
                destination.matches(intent, live: otherWindows(source: view.folder, destination: destination.id))
        }
        let transfer = FinderTransfer(plan: plan, windowsMatch: {
            approved.matches {
                finalFinderRead(destination: destination, scope: scope, list: list.node, link: list.links[index])
            }
        }, visible: {
            var hit: AXUIElement?
            guard matches(), FinderDestinationScope.read(destination.id, root: root) == scope,
                  AXTreeCrawler.frameAttribute(table.node) == frame,
                  AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(frame.midX),
                    Float(frame.midY), &hit) == .success, let hit else { return false }
            let owner = hit == window || hit == destination.id ? hit : hit.element(kAXWindowAttribute)
            return scope.allowsCover(owner, source: window, destination: destination.id)
        })
        return Step(control: list.rows[index], title: plan.title, detail: "Check both paths.", text: nil,
            current: {
                guard matches(), let (fresh, now) = finder(), now.node == list.node, now.rows == list.rows,
                      let (next, target) = adapter.finder(), target.node == table.node,
                      target.rows == table.rows else { return false }
                return plan.current(fresh, other: next)
            }, write: { authorize in
                do { try plan.writeTransfer(authorize: authorize); return .delivered }
                catch { return .unknown }
            }, verified: {
                guard let (fresh, now) = finder(), now.node == list.node,
                      let (next, target) = adapter.finder(), target.node == table.node, matches() else { return false }
                return plan.proves(fresh, other: next)
            }, transfer: transfer)
    }

    private enum FinderPlanError: Error { case selection, trash }

    private struct Note {
        let state: NoteState
        let folderRow, list: AXUIElement
        let selected, editor: AXUIElement?
        let boxes: [String: AXUIElement]
        let rows: [AXUIElement]
    }

    func formatMenu() -> AXUIElement? {
        guard let bar = root.element(kAXMenuBarAttribute),
              let heading = AXPresentationControls.child(bar, role: kAXMenuBarItemRole, title: "Format"),
              let menu = AXPresentationControls.child(heading, role: kAXMenuRole) else { return nil }
        return menu
    }

    func format(_ intent: EverydayIntent) -> AXUIElement? {
        guard let menu = formatMenu() else { return nil }
        let item: AXUIElement?
        switch intent {
        case .heading: item = AXPresentationControls.child(menu, role: kAXMenuItemRole, title: "Heading")
        case .checklist: item = AXPresentationControls.child(menu, role: kAXMenuItemRole, title: "Checklist")
        case .bold, .style:
            let title: String
            if case .style(let style) = intent { title = style.command } else { title = "Bold" }
            guard let font = AXPresentationControls.child(menu, role: kAXMenuItemRole, title: "Font"),
                  let submenu = AXPresentationControls.child(font, role: kAXMenuRole) else { return nil }
            item = AXPresentationControls.child(submenu, role: kAXMenuItemRole, title: title)
        default: return nil
        }
        guard let item, item.bool(kAXEnabledAttribute) == true, !item.sensitive, item.supports(kAXPressAction)
        else { return nil }
        return item
    }

    private func fonts(_ editor: AXUIElement, _ range: NSRange, _ text: String) -> [NoteState.Font]? {
        var selected = CFRange(location: range.location, length: range.length)
        var result: CFTypeRef?
        guard range.length > 0, range.length <= 4096, let r = Range(range, in: text),
              let ax = AXValueCreate(.cfRange, &selected),
              AXUIElementCopyParameterizedAttributeValue(editor, kAXAttributedStringForRangeParameterizedAttribute as CFString,
                                                        ax, &result) == .success,
              let value = result as? NSAttributedString, value.string.utf8.elementsEqual(text[r].utf8) else { return nil }
        var fonts: [NoteState.Font] = []
        var index = 0
        while index < value.length {
            var run = NSRange()
            guard let font = value.attribute(NSAttributedString.Key("AXFont"), at: index,
                                             effectiveRange: &run) as? [String: Any],
                  let name = font["AXFontName"] as? String, let size = font["AXFontSize"] as? NSNumber,
                  NSMaxRange(run) > index else { return nil }
            fonts.append(.init(name: name, size: size.doubleValue))
            index = NSMaxRange(run)
        }
        return fonts
    }

    private func note(_ intent: EverydayIntent) -> Note? {
        guard let nodes = controls() else { return nil }
        let tables = lists(nodes)
        let sidebar = tables.filter {
            QuietRowSelection.container(bundle: "com.apple.Notes", label: $0.node.rawLabel,
                identifier: $0.node.string(kAXIdentifierAttribute)) == .sidebar
        }
        guard tables.count == 2, sidebar.count == 1, let folders = sidebar.first,
              folders.selected.count == 1, let folder = folders.selected.first, let label = name(folder),
              folders.rows.filter({ name($0) == label }).count == 1,
              let list = tables.first(where: { $0.node != folders.node }),
              list.rows.allSatisfy(native) else { return nil }
        let titles = list.rows.compactMap(name)
        guard titles.count == list.rows.count else { return nil }
        var relevant = [folder] + list.selected
        if case .open(let title) = intent {
            relevant += list.rows.indices.filter { titles[$0] == title }.map { list.rows[$0] }
        }
        guard let status = NoteIndicators.read(nodes: nodes, rows: relevant, window: window,
            parent: { $0.element(kAXParentAttribute) }, metadata: {
                [$0.rawLabel, $0.string(kAXDescriptionAttribute), $0.string(kAXHelpAttribute),
                 $0.string(kAXIdentifierAttribute), $0.string(kAXValueAttribute)].joined(separator: " ")
            }), !status.locked,
            !nodes.contains(where: { $0.rawLabel == "Unlock Note" || $0.sensitive }) else { return nil }
        if intent == .newNote, list.rows.isEmpty, list.selected.isEmpty {
            let state = NoteState(folder: label, titles: [], selected: "", text: "", range: NSRange(),
                                  items: [:], shared: status.shared)
            return Note(state: state, folderRow: folder, list: list.node, selected: nil, editor: nil, boxes: [:], rows: [])
        }
        guard list.selected.count == 1, let row = list.selected.first,
              let index = list.rows.firstIndex(of: row) else { return nil }
        let editors = nodes.filter { $0.string(kAXRoleAttribute) == kAXTextAreaRole && native($0) }
        guard editors.count == 1, let editor = editors.first, let text = editor.editorText,
              let range = editor.selectedRange else { return nil }
        var state = NoteState(folder: label, titles: titles, selected: titles[index], text: text, range: range,
                              items: [:], shared: status.shared)
        if text.isEmpty && ["New Note", "नया नोट"].contains(state.selected) {
            state.selected = ""
            state.titles[index] = ""
        }
        var boxes: [String: AXUIElement] = [:]
        for box in nodes where box.string(kAXRoleAttribute) == kAXCheckBoxRole && native(box) {
            var ancestor = box.element(kAXParentAttribute)
            for _ in 0..<12 where ancestor != nil && ancestor != editor { ancestor = ancestor?.element(kAXParentAttribute) }
            guard ancestor == editor else { continue }
            let key = box.rawLabel
            guard !key.isEmpty, boxes[key] == nil, let value = box.binaryState else { return nil }
            boxes[key] = box
            state.items[key] = value == 1
        }
        if intent == .heading || intent == .bold {
            guard let command = format(intent), let current = fonts(editor, range, text) else { return nil }
            state.fonts = current
            if !command.string(kAXMenuItemMarkCharAttribute).isEmpty { state.style = intent }
        }
        return Note(state: state, folderRow: folder, list: list.node, selected: row,
                    editor: editor, boxes: boxes, rows: list.rows)
    }

    /// A heading replacement can collapse the selection. Read the same note
    /// after dispatch without requiring the original formatted range to survive.
    func headingObservation(field: AXUIElement, beforeWrite: Bool) -> NotesHeadingEdit<AXUIElement>.Observation? {
        guard let current = note(beforeWrite ? .heading : .insert("")),
              let row = current.selected, current.editor == field,
              root.element(kAXFocusedWindowAttribute) == window,
              root.element(kAXFocusedUIElementAttribute) == field else { return nil }
        if beforeWrite {
            let state = current.state
            guard let range = AXPresentationPolicy.editorRange(state.range, in: state.text),
                  TextEditSelection(range: state.range, text: String(state.text[range]),
                                    replacementField: state.text).current(field)
            else { return nil }
        }
        guard let selected = current.list.read(kAXSelectedRowsAttribute) as? [AXUIElement],
              selected == [row] else { return nil }
        return .init(folder: current.folderRow, list: current.list, row: row, editor: field, state: current.state)
    }

    func notesStep(_ intent: EverydayIntent) throws -> Step {
        let missing = EverydayFailure("Choose one unlocked note and check the selection.")
        guard let before = note(intent), before.state.allows(intent) else { throw missing }
        let state = before.state
        let editor = before.editor
        let target: AXUIElement
        var preview: String?
        var formatting: AXUIElement?
        let title: String
        let write: (() -> Bool) -> GeneralAction.Delivery
        func focused() -> Bool { root.element(kAXFocusedUIElementAttribute) == editor }
        switch intent {
        case .newNote:
            guard let buttons = controls()?.filter({ $0.string(kAXRoleAttribute) == kAXButtonRole &&
                $0.rawLabel == "New Note" && native($0) }), buttons.count == 1, let button = buttons.first else { throw missing }
            target = button
            title = "Create a note in “\(state.folder)”?"
            write = { _ in button.pressOnce() }
        case .open(let name):
            guard let i = state.titles.firstIndex(of: name), before.list.accepts(kAXSelectedRowsAttribute) else { throw missing }
            target = before.rows[i]
            title = "Open “\(name)”?"
            write = { _ in
                AXUIElementSetAttributeValue(before.list, kAXSelectedRowsAttribute as CFString,
                                             [target] as CFArray) == .success ? .delivered : .unknown
            }
        case .append(let value), .insert(let value):
            guard let editor, focused(), editor.accepts(kAXSelectedTextAttribute), !ActionRisk.disguised(value) else { throw missing }
            target = editor
            preview = value
            let append = intent == .append(value)
            let noteName = state.selected.isEmpty ? "the blank note" : ActionConfirmation.quoted(state.selected, limit: .max)
            title = (append ? "Append to " : "Insert at the cursor in ") + noteName + "?"
            write = { authorize in
                let end = NSRange(location: state.text.utf16.count, length: 0)
                if append && state.range != end {
                    var range = CFRange(location: end.location, length: 0)
                    guard let ax = AXValueCreate(.cfRange, &range),
                          AXUIElementSetAttributeValue(editor, kAXSelectedTextRangeAttribute as CFString, ax) == .success,
                          let fresh = note(intent), fresh.editor == editor, fresh.selected == before.selected,
                          fresh.folderRow == before.folderRow, fresh.state.shared == state.shared,
                          fresh.state.text.utf8.elementsEqual(state.text.utf8), fresh.state.range == end,
                          focused(), authorize() else { return .unknown }
                }
                return AXUIElementSetAttributeValue(editor, kAXSelectedTextAttribute as CFString,
                                                    value as CFString) == .success ? .delivered : .unknown
            }
        case .tick(let name):
            guard let box = before.boxes[name] else { throw missing }
            target = box
            title = "Tick “\(name)” in “\(state.selected)”?"
            write = { _ in box.pressOnce() }
        case .bold, .heading, .checklist:
            guard let editor, focused(), let command = format(intent), let r = Range(state.range, in: state.text) else { throw missing }
            target = editor
            formatting = command
            preview = String(state.text[r])
            title = "Apply \(command.rawLabel) in “\(state.selected)”?"
            write = { _ in command.pressOnce() }
        default: throw missing
        }
        let detail = (state.shared ? "Shared note or folder. " : "Others may see changes. ") + "Folder “\(state.folder)”"
        var step = Step(control: target, title: title, detail: detail, text: preview, current: {
            guard let fresh = note(intent), fresh.folderRow == before.folderRow, fresh.list == before.list,
                  fresh.rows == before.rows, fresh.selected == before.selected, fresh.editor == editor,
                  fresh.state == state, fresh.boxes == before.boxes, native(target),
                  target.bool(kAXEnabledAttribute) != false else { return false }
            if let formatting, format(intent) != formatting { return false }
            if intent == .newNote { return target.rawLabel == "New Note" && target.supports(kAXPressAction) }
            return target != editor || focused()
        }, write: write, verified: {
            guard let after = note(intent), after.folderRow == before.folderRow, after.list == before.list,
                  state.proves(intent, after.state) else { return false }
            if intent == .newNote { return after.selected != before.selected && root.element(kAXFocusedUIElementAttribute) == after.editor }
            if case .open = intent { return after.selected == target }
            return after.selected == before.selected && after.editor == editor
        })
        if let editor, let row = before.selected {
            let list = before.list
            step.selection = NoteSelectionGuard(approved: .init(editor: editor, row: row, range: state.range),
                end: NSRange(location: state.text.utf16.count, length: 0), read: {
                    // No cached values or tree traversal between the cover hold and commit.
                    guard AXUIElementSetMessagingTimeout(root, 0.04) == .success,
                          AXUIElementSetMessagingTimeout(list, 0.04) == .success,
                          AXUIElementSetMessagingTimeout(editor, 0.04) == .success,
                          let focus = root.element(kAXFocusedUIElementAttribute),
                          let rows = list.read(kAXSelectedRowsAttribute) as? [AXUIElement], rows.count == 1,
                          let range = editor.selectedRange else { return nil }
                    return .init(editor: focus, row: rows[0], range: range)
                })
        }
        return step
    }
}

extension EverydayAccessibility {
    func run(_ intent: EverydayIntent, action: DesktopAction, authority: LiveExecutionAuthority,
             pace: CursorSpeedPreset, sleep: (Duration) async throws -> Void,
             confirm: (Step) -> ((String) async -> Bool)?, current: () -> Bool, selectionReady: () -> Bool,
             grounded: () -> Bool, hold: (AXUIElement, String, [Double]) -> DesktopResult?) async -> DesktopResult {
        let step: Step
        do {
            switch intent {
            case .style, .replaceSelection: step = try textEditStep(intent)
            default: step = try intent.finder ? finderStep(intent) : notesStep(intent)
            }
        } catch let failure as EverydayFailure {
            return .refused(failure.message)
        } catch { return .refused("Check access to the selected item.") }
        let role = step.control.string(kAXRoleAttribute)
        let frame = DesktopActionExecutor.recordedFrame(step.control)
        var risk = ActionRisk.ask("Check the exact target before continuing.")
        if !intent.finder {
            let field = RiskControl(role: role, label: step.control.rawLabel,
                                    hints: [step.control.string(kAXDescriptionAttribute), step.control.string(kAXHelpAttribute)],
                                    bundle: intent.bundle, secure: step.control.sensitive)
            switch intent {
            case .replaceSelection:
                guard let text = step.replacement else { return .refused("Check the replacement.") }
                risk = ActionRisk.text(text, into: field, replaces: true).raised(to: risk)
            case .append(let text), .insert(let text):
                risk = ActionRisk.text(text, into: field, replaces: false).raised(to: risk)
            case .newNote, .tick:
                risk = ActionRisk.press(field).raised(to: risk)
            default: break
            }
        }
        let proof: String
        switch intent {
        case .style, .replaceSelection: proof = "TextEdit result verified."
        default: proof = intent.finder ? "Finder result verified." : "Notes result verified."
        }
        func precommit(atEnd: Bool) -> DesktopResult? {
            if let transfer = step.transfer {
                return transfer.precommit { hold(step.control, role, frame) }
            }
            if intent.bundle == "com.apple.TextEdit" {
                return TextEditSelection.precommit(step.textEditSelection, hold: {
                    hold(step.control, role, frame)
                }, read: { $0.current(step.control) })
            }
            return NoteSelectionGuard.precommit(intent, gate: step.selection, atEnd: atEnd) {
                hold(step.control, role, frame)
            }
        }
        let revision = authority.activeRevision
        var matched = false
        let result = await GeneralAction.perform(action, authority: authority, risk: risk, pace: pace, sleep: sleep,
            confirm: confirm(step), selectionReady: selectionReady,
            current: { grounded() && step.current() && current() }, recheck: { risk },
            requireVerification: true, grounded: grounded, precommit: { precommit(atEnd: false) },
            write: {
                step.write {
                    if step.transfer != nil {
                        // GeneralAction already committed after the hold and live read.
                        guard let revision else { return false }
                        return authority.allowsCommittedWrite(revision: revision, commandID: action.id)
                    }
                    return grounded() && precommit(atEnd: true) == nil && authority.commitWrite()
                }
            }, effect: {
                guard step.verified() else { matched = false; return .none }
                if matched { return .verified(proof) }
                matched = true
                return .changed
            }, evidence: proof)
        if let transfer = step.transfer { return transfer.plan.transferResult(result) }
        if case .trash = intent, result.dispatchCertainty == .possiblySent {
            return .failure("Could not verify the move. Check the Trash before continuing.")
        }
        return result
    }
}
