import Foundation
import WebKit

/// Reads and fills a page's form through the DOM. The scripts are fixed and run
/// in their own content world, so the page cannot see or replace them. Values
/// travel as arguments. Nothing here submits a form or presses a button.
extension BrowserPage {
    static let formWorld = WKContentWorld.world(name: "CanopyForms")

    private static let formSupport = #"""
    const parentOf = e => e.parentElement || (e.getRootNode() instanceof ShadowRoot ? e.getRootNode().host : null);
    const visible = e => {
      if (!e || !Array.from(e.getClientRects()).some(r => r.width > 0 && r.height > 0)) return false;
      for (let node = e; node; node = parentOf(node)) {
        if (node.matches('[hidden],[inert],[aria-hidden="true"]')) return false;
        const style = getComputedStyle(node);
        if (style.display === 'none' || style.visibility !== 'visible' || style.opacity === '0') return false;
      }
      return true;
    };
    const clean = s => (s || '').replace(/\s+/g, ' ').trim();
    const locked = e => e.matches(':disabled') || !!e.readOnly || e.getAttribute('aria-disabled') === 'true'
      || e.getAttribute('aria-readonly') === 'true';
    const TEXT = ['text', 'email', 'tel', 'url', 'search', 'number', 'date', 'time', 'month', 'week', 'datetime-local', 'password'];
    const kindOf = e => {
      if (e instanceof HTMLTextAreaElement) return 'multiline';
      if (e instanceof HTMLSelectElement) return e.multiple ? null : 'choice';
      if (e.type === 'checkbox' || e.type === 'radio') return e.type;
      return TEXT.includes(e.type) ? 'text' : null;
    };
    """#

    private static let formReadScript = formSupport + #"""
    const challenge = \#(domChallengeCheckJS);
    const scan = () => {
      const elements = [];
      let complete = true, visited = 0, overflow = false;
      const walk = root => {
        for (const e of root.querySelectorAll('*')) {
          if (++visited > 50000) { overflow = true; return; }
          if (e.shadowRoot) walk(e.shadowRoot);
          if (e instanceof HTMLInputElement || e instanceof HTMLTextAreaElement || e instanceof HTMLSelectElement) {
            if (!visible(e)) continue;
            if (kindOf(e)) elements.push(e);
            else if (!['submit', 'button', 'reset', 'image'].includes(e.type)) complete = false;
          } else if ((e instanceof HTMLIFrameElement || e.isContentEditable && !parentOf(e)?.isContentEditable
              || e.matches('[role="textbox"],[role="combobox"],[role="checkbox"],[role="radio"],[role="switch"]')) && visible(e)) {
            complete = false;
          }
        }
      };
      if (!challenge) walk(document);
      return { elements, complete, overflow };
    };
    let { elements, complete, overflow } = scan();
    // Checked over every field, including those past the listed ones.
    const credentials = elements.some(e => e.type === 'password'
      || /password|one-time-code|cc-/i.test(e.getAttribute('autocomplete') || ''));
    if (elements.length > limit || elements.some(e => e instanceof HTMLSelectElement &&
        (e.options.length > 300 || Array.from(e.options).some(o => o.label.length > 200)))) overflow = true;
    const listed = elements.slice(0, limit);
    const textOf = (e, skip) => {
      if (!e || e.matches('input,select,textarea,script,style,[hidden],[aria-hidden=true]')) return '';
      const copy = e.cloneNode(true);
      copy.querySelectorAll('select,textarea,input,script,style,[hidden],[aria-hidden="true"]').forEach(n => n.remove());
      return clean(copy.textContent);
    };
    const labelOf = e => {
      const ids = clean(e.getAttribute('aria-labelledby')).split(' ').filter(Boolean);
      const named = clean(ids.map(id => textOf(e.getRootNode().getElementById?.(id))).join(' '));
      return named || clean(e.getAttribute('aria-label')) || clean(Array.from(e.labels || []).map(l => textOf(l)).join(' '))
        || clean(e.title) || clean(e.placeholder);
    };
    const groupOf = e => {
      const set = e.closest('fieldset,[role="group"],[role="radiogroup"],form');
      if (!set) return '';
      return clean(set.getAttribute('aria-label')) || textOf(set.querySelector(':scope > legend'));
    };
    // Named controls can shadow form.action and form.method even in an isolated world.
    const actionOf = Object.getOwnPropertyDescriptor(HTMLFormElement.prototype, 'action').get;
    const methodOf = Object.getOwnPropertyDescriptor(HTMLFormElement.prototype, 'method').get;
    // Compare edits and option destinations inside the isolated world. Never export values.
    const identity = e => JSON.stringify([kindOf(e), labelOf(e), groupOf(e), e.type, e.name, e.id,
      e.getAttribute('autocomplete'), e.placeholder, e.title, e.getAttribute('aria-description'),
      e.required, e.getAttribute('aria-required'), locked(e),
      e.form ? [actionOf.call(e.form), methodOf.call(e.form)] : null,
      e instanceof HTMLSelectElement ? Array.from(e.options, o => [o.label, o.value, o.matches(':disabled')]) : null]);
    const state = e => JSON.stringify([e.value, e.checked, e.selectedIndex]);
    const previous = globalThis.canopyForm;
    const same = !!previous && previous.token === prior && previous.elements.length === listed.length
      && listed.every((e, i) => e === previous.elements[i] && previous.matches(e, i));
    const identities = listed.map(identity), states = listed.map(state);
    const matches = (e, i, checkState = true) => e.isConnected && visible(e)
      && identities[i] === identity(e) && (!checkState || states[i] === state(e));
    // Re-scan synchronously at dispatch, including open shadow roots. A page
    // handler may have added a password field or replaced another control.
    const unchanged = () => {
      const now = scan();
      return !now.overflow && now.complete === complete && now.elements.length === listed.length
        && listed.every((e, i) => e === now.elements[i] && matches(e, i, false));
    };
    globalThis.canopyForm = { token, elements: listed, matches, unchanged };
    const fields = listed.map(e => {
      const r = e.getBoundingClientRect();
      const kind = kindOf(e);
      return {
        kind, label: labelOf(e).slice(0, 9000), group: groupOf(e).slice(0, 9000),
        hints: [e.type, e.getAttribute('autocomplete'), e.name, e.id, e.placeholder, e.title, e.getAttribute('aria-description')]
          .map(s => clean(s).slice(0, 9000)),
        required: e.required || e.getAttribute('aria-required') === 'true',
        locked: locked(e), valid: e.validity.valid,
        filled: kind === 'checkbox' || kind === 'radio' ? e.checked : e.value !== '',
        checked: kind === 'checkbox' || kind === 'radio' ? e.checked : null,
        options: kind === 'choice' ? Array.from(e.options).filter(o => !o.matches(':disabled')).slice(0, 300).map(o => clean(o.label).slice(0, 200)) : [],
        selected: kind === 'choice' ? Array.from(e.selectedOptions).map(o => clean(o.label).slice(0, 200)) : [],
        frame: [r.x, r.y, r.width, r.height]
      };
    });
    return JSON.stringify({ url: location.href, title: document.title || '', challenge, credentials, overflow,
      complete: complete && !overflow, same, fields });
    """#

    /// Every value is tried on a detached copy before the first write.
    private static let formWriteScript = formSupport + #"""
    const form = globalThis.canopyForm;
    const reply = (state, field) => JSON.stringify({ url: location.href, state, field: field || 0 });
    if (!form || form.token !== token || location.href !== address || !form.unchanged()) return reply('changed');
    const work = [];
    for (const entry of entries) {
      const e = form.elements[entry.field - 1];
      if (!e || !form.matches(e, entry.field - 1) || locked(e) || e.type === 'password' || kindOf(e) !== entry.kind) {
        return reply('changed', entry.field);
      }
      if (entry.kind === 'choice') {
        const matches = Array.from(e.options).filter(o => !o.matches(':disabled') && clean(o.label) === entry.text);
        if (matches.length !== 1) return reply('changed', entry.field);
        work.push([e, entry, matches[0]]);
      } else {
        if (entry.kind === 'text' || entry.kind === 'multiline') {
          const probe = e.cloneNode(false);
          probe.value = entry.text;
          if (probe.value !== entry.text || (e.maxLength >= 0 && entry.text.length > e.maxLength)) {
            return reply('rejected', entry.field);
          }
        }
        work.push([e, entry, null]);
      }
    }
    // One use, even if the reply is lost.
    form.token = null;
    const notify = e => {
      e.dispatchEvent(new Event('input', { bubbles: true, composed: true }));
      e.dispatchEvent(new Event('change', { bubbles: true }));
    };
    for (const [e, entry, option] of work) {
      if (location.href !== address || !form.matches(e, entry.field - 1) || \#(domChallengeCheckJS)
          || !form.unchanged() || (option && !Array.from(e.options).includes(option))) {
        return reply('partial', entry.field);
      }
      if (entry.kind === 'checkbox' || entry.kind === 'radio') {
        if (e.checked !== entry.on) e.click();
      } else if (option) {
        if (!option.selected) { option.selected = true; notify(e); }
      } else if (e.value !== entry.text) {
        e.value = entry.text;
        notify(e);
      }
    }
    globalThis.canopyFilled = { receipt: token, elements: form.elements, matches: form.matches };
    return reply('sent');
    """#

    /// Runs after the page's own handlers had time to react.
    private static let formVerifyScript = formSupport + #"""
    if (settle) await new Promise(done => setTimeout(done, 120));
    const filled = globalThis.canopyFilled;
    if (!filled || filled.receipt !== token || location.href !== address) return null;
    return JSON.stringify(entries.filter(entry => {
      const e = filled.elements[entry.field - 1];
      if (!e || !filled.matches(e, entry.field - 1, false) || !e.validity.valid || kindOf(e) !== entry.kind) return true;
      if (entry.kind === 'checkbox' || entry.kind === 'radio') return e.checked !== entry.on;
      if (entry.kind === 'choice') {
        return e.selectedOptions.length !== 1 || clean(e.selectedOptions[0].label) !== entry.text;
      }
      return e.value !== entry.text;
    }).map(entry => entry.field));
    """#

    private struct WriteReply: Decodable {
        let url: String
        let state: String
        let field: Int
    }

    private func runForm(_ script: String, _ arguments: [String: Any], in view: WKWebView) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            view.callAsyncJavaScript(script, arguments: arguments, in: nil, in: Self.formWorld) { result in
                if case .success(let value) = result, let json = value as? String {
                    continuation.resume(returning: json)
                } else {
                    continuation.resume(throwing: DOMFormError.unavailable)
                }
            }
        }
    }

    private func formPage() throws -> (view: WKWebView, url: URL) {
        try Task.checkCancellation()
        guard !isPrivateOrIncognito else { throw DOMFormError.privateWindow }
        guard navigationID != nil, let view = page, let url = view.url, WebTarget.permitted(url), !loading, !view.isLoading, error == nil
        else { throw DOMFormError.unavailable }
        guard !needsCheck, !WebTarget.humanCheck(url, title: view.title) else { throw DOMFormError.challenge }
        return (view, url)
    }

    /// Lists the visible fields and their state. Typed contents stay in the page.
    func inspectForm() async throws -> DOMFormSnapshot {
        try await readForm(prior: "").snapshot
    }

    private func readForm(prior: String) async throws -> (snapshot: DOMFormSnapshot, same: Bool) {
        let (view, url) = try formPage()
        guard let navigationID else { throw DOMFormError.changed }
        let token = UUID().uuidString
        let json = try await runForm(Self.formReadScript, [
            "token": token, "prior": prior, "limit": DOMFormPolicy.fieldLimit
        ], in: view)
        let current = try formPage()
        guard self.navigationID == navigationID, current.view === view, current.url == url,
              let raw = try? JSONDecoder().decode(DOMFormRaw.self, from: Data(json.utf8)),
              URL(string: raw.url) == url, let origin = WebTarget.origin(of: url) else { throw DOMFormError.changed }
        guard !raw.challenge, !WebTarget.humanCheck(url, title: raw.title) else { throw DOMFormError.challenge }
        return (DOMFormSnapshot(origin: origin, url: url, token: token, navigationID: navigationID, raw: raw), raw.same)
    }

    /// Fills the fields the user approved, once, and reads them back.
    ///
    /// Any error before writing leaves the page as it was. `unverified` and
    /// `uncertain` mean the page may have changed, so the user should look.
    /// - Parameter approve: shows the site and the literal values.
    /// - Returns: the form as the page shows it afterwards.
    @discardableResult
    func fillForm(_ snapshot: DOMFormSnapshot, entries: [DOMFormEntry],
                  authorized: @MainActor () -> Bool = { true },
                  approve: @MainActor (DOMFormReview) async -> Bool) async throws -> DOMFormSnapshot {
        let (view, url) = try formPage()
        guard navigationID == snapshot.navigationID, url == snapshot.url, !snapshot.token.isEmpty else { throw DOMFormError.changed }
        guard !snapshot.hasCredentials else { throw DOMFormError.credentials }
        guard !snapshot.overflow else { throw DOMFormError.tooLarge }
        guard !entries.isEmpty, entries.count <= DOMFormPolicy.entryLimit else {
            throw DOMFormError.invalidEntry(entries.first?.field ?? 0)
        }
        var changes: [DOMFormReview.Change] = [], wire: [[String: Any]] = [], used: Set<Int> = []
        for entry in entries {
            guard let field = snapshot.fields.first(where: { $0.id == entry.field }), used.insert(entry.field).inserted
            else { throw DOMFormError.invalidEntry(entry.field) }
            // The user cannot approve a field that the review cannot name.
            guard field.gate == nil, !field.label.isEmpty else { throw DOMFormError.gated(entry.field) }
            guard DOMFormPolicy.accepts(entry.value, in: field) else { throw DOMFormError.invalidEntry(entry.field) }
            changes.append(.init(label: field.label, group: field.group, value: entry.value,
                                 replaces: field.filled && ![.checkbox, .radio].contains(field.kind)))
            var item: [String: Any] = ["field": entry.field, "kind": field.kind.rawValue]
            switch entry.value {
            case .text(let text), .option(let text): item["text"] = text
            case .checked(let on): item["on"] = on
            }
            wire.append(item)
        }
        // Two fields with one name and group would look the same in the review.
        for id in used {
            guard let field = snapshot.fields.first(where: { $0.id == id }),
                  snapshot.fields.filter({ $0.label == field.label && $0.group == field.group && $0.kind == field.kind }).count == 1
            else { throw DOMFormError.gated(id) }
        }
        guard await approve(DOMFormReview(origin: snapshot.origin, changes: changes)) else { throw DOMFormError.declined }

        // The page kept running while the user read the review.
        let (fresh, same) = try await readForm(prior: snapshot.token)
        guard !fresh.hasCredentials else { throw DOMFormError.credentials }
        guard !fresh.overflow else { throw DOMFormError.tooLarge }
        guard same, fresh.navigationID == snapshot.navigationID, self.page === view, fresh.url == snapshot.url, fresh.raw.count == snapshot.raw.count,
              zip(fresh.raw, snapshot.raw).allSatisfy({ $0.matches($1) }) else { throw DOMFormError.changed }
        try Task.checkCancellation()

        guard authorized() else { throw DOMFormError.declined }
        let arguments: [String: Any] = ["token": fresh.token, "address": url.absoluteString, "entries": wire]
        guard let json = try? await runForm(Self.formWriteScript, arguments, in: view),
              let reply = try? JSONDecoder().decode(WriteReply.self, from: Data(json.utf8)) else {
            throw DOMFormError.uncertain
        }
        switch reply.state {
        case "sent": break
        case "changed": throw DOMFormError.changed
        case "rejected": throw DOMFormError.rejected(reply.field)
        default: throw DOMFormError.uncertain
        }
        var verification = arguments
        verification["settle"] = true
        guard let json = try? await runForm(Self.formVerifyScript, verification, in: view),
              let wrong = try? JSONDecoder().decode([Int].self, from: Data(json.utf8)),
              navigationID == snapshot.navigationID, self.page === view, view.url == url, !loading, !view.isLoading else { throw DOMFormError.uncertain }
        guard wrong.isEmpty else { throw DOMFormError.unverified(wrong) }
        guard let after = try? await inspectForm(), after.url == url, after.navigationID == snapshot.navigationID,
              !after.hasCredentials, !after.overflow else { throw DOMFormError.uncertain }
        verification["settle"] = false
        guard let final = try? await runForm(Self.formVerifyScript, verification, in: view),
              final == "[]", let current = try? formPage(), current.view === view,
              current.url == url, navigationID == snapshot.navigationID else { throw DOMFormError.uncertain }
        return after
    }
}

extension WebTask {
    /// The page this task opened, while it is still the one on screen.
    private func formPage() throws -> BrowserPage {
        guard let tab = boundTab, let page = BrowserView.page(for: tab) else { throw WebTaskError.navigationChanged }
        guard let current = page.tabIdentity, current.url == tab.url, !tab.isPrivateOrIncognito,
              BrowserTargetResolver.revalidate(bound: tab, currentCandidates: [current], requireActiveTab: true).tab != nil
        else { throw WebTaskError.navigationChanged }
        return page
    }

    /// Lists the visible form fields on the page this task opened.
    public func inspectForm() async throws -> DOMFormSnapshot {
        try await formPage().inspectForm()
    }

    /// Fills reviewed fields on that page. Submitting stays with the user.
    @discardableResult
    public func fillForm(_ snapshot: DOMFormSnapshot, entries: [DOMFormEntry],
                         approve: @MainActor (DOMFormReview) async -> Bool) async throws -> DOMFormSnapshot {
        let page = try formPage()
        let original = boundTab
        return try await page.fillForm(snapshot, entries: entries, authorized: {
            self.boundTab == original && (try? self.formPage()) === page
        }, approve: approve)
    }
}
