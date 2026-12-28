import AppKit
import ApplicationServices

/// Bounded, English Mail column layout. No store access, message bodies,
/// keystrokes, coordinates or commands derived from message content.
@MainActor
struct MailAccessibility {
    typealias Workflow = MailWorkflow<AXUIElement>
    let root, window: AXUIElement
    let pid: pid_t
    let containers: [AXUIElement]
    let selection: () -> SelectionReading<AXUIElement>
    let name: (AXUIElement) -> String?
    let native: (AXUIElement) -> Bool
    let controls: () -> [AXUIElement]?

    private func menu(_ title: String) -> AXUIElement? {
        guard let bar = root.element(kAXMenuBarAttribute),
              let heading = AXPresentationControls.child(bar, role: kAXMenuBarItemRole, title: title)
        else { return nil }
        return AXPresentationControls.child(heading, role: kAXMenuRole)
    }

    private func menuItem(_ section: String, _ title: String) -> AXUIElement? {
        guard let menu = menu(section),
              let item = AXPresentationControls.child(menu, role: kAXMenuItemRole, title: title),
              item.bool(kAXEnabledAttribute) == true, !item.sensitive, item.supports(kAXPressAction),
              item.element(kAXParentAttribute) == menu else { return nil }
        var owner: pid_t = 0
        guard AXUIElementGetPid(item, &owner) == .success, owner == pid else { return nil }
        return item
    }

    private func conversationsOff() -> Bool {
        guard let item = menuItem("View", "Organize by Conversation") else { return false }
        var mark: CFTypeRef?
        switch AXUIElementCopyAttributeValue(item, kAXMenuItemMarkCharAttribute as CFString, &mark) {
        case .success: return (mark as? String) == ""
        case .noValue: return true
        default: return false
        }
    }

    private func undoLabel() -> String? {
        guard let entries = menu("Edit")?.read(kAXChildrenAttribute) as? [AXUIElement],
              entries.count <= 128, let undo = entries.first,
              undo.string(kAXRoleAttribute) == kAXMenuItemRole else { return nil }
        let title = undo.string(kAXTitleAttribute)
        guard title == "Undo" || title.hasPrefix("Undo ") else { return nil }
        // Never carry another edit's title (which can include private text).
        if MailRequest.archiveUndoCount(title) != nil {
            return undo.bool(kAXEnabledAttribute) == true ? title : nil
        }
        return title.contains("Archive") ? nil : "other"
    }

    private func rows(_ container: AXUIElement) -> [AXUIElement]? {
        guard let count = container.read(kAXRowCountAttribute) as? NSNumber,
              (0...128).contains(count.intValue),
              let rows = container.read(kAXRowsAttribute) as? [AXUIElement],
              count.intValue == rows.count, Set(rows).count == rows.count else { return nil }
        return rows
    }

    private func date(_ cell: AXUIElement) -> Date? {
        if let date = cell.read(kAXValueAttribute) as? Date { return date }
        let text = cell.string(kAXValueAttribute)
        if let date = ISO8601DateFormatter().date(from: text) { return date }
        // Never infer the year, time, or order from relative display strings.
        for style in [DateFormatter.Style.full, .long, .medium, .short] {
            let formatter = DateFormatter()
            formatter.dateStyle = style
            formatter.timeStyle = .short
            if let date = formatter.date(from: text), formatter.string(from: date) == text { return date }
        }
        return nil
    }

    private func messages(_ list: AXUIElement, selectedOnly: Set<AXUIElement>?,
                          dates: Bool, budget: AXReadBudget) -> [Workflow.Message]? {
        guard let rows = rows(list),
              let columns = list.read(kAXColumnsAttribute) as? [AXUIElement], columns.count <= 32 else { return nil }
        guard columns.enumerated().allSatisfy({ index, column in
            (column.read(kAXIndexAttribute) as? NSNumber)?.intValue == index
        }) else { return nil }
        func column(_ title: String) -> Int? {
            let matches = columns.indices.filter {
                (columns[$0].element(kAXHeaderAttribute) ?? columns[$0]).rawLabel == title
            }
            return matches.count == 1 ? matches.first : nil
        }
        guard let subject = column("Subject") else { return nil }
        let sender = column("From"), received = dates ? column("Date Received") : nil
        var messages: [Workflow.Message] = []
        for row in rows where selectedOnly?.contains(row) ?? true {
            guard budget.available, row.element(kAXParentAttribute) == list, !row.sensitive,
                  row.string(kAXRoleAttribute) == kAXRowRole,
                  let cells = row.read(kAXChildrenAttribute) as? [AXUIElement],
                  cells.count == columns.count else { return nil }
            func value(_ index: Int) -> AXUIElement? {
                let cell = cells[index]
                guard cell.string(kAXRoleAttribute) == kAXCellRole, !cell.sensitive,
                      cell.element(kAXParentAttribute) == row else { return nil }
                if cell.read(kAXValueAttribute) != nil { return cell }
                guard let parts = cell.read(kAXChildrenAttribute) as? [AXUIElement], parts.count == 1,
                      parts[0].string(kAXRoleAttribute) == kAXStaticTextRole, !parts[0].sensitive else { return nil }
                return parts[0]
            }
            guard let text = value(subject)?.read(kAXValueAttribute) as? String, !text.isEmpty else { return nil }
            var header = text
            if let sender {
                guard let from = value(sender)?.read(kAXValueAttribute) as? String else { return nil }
                header += "\n" + from
            }
            messages.append(.init(row: row, header: header, received: received.flatMap(value).flatMap(date)))
        }
        return messages
    }

    func snapshot(_ request: MailRequest, searchScope: Workflow.Scope?) -> Workflow.Snapshot? {
        let budget = AXReadBudget(deadline: .now + .milliseconds(700))
        let sidebarMatches = containers.filter {
            $0.string(kAXRoleAttribute) == kAXOutlineRole && native($0) &&
                ($0.rawLabel == "Mailboxes" || QuietRowSelection.container(bundle: "com.apple.mail", label: $0.rawLabel,
                                            identifier: $0.string(kAXIdentifierAttribute)) == .sidebar)
        }
        let lists = containers.filter {
            [kAXTableRole, kAXOutlineRole].contains($0.string(kAXRoleAttribute)) && native($0) &&
                ["Messages", "Message List"].contains($0.rawLabel)
        }
        guard sidebarMatches.count == 1, let sidebar = sidebarMatches.first, lists.count == 1, let list = lists.first,
              let sidebarRows = rows(sidebar), let selected = sidebar.read(kAXSelectedRowsAttribute) as? [AXUIElement],
              selected.count == 1, let row = selected.first, sidebarRows.contains(row),
              let parent = row.element(kAXDisclosedByRowAttribute), sidebarRows.contains(parent),
              let account = name(parent), let mailbox = name(row),
              account != "All Inboxes", account != "Favorites",
              sidebarRows.filter({ name($0) == account && $0.read(kAXDisclosureLevelAttribute) as? Int == 0 }) == [parent],
              budget.available else { return nil }
        func uniqueRow(_ label: String, under group: AXUIElement) -> AXUIElement? {
            let matches = sidebarRows.filter {
                $0.element(kAXDisclosedByRowAttribute) == group && name($0) == label
            }
            return matches.count == 1 ? matches.first : nil
        }
        guard uniqueRow(mailbox, under: parent) == row else { return nil }
        var target: AXUIElement?, undo: String?
        var categorySelected = false
        var favorites: [AXUIElement]?, favorite: AXUIElement?
        var contents: [Workflow.Message] = []
        switch request.operation {
        case .smart:
            let groups = sidebarRows.filter { name($0) == "Smart Mailboxes" }
            guard groups.count == 1, let group = groups.first, sidebar.accepts(kAXSelectedRowsAttribute),
                  let destination = uniqueRow(request.query, under: group) else { return nil }
            target = destination
        case .favorite:
            let groups = sidebarRows.filter { name($0) == "Favorites" }
            guard account == "Smart Mailboxes", groups.count == 1, let group = groups.first,
                  group.bool(kAXDisclosingAttribute) == true else { return nil }
            let children = sidebarRows.filter { $0.element(kAXDisclosedByRowAttribute) == group }
            guard children.allSatisfy({ name($0) != nil }) else { return nil }
            let matching = children.filter { name($0) == mailbox }
            guard matching.count <= 1 else { return nil }
            favorites = children
            favorite = matching.first
            target = menuItem("Mailbox", "Add to Favorites")
        case .category:
            let titles = ["Primary", "Transactions", "Updates", "Promotions", "All Mail"]
            guard titles.contains(request.query), let nodes = controls() else { return nil }
            let matches = nodes.filter {
                $0.string(kAXRoleAttribute) == kAXRadioButtonRole && $0.rawLabel == request.query && native($0)
            }
            guard matches.count == 1, let button = matches.first, let state = button.binaryState,
                  button.bool(kAXEnabledAttribute) == true, button.supports(kAXPressAction),
                  let group = button.element(kAXParentAttribute), group.string(kAXRoleAttribute) == kAXRadioGroupRole,
                  let buttons = group.read(kAXChildrenAttribute) as? [AXUIElement],
                  Set(titles.prefix(4)).isSubset(of: Set(buttons.map(\.rawLabel))) else { return nil }
            target = button
            categorySelected = state == 1
        default:
            guard request.accepts(account: account, mailbox: mailbox), account != "Smart Mailboxes" else {
                return nil
            }
            if let searchScope {
                guard searchScope == Workflow.Scope(account: account, mailbox: mailbox, window: window,
                    sidebar: sidebar, mailboxRow: row, list: list) else { return nil }
            }
            if request.live {
                var accounts: [String] = []
                var pairs: [(String, String)] = []
                for item in sidebarRows {
                    guard budget.available, let label = name(item),
                          let level = item.read(kAXDisclosureLevelAttribute) as? Int else { return nil }
                    if level == 0 {
                        accounts.append(label)
                    } else {
                        guard let owner = item.element(kAXDisclosedByRowAttribute), sidebarRows.contains(owner),
                              let group = name(owner) else { return nil }
                        pairs.append((group, label))
                    }
                }
                guard request.resolves(account: account, mailbox: mailbox, accounts: accounts, pairs: pairs)
                else { return nil }
            }
            var selectedOnly: Set<AXUIElement>?
            if request.operation == .read {
                guard let selected = list.read(kAXSelectedRowsAttribute) as? [AXUIElement],
                      (1...SelectionReading<AXUIElement>.limit).contains(selected.count) else { return nil }
                selectedOnly = Set(selected)
            }
            let archive = request.operation == .prepare || request.operation == .archive
            guard let rows = messages(list, selectedOnly: selectedOnly, dates: archive, budget: budget) else { return nil }
            contents = rows
            if archive {
                guard !["Archive", "Trash", "Junk", "Drafts", "Outbox"].contains(mailbox),
                      conversationsOff() else { return nil }
                if request.operation == .prepare {
                    guard list.accepts(kAXSelectedRowsAttribute) else { return nil }
                } else {
                    undo = undoLabel()
                    target = menuItem("Message", "Archive")
                    // A menu command acts on the focused list. After it runs
                    // Mail may disable Archive or move focus to the viewer.
                    if root.element(kAXFocusedUIElementAttribute) != list { target = nil }
                }
            }
        }
        guard budget.available else { return nil }
        let reading = selection()
        guard budget.available else { return nil }
        if request.operation == .read {
            guard let binding = reading.bindings.first(where: { $0.container == list }),
                  Set(binding.items.map(\.handle)) == Set(contents.map(\.row)) else { return nil }
        }
        // Switching views doesn't need to read any subject or sender.
        if [.category, .smart, .favorite].contains(request.operation) {
            contents = reading.bindings.first { $0.container == list }?.items.map {
                .init(row: $0.handle, header: $0.name, received: nil)
            } ?? []
        }
        return .init(account: account, mailbox: mailbox, window: window, sidebar: sidebar, mailboxRow: row, list: list,
                     messages: contents, selection: reading, target: target, categorySelected: categorySelected,
                     favoriteRows: favorites, favorite: favorite, undo: undo)
    }

    func makeHold(
        _ input: Workflow.Write, menuScope: AXUIElement?,
        takeStale: @escaping () -> Bool,
        contains: @escaping (AXUIElement, AXUIElement) -> Bool
    ) -> () -> DesktopResult? {
        let targets: [(element: AXUIElement, isList: Bool)]
        switch input {
        case .select(let list, _): targets = [(list, true)]
        case .press(let command):
            // A closed menu item has no usable hit point. Check its list as well.
            targets = (menuScope.map { [($0, true)] } ?? []) + [(command, false)]
        }
        let observed = targets.map { element, isList in
            (element: element, role: element.string(kAXRoleAttribute),
             frame: DesktopActionExecutor.recordedFrame(element), isList: isList)
        }
        return {
            for target in observed {
                if target.isList {
                    guard target.frame.count == 4, target.frame.allSatisfy(\.isFinite),
                          target.frame[2] > 0, target.frame[3] > 0 else {
                        return .refused("Mail list position is unavailable.", refresh: true)
                    }
                }
                let stale = takeStale()
                let current = AXTreeCrawler.frameAttribute(target.element)
                let frame = current ?? .zero
                let moved = ReferenceCovering.boundsChanged(observed: target.frame, current: current)
                let needsHit = !stale && ReferenceCovering.needsMidpoint(
                    drive: true, kind: "mail", role: target.role, frame: frame,
                    windowFrame: nil, boundsChanged: moved
                )
                let covered = needsHit && !hits(target.element, at: CGPoint(x: frame.midX, y: frame.midY),
                                               isList: target.isList, contains: contains)
                if let refusal = ReferenceCovering.hold(
                    stale: stale, drive: true, kind: "mail", role: target.role, frame: frame,
                    windowFrame: nil, boundsChanged: moved, midpointCovered: covered
                ) { return refusal }
            }
            return nil
        }
    }

    private func hits(_ target: AXUIElement, at point: CGPoint, isList: Bool,
                      contains: (AXUIElement, AXUIElement) -> Bool) -> Bool {
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y),
                                               &found) == .success, let found else { return false }
        if found == target { return true }
        // The hit on a list is often a cell. Only follow ancestry in the pinned Mail process.
        var owner: pid_t = 0
        return isList && AXUIElementGetPid(found, &owner) == .success && owner == pid && contains(target, found)
    }

    func liveMailbox(_ row: AXUIElement, focusedList: AXUIElement?) -> (account: String, mailbox: String)? {
        // Read the row's own label only. AXScreenReading.name can also search descendants.
        func label(_ element: AXUIElement) -> String? {
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &value)
            if status == .success, let title = value as? String, !title.isEmpty { return title }
            guard status == .attributeUnsupported || status == .noValue ||
                    (status == .success && value as? String == ""),
                  let description = element.read(kAXDescriptionAttribute) as? String,
                  !description.isEmpty else { return nil }
            return description
        }
        guard AXUIElementSetMessagingTimeout(row, 0.04) == .success,
              let parent = row.element(kAXDisclosedByRowAttribute),
              AXUIElementSetMessagingTimeout(parent, 0.04) == .success,
              let account = label(parent), let mailbox = label(row),
              AXUIElementSetMessagingTimeout(root, 0.04) == .success,
              root.element(kAXFocusedWindowAttribute) == window else { return nil }
        if let focusedList, root.element(kAXFocusedUIElementAttribute) != focusedList { return nil }
        return (account, mailbox)
    }

    func readSelectedRows(_ container: AXUIElement) -> [AXUIElement]? {
        guard AXUIElementSetMessagingTimeout(container, 0.04) == .success else { return nil }
        return container.read(kAXSelectedRowsAttribute) as? [AXUIElement]
    }

    func write(_ input: Workflow.Write) -> GeneralAction.Delivery {
        switch input {
        case .select(let container, let rows):
            return AXUIElementSetAttributeValue(container, kAXSelectedRowsAttribute as CFString,
                                                 rows as CFArray) == .success ? .delivered : .unknown
        case .press(let command): return command.pressOnce()
        }
    }
}
