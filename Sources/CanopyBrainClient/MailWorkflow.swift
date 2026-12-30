import Foundation

/// Local-only totals for the verified matching rows in one mailbox.
package struct MailArchiveCounts: Equatable, Sendable {
    package let archived: Int
    package let kept: Int

    init?(archived: Int, kept: Int) {
        guard (1...16).contains(archived), (0...(MailRequest.rowLimit - archived)).contains(kept) else { return nil }
        self.archived = archived
        self.kept = kept
    }
}

package enum MailUpdateAnswer: Sendable {
    case acknowledged, declined, expired, withdrawn
}

/// Reconstructed from the signed fields for every command. Archive also needs
/// the current task's one-use local review and its own approval.
struct MailRequest {
    enum Operation: String { case read, search, prepare, archive, category, smart, favorite }
    let operation: Operation
    let account, mailbox, query: String
    let keep: Int
    let live: Bool
    static let rowLimit = 128

    /// Mail's English Edit titles. Round-trip to reject signs, leading zeros,
    /// non-ASCII digits and extra text before treating this as evidence.
    static func archiveUndoCount(_ title: String?) -> Int? {
        guard let title else { return nil }
        if title == "Undo Archive Message" { return 1 }
        let parts = title.split(separator: " ")
        guard parts.count == 4, let count = Int(parts[2]), count >= 2,
              title == "Undo Archive \(count) Messages" else { return nil }
        return count
    }

    init?(_ action: DesktopAction) {
        let args = action.args
        let live = args.expect == "mail_live"
        guard action.kind == "mail", action.element == nil, !args.hasRepeat, args.review == "required",
              args.keys == nil, args.app == nil, args.position == nil, args.button == nil,
              (args.expect == nil || live), args.x == nil, args.y == nil, args.dx == nil, args.dy == nil, args.ms == nil,
              args.modifiers == nil, args.dest_app == nil, args.display == nil, args.dest_display == nil,
              args.points == nil, args.canvas_op == nil,
              let operation = Operation(rawValue: args.operation ?? ""),
              let account = args.target, let mailbox = args.value, let query = args.text,
              (!live || [.search, .prepare, .archive].contains(operation)),
              [account, mailbox, query].allSatisfy({ (live && $0.isEmpty) || Self.safe($0) }),
              !query.isEmpty || (operation != .search && account.isEmpty && mailbox.isEmpty),
              (operation == .prepare || operation == .archive) == (args.count != nil),
              (0...1000).contains(args.count ?? 0) else { return nil }
        self.live = live
        self.operation = operation
        self.account = account
        self.mailbox = mailbox
        self.query = query
        self.keep = args.count ?? 0
    }

    func accepts(account active: String, mailbox selected: String) -> Bool {
        guard live else { return account == active && mailbox == selected }
        return Self.safe(active) && Self.safe(selected) &&
            (account.isEmpty || Self.key(account) == Self.key(active)) &&
            (mailbox.isEmpty || Self.key(mailbox) == Self.key(selected))
    }

    private static func key(_ name: String) -> String {
        name.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    // An explicit mailbox without an account must be unique across the sidebar.
    // When both are omitted the active pair supplies both names.
    func resolves(account active: String, mailbox selected: String, accounts: [String],
                  pairs: [(String, String)]) -> Bool {
        guard accepts(account: active, mailbox: selected) else { return false }
        let accountKey = Self.key(active), mailboxKey = Self.key(selected)
        let acrossAccounts = account.isEmpty && !mailbox.isEmpty
        return accounts.filter { Self.key($0) == accountKey }.count == 1 &&
            pairs.filter { (acrossAccounts || Self.key($0.0) == accountKey) &&
                Self.key($0.1) == mailboxKey }.count == 1
    }

    private static func safe(_ value: String) -> Bool {
        guard (1...96).contains(value.unicodeScalars.count),
              value.split(whereSeparator: \.isWhitespace).joined(separator: " ") == value,
              !ActionRisk.disguised(value), !AXControlPolicy.humanCheck(in: value),
              !ScreenSecrets.blocksLabel(value, words: true) else { return false }
        let scan = PromptInjectionFilter().scanAndQuarantine(value)
        return !scan.detected && scan.sanitizedText == value
    }
}

/// The adapter exposes only the currently scoped list. All handles are local,
/// including the actual selected AX rows and the exact native command to press.
@MainActor
struct MailWorkflow<Handle: Hashable> {
    struct Message: Hashable {
        let row: Handle
        let header: String
        let received: Date?

        struct Identity: Hashable {
            let header: String
            let received: Date
        }

        var identity: Identity? {
            received.map { Identity(header: header, received: $0) }
        }

        var safeHeader: Bool {
            guard !header.isEmpty, header.utf8.count <= 1024, !header.contains("…"),
                  !ScreenSecrets.blocksLabel(header, words: true),
                  !AXControlPolicy.humanCheck(in: header) else { return false }
            let checked = PromptInjectionFilter().scanAndQuarantine(header)
            return !checked.detected && checked.sanitizedText == header
        }
    }

    struct Snapshot: Equatable {
        let account, mailbox: String
        let window, sidebar, mailboxRow, list: Handle
        var messages: [Message]
        var selection: SelectionReading<Handle>
        /// Unique native category, Smart Mailbox row or Message > Archive.
        var target: Handle?
        var categorySelected = false
        var favoriteRows: [Handle]?
        var favorite: Handle?
        /// The Edit menu must acquire an archive-specific undo item.
        var undo: String?

        var selected: [Handle]? {
            guard selection.complete, selection.judged, sidebar != list,
                  selection.bindings.filter({ $0.container == sidebar }).map({ $0.items.map(\.handle) }) == [[mailboxRow]],
                  selection.bindings.allSatisfy({ $0.container == sidebar || $0.container == list || $0.items.isEmpty }),
                  messages.count <= MailRequest.rowLimit, Set(messages.map(\.row)).count == messages.count else { return nil }
            let lists = selection.bindings.filter { $0.container == list }
            guard lists.count == 1 else { return nil }
            let rows = lists[0].items.map(\.handle)
            guard Set(rows).count == rows.count, Set(rows).isSubset(of: Set(messages.map(\.row))) else { return nil }
            return rows
        }
    }

    enum Write: Equatable {
        case select(Handle, [Handle])
        case press(Handle)
    }

    struct Scope: Equatable {
        let account, mailbox: String
        let window, sidebar, mailboxRow, list: Handle
    }

    fileprivate struct ReviewedMail: Equatable {
        let grant: UUID
        let revision: UInt64
        let session: String
        let requestedAccount, requestedMailbox, requestedQuery: String
        let scope: Scope
        let query: String
        let keep: Int
        // Ordered AX rows and their visible header and date. Row handles alone
        // can be reused after synchronization or by a virtualized list.
        let messages: [Message]
    }

    @MainActor
    final class ReviewState {
        // Only the approved filter and its local scope survive a search. Never cache headers.
        fileprivate private(set) var search: (session: String, scope: Scope, query: String, deadline: ContinuousClock.Instant)?
        private var searchExpiry: Task<Void, Never>?

        fileprivate func forgetSearch() {
            searchExpiry?.cancel()
            searchExpiry = nil
            search = nil
        }

        fileprivate func rememberSearch(_ query: String, scope: Scope, session: String) {
            forgetSearch()
            let deadline = ContinuousClock.now + .seconds(120)
            search = (session, scope, query, deadline)
            searchExpiry = Task { [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled else { return }
                self?.forgetSearch()
            }
        }

        private var pending: (mail: ReviewedMail, deadline: ContinuousClock.Instant)?
        private var expiry: Task<Void, Never>?
        private(set) var generation: UInt64 = 0

        func clear() {
            generation &+= 1
            pending = nil
            expiry?.cancel()
            expiry = nil
        }

        func clearIfScopeChanged(_ matches: (Scope) -> Bool) {
            if let search, !matches(search.scope) { forgetSearch() }
            guard let pending else { return }
            if !matches(pending.mail.scope) { clear() }
        }

        fileprivate func take() -> (mail: ReviewedMail, deadline: ContinuousClock.Instant)? {
            defer { clear() }
            guard let pending, ContinuousClock.now < pending.deadline else { return nil }
            return pending
        }

        fileprivate func remember(_ mail: ReviewedMail) {
            clear()
            let deadline = ContinuousClock.now + .seconds(35)
            pending = (mail, deadline)
            expiry = Task { [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled else { return }
                self?.clear()
            }
        }
    }

    private struct InvalidPlan: Error {
        let reason: String
        init(_ reason: String) { self.reason = reason }
    }

    private static func archivePlan(_ messages: [Message], matches: [Message], keep: Int,
                                    scope: String) -> Result<([Handle], String), InvalidPlan> {
        let identities = matches.compactMap(\.identity)
        guard identities.count == matches.count else {
            return .failure(InvalidPlan("Mail needs a readable received date for each match. Review the message list again."))
        }
        guard Set(identities).count == matches.count else {
            return .failure(InvalidPlan("Some matching messages have the same header and received date. Review them in Mail."))
        }
        guard matches.count > keep else {
            return .failure(InvalidPlan("No older matching messages to archive. Nothing was sent."))
        }
        guard matches.count - keep <= SelectionReading<Handle>.limit else {
            return .failure(InvalidPlan("Mail can archive at most 16 matching messages per review."))
        }
        let ordered = matches.sorted { $0.received! > $1.received! }
        guard keep == 0 || ordered[keep - 1].received != ordered[keep].received else {
            return .failure(InvalidPlan("The newest messages tie at the cutoff. Nothing was sent."))
        }
        let older = Set(ordered.dropFirst(keep).map(\.row))
        let targets = messages.filter { older.contains($0.row) }
        let rows = targets.map(\.row)
        let positions = messages.indices.filter { older.contains(messages[$0].row) }
            .map { String($0 + 1) }.joined(separator: ", ")
        let preview = targets.map {
            ActionConfirmation.quoted($0.header, limit: .max) + " · " +
                $0.received!.formatted(date: .abbreviated, time: .standard)
        }
        let preservation = keep == 0 ? "Keep none" : "Keep the newest \(keep)"
        let summary = ([scope,
            "\(preservation) of \(matches.count). Archive \(rows.count) messages. Archive rows \(positions). No deletion."] +
            preview).joined(separator: "\n")
        return .success((rows, summary))
    }

    #if DEBUG
    var offlineDraft: OfflineMailDraft?
    #endif
    let snapshot: (MailRequest, Scope?) -> Snapshot?
    let write: (Write) -> GeneralAction.Delivery
    let selectionReady: () -> Bool
    let current: () -> Bool
    let grounded: () -> Bool
    let reviewState: ReviewState
    let makeHold: (Write, Handle?) -> () -> DesktopResult?
    let liveMailbox: (Handle, Handle?) -> (account: String, mailbox: String)?
    let readSelectedRows: (Handle) -> [Handle]?
    /// A new complete read after the hold and live selection checks, before commitWrite.
    let finalEvidence: (MailRequest, Scope?) -> Snapshot?

    func run(_ action: DesktopAction, grant: UUID, authority: LiveExecutionAuthority, repeated: Bool,
             pace: CursorSpeedPreset, sleep: (Duration) async throws -> Void,
             review: (String, String) -> ((String) async -> Bool)?,
             update: (ActionConfirmation, ContinuousClock.Instant) async -> MailUpdateAnswer = { _, _ in .withdrawn },
             risk: () -> ActionRisk, timing: GeneralAction.Timing = .init()) async -> DesktopResult {
        let reviewed = reviewState.take()
        let reviewGeneration = reviewState.generation
        if action.args.operation == "search" { reviewState.forgetSearch() }
        guard let request = MailRequest(action), let session = action.permit?.sessionID,
              authority.mode == .drive, let revision = authority.activeRevision, !authority.hasUnresolvedWrite else {
            return .refused("Mail needs an active reviewed Drive request.")
        }
        let search = request.query.isEmpty ? reviewState.search : nil
        func searchCurrent() -> Bool {
            if !request.query.isEmpty { return true }
            guard let search, search.session == session, .now < search.deadline else { return false }
            return reviewState.search?.deadline == search.deadline
        }
        guard searchCurrent() else {
            return .refused("Run a fresh search in this Mail window or specify a filter.")
        }
        let query = search?.query ?? request.query
        guard current(), grounded(), selectionReady(), let before = snapshot(request, search?.scope),
              request.accepts(account: before.account, mailbox: before.mailbox),
              let selected = before.selected else {
            return .refused("Open one readable Mail mailbox and show its account. Name both if the mailbox is ambiguous.")
        }
        let mailScope = Scope(account: before.account, mailbox: before.mailbox, window: before.window,
                              sidebar: before.sidebar, mailboxRow: before.mailboxRow, list: before.list)
        if let search, search.scope != mailScope {
            return .refused("Run a fresh search in this Mail window or specify a filter.")
        }
        let selectionNotice = selected.isEmpty ? "" : " Messages were already selected."
        func reviewAgain(_ message: String, refresh: Bool = false) -> DesktopResult {
            let punctuation = message.hasSuffix(".") ? "" : "."
            return .refused(message + punctuation + selectionNotice + " Review the message list again.", refresh: refresh)
        }
        var matches: [Message] = []
        if [.read, .search, .prepare, .archive].contains(request.operation) {
            let scoped = request.operation == .read ? before.messages.filter { selected.contains($0.row) } : before.messages
            guard scoped.allSatisfy(\.safeHeader) else {
                return .refused("Mail headers are incomplete or sensitive.")
            }
            matches = scoped.filter { $0.header.range(of: query, options: .caseInsensitive) != nil }
        }
        let scope = [before.account, before.mailbox, query].map { ActionConfirmation.quoted($0) }
        let detail = "Account \(scope[0]) · Mailbox \(scope[1])"
        func currentSnapshot() -> Snapshot? {
            guard current(), grounded(), authority.activeRevision == revision, !Task.isCancelled else { return nil }
            return searchCurrent() ? snapshot(request, search?.scope) : nil
        }
        var changedList: Snapshot?
        func matchesReview(_ fresh: Snapshot) -> Bool {
            if fresh.messages != before.messages { changedList = fresh }
            return before.selection.matches(fresh.selection) && fresh == before
        }
        func stable() -> Bool {
            guard let fresh = currentSnapshot() else { return false }
            // A layout-only change while the initial card is open still blocks
            // input. It does not establish a new set of messages to review.
            if fresh.messages != before.messages, Set(fresh.messages) == Set(before.messages) { return false }
            return matchesReview(fresh)
        }
        let archiveScope = detail + " · Current list headers containing " + scope[2]

        let input: Write
        let title, plan, evidence: String
        let verified: (Snapshot) -> Bool
        var prepared: ReviewedMail?
        switch request.operation {
        case .read, .search:
            guard request.operation != .read || !selected.isEmpty else {
                return .refused("Select messages in this mailbox first.")
            }
            let area = request.operation == .read ? "selected headers" : "headers in the current list"
            func valid() -> Bool {
                guard let permit = action.permit, permit.cmdID == action.id,
                      current(), selectionReady(), stable(), current(), grounded(),
                      authority.activeRevision == revision, !Task.isCancelled else { return false }
                return permit.expiresAt > Date().timeIntervalSince1970
            }
            let preview = matches.prefix(16).map { ActionConfirmation.quoted($0.header, limit: 160) }
            let extra = matches.count > preview.count ? ["Additional matches omitted from preview."] : []
            let summary = [detail + " · Contains " + scope[2], "Matches in the current list"] + preview + extra
            guard case .ask(let reason) = risk(), valid(),
                  let confirm = review("Count matching \(area)?", summary.joined(separator: "\n")),
                  await confirm(reason), valid() else {
                return .refused("Mail read declined, stopped or changed.")
            }
            if request.operation == .search, !matches.isEmpty, reviewState.generation == reviewGeneration {
                reviewState.rememberSearch(query, scope: mailScope, session: session)
            }
            return .inspection("Mail \(request.operation.rawValue) matched \(matches.count)")
        case .favorite:
            guard before.account == "Smart Mailboxes", before.mailbox == request.query,
                  let target = before.target, let existing = before.favoriteRows, before.favorite == nil else {
                return .refused("Select one Smart Mailbox that is not already in Favorites.")
            }
            title = "Add this Smart Mailbox to Favorites?"
            plan = detail
            input = .press(target)
            evidence = "Mail favorite verified"
            verified = { after in
                guard let new = after.favorite, let rows = after.favoriteRows else { return false }
                return !existing.contains(new) && rows.count == existing.count + 1 &&
                    rows.filter { $0 != new } == existing
            }
        case .category:
            guard let target = before.target, !before.categorySelected else {
                return .refused("Mail category unavailable or already selected.")
            }
            title = "Switch Mail category to \(scope[2])?"
            plan = detail
            input = .press(target)
            evidence = "Mail category verified"
            verified = { $0.mailboxRow == before.mailboxRow && $0.mailbox == request.mailbox &&
                $0.account == request.account && $0.target == target && $0.categorySelected }
        case .smart:
            guard let target = before.target, target != before.mailboxRow else {
                return .refused("Choose a unique existing Smart Mailbox. Creation and rule edits are unsupported.")
            }
            title = "Open Smart Mailbox \(scope[2]) across accounts?"
            plan = detail + " · This view may include other accounts."
            input = .select(before.sidebar, [target])
            evidence = "Mail Smart Mailbox verified"
            verified = { $0.target == target && $0.mailboxRow == target &&
                $0.mailbox == request.query && $0.account == "Smart Mailboxes" }
        case .prepare, .archive:
            let binding = ReviewedMail(grant: grant, revision: revision, session: session,
                requestedAccount: request.account, requestedMailbox: request.mailbox, requestedQuery: request.query,
                scope: mailScope, query: query, keep: request.keep, messages: before.messages)
            if request.operation == .archive {
                guard let reviewed else {
                    return .refused("Review the messages before archiving." + selectionNotice)
                }
                guard reviewed.mail == binding else {
                    return reviewAgain("Mail messages or settings changed.")
                }
            }
            let rows: [Handle]
            switch Self.archivePlan(before.messages, matches: matches, keep: request.keep, scope: archiveScope) {
            case .success(let selection): (rows, plan) = selection
            case .failure(let error): return .refused(error.reason)
            }
            let older = Set(rows)
            let remaining = before.messages.filter { !older.contains($0.row) }
            if request.operation == .prepare {
                prepared = binding
                title = "Select \(rows.count) for archive? This may mark them read."
                input = .select(before.list, rows)
                evidence = "Mail selection verified \(rows.count), kept \(request.keep)"
                verified = { $0.messages == before.messages && Set($0.selected ?? []) == older }
            } else {
                guard Set(selected) == older, let command = before.target,
                      let undo = before.undo,
                      undo == "other" || MailRequest.archiveUndoCount(undo).map({ $0 != rows.count }) == true else {
                    return .refused("Mail needs the exact older selection and a verifiable Archive command.")
                }
                title = "Archive \(rows.count) selected messages?"
                input = .press(command)
                evidence = "Mail archive verified \(rows.count), kept \(request.keep)"
                // A pre-existing identical title cannot prove a new archive.
                verified = { $0.messages == remaining && MailRequest.archiveUndoCount($0.undo) == rows.count }
            }
        }
        let decision = risk()
        guard case .ask = decision else { return .refused("Mail requires review.") }
        let menuScope: Handle? = switch request.operation {
        case .archive: before.list
        case .favorite: before.sidebar
        default: nil
        }
        let hold = makeHold(input, menuScope)
        let confirmation = review(title, plan)
        var approved = false
        var prior: Snapshot?
        var result = await GeneralAction.perform(action, authority: authority, risk: decision, repeated: repeated,
            pace: pace, sleep: sleep, confirm: confirmation.map { ask in
                { reason in
                    approved = await ask(reason)
                    return approved
                }
            },
            selectionMatches: stable, selectionReady: selectionReady,
            current: current, recheck: risk, requireVerification: true, grounded: grounded,
            precommit: {
                guard let fresh = currentSnapshot(), current(), grounded(), matchesReview(fresh) else {
                    return .refused("Mail changed. Nothing was sent.", refresh: true)
                }
                if let refusal = hold() { return refusal }
                // AX reads aren't atomic. Mail can still change after a read or reuse message rows with new content.
                guard let live = liveMailbox(before.mailboxRow, request.operation == .archive ? before.list : nil),
                      live.account == before.account, live.mailbox == before.mailbox,
                      readSelectedRows(before.sidebar) == [before.mailboxRow] else {
                    return .refused("Mail changed. Nothing was sent.", refresh: true)
                }
                var liveSelection = selected
                if request.operation == .archive {
                    guard let rows = readSelectedRows(before.list) else {
                        return .refused("Mail changed. Nothing was sent.")
                    }
                    liveSelection = rows
                }
                if request.operation == .prepare || request.operation == .archive {
                    // Equality binds the ordered list (including nonmatches), dates, headers,
                    // handles, command, scope and selection. The signed query and keep count
                    // therefore still yield the reviewed split. AX cannot lock rows until input.
                    guard selectionReady(), current(), grounded(), searchCurrent(), reviewState.generation == reviewGeneration,
                          let last = finalEvidence(request, search?.scope), matchesReview(last),
                          liveSelection.count == selected.count, Set(liveSelection) == Set(selected),
                          current(), grounded(), !Task.isCancelled else {
                        return .refused("Mail changed. Nothing was sent.")
                    }
                }
                guard searchCurrent(), reviewState.generation == reviewGeneration else {
                    return .refused("Mail changed. Nothing was sent.", refresh: true)
                }
                if let reviewed, request.operation == .archive, .now >= reviewed.deadline {
                    return .refused("The Mail review expired. Nothing was sent.")
                }
                return nil
            },
            write: { write(input) }, effect: {
                let after = snapshot(request, search?.scope)
                defer { prior = after }
                guard let after, after.window == before.window, after.selected != nil, after.sidebar == before.sidebar, after.list == before.list,
                      request.operation == .smart || (after.account == before.account &&
                        after.mailbox == before.mailbox && after.mailboxRow == before.mailboxRow),
                      verified(after), prior == after else { return .none }
                return .verified(evidence)
            }, evidence: evidence, timing: timing)
        if !result.ok, result.dispatchCertainty == .notSent,
           request.operation == .prepare || request.operation == .archive {
            // The old command is spent even if the user accepts this updated plan.
            // Only a new prepare followed by its own archive approval can send input.
            if approved, let changed = changedList {
                func reviewCurrent() -> Bool {
                    guard reviewState.generation == reviewGeneration, searchCurrent(),
                          authority.activeRevision == revision, !authority.hasUnresolvedWrite,
                          !Task.isCancelled, current(), grounded(), selectionReady(), risk() == decision,
                          let permit = action.permit, permit.expiresAt > Date().timeIntervalSince1970 else { return false }
                    return request.operation != .archive || reviewed.map { .now < $0.deadline } == true
                }
                guard reviewCurrent(), changed.account == before.account, changed.mailbox == before.mailbox,
                      changed.window == before.window, changed.sidebar == before.sidebar,
                      changed.mailboxRow == before.mailboxRow, changed.list == before.list,
                      changed.selected != nil, changed.messages.allSatisfy(\.safeHeader) else {
                    return reviewAgain(result.message)
                }
                let updated = changed.messages.filter { $0.header.range(of: query, options: .caseInsensitive) != nil }
                guard case .success(let (_, summary)) = Self.archivePlan(
                    changed.messages, matches: updated, keep: request.keep, scope: archiveScope),
                      currentSnapshot() == changed, reviewCurrent(), let permit = action.permit else {
                    return reviewAgain(result.message)
                }
                let now = ContinuousClock.now
                let permitEnd = now + .seconds(permit.expiresAt - Date().timeIntervalSince1970)
                let deadline = min(permitEnd, now + .seconds(30),
                                   request.operation == .archive ? reviewed?.deadline ?? permitEnd : permitEnd)
                let notice = ActionConfirmation(app: "Mail", title: "Mail changed. Previous approval canceled.",
                    detail: summary, reason: "Start a new request to review the updated selection.", mailUpdate: true)
                let answer = await update(notice, deadline)
                guard !Task.isCancelled, authority.activeRevision == revision else {
                    return reviewAgain("Mail review stopped. Nothing was sent.")
                }
                if .now >= deadline || permit.expiresAt <= Date().timeIntervalSince1970 {
                    return reviewAgain("Mail review expired. Nothing was sent.")
                }
                switch answer {
                case .withdrawn: return reviewAgain("Mail review stopped. Nothing was sent.")
                case .declined: return reviewAgain("Updated Mail plan declined. Nothing was sent.")
                case .expired: return reviewAgain("Mail review expired. Nothing was sent.")
                case .acknowledged: break
                }
                guard reviewCurrent(), currentSnapshot() == changed, reviewCurrent() else {
                    return reviewAgain("Mail changed again. Nothing was sent.")
                }
                return reviewAgain(result.message, refresh: result.retryable)
            }
            return reviewAgain(result.message, refresh: result.retryable)
        }
        if let prepared, result.ok, result.verified, !result.partialChange,
           result.dispatchCertainty == .observedEffect, reviewState.generation == reviewGeneration,
           authority.activeRevision == revision, !Task.isCancelled {
            reviewState.remember(prepared)
        }
        if request.operation == .archive, result.ok, result.verified, !result.partialChange,
           result.dispatchCertainty == .observedEffect, let after = prior {
            // The two identical readbacks proved the exact survivors. Count
            // only the original matches, excluding unrelated rows in the list.
            let survivors = Set(after.messages.map(\.row))
            let kept = matches.filter { survivors.contains($0.row) }.count
            result.mailArchiveCounts = MailArchiveCounts(archived: matches.count - kept, kept: kept)
        }
        return result
    }
}
