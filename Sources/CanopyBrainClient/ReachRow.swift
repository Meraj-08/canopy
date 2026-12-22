import ApplicationServices
import Foundation

struct ReachRow<ID: Hashable>: Equatable {
    let window: ID
    let bundle: String
    let list: ID
    let row: ID
    let name: String
    let frame: CGRect
    let twins: [ID]

    enum Surface { case finderList, notes, reminders, previewThumbnails, settingsSidebar }

    enum Decision { case refuse, ask, select }

    func decision(surface: Surface?, previous: [ID]?, locked: Bool?) -> Decision {
        guard let previous else { return .refuse }
        switch (bundle, surface) {
        case ("com.apple.finder", .finderList), ("com.apple.reminders", .reminders),
             ("com.apple.Preview", .previewThumbnails), ("com.apple.systempreferences", .settingsSidebar): break
        case ("com.apple.Notes", .notes):
            if locked != false { return .ask }
        default: return .refuse
        }
        return twins.count > 1 || previous.count > 1 ? .ask : .select
    }

    /// Check the retained identity and selection again for every subsequent input.
    func stillSelected(in snapshot: ReachWindow<ID>?, selected: [ID]?) -> Bool {
        selected == [row] && snapshot?.row(row) == self
    }

    enum Outcome { case refused, unverified, verified }

    /// Never retry a write. Each proof comes from a new complete window and
    /// a fresh container selection, including when AXSelected was written.
    @MainActor
    func select(approvedTwin: Bool = false, current: () -> Bool,
                refresh: () -> ReachWindow<ID>?, write: () -> Bool,
                selected: () -> [ID]?) async -> Outcome {
        guard twins.count == 1 || approvedTwin, current(), !Task.isCancelled,
              let before = refresh(), before.row(row) == self, before.fresh, current() else { return .refused }
        guard write() else { return .unverified }
        for pass in 0..<2 {
            if pass == 1 {
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return .unverified }
            }
            guard !Task.isCancelled, current(), let after = refresh(),
                  stillSelected(in: after, selected: selected()), after.fresh, current() else { return .unverified }
        }
        return .verified
    }
}

extension ReachWindow {
    func row(_ id: ID) -> ReachRow<ID>? {
        guard fresh, visible.contains(id), let name = labels[id], nodes[id]?.role == "AXRow",
              let frame = nodes[id]?.frame, let list = parent[id], let twins = groups[name] else { return nil }
        return .init(window: root, bundle: bundle, list: list, row: id, name: name, frame: frame, twins: twins)
    }

    func rowNames(running: () -> Bool) -> [ID: String] {
        guard ["com.apple.finder", "com.apple.Notes", "com.apple.reminders", "com.apple.Preview",
               "com.apple.systempreferences"].contains(bundle), layers.isEmpty else { return [:] }
        var editing = Set<ID>(), parts = [ID: [String]]()
        for id in order {
            guard running(), let node = nodes[id] else { return [:] }
            if node.editor { editing.formUnion(path(id)); continue }
            guard node.role == "AXStaticText",
                  let row = path(id).first(where: { nodes[$0]?.role == "AXRow" }),
                  (!visible.contains(row) || visible.contains(id)),
                  (parts[row]?.count ?? 0) < 3 else { continue }
            let text = node.staticText.isEmpty ? node.name : node.staticText
            if !text.isEmpty { parts[row, default: []].append(text) }
        }
        var names = [ID: String]()
        for id in order where nodes[id]?.role == "AXRow" {
            guard running() else { return [:] }
            guard let list = parent[id], !editing.contains(list),
                  let role = nodes[list]?.role, ["AXList", "AXTable", "AXOutline"].contains(role),
                  !path(id).contains(where: { nodes[$0]?.role == "AXWebArea" }) else { continue }
            let raw = parts[id]?.joined(separator: " ") ?? nodes[id]?.name ?? ""
            let name = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !name.isEmpty, WindowCaptureScope.allowsText(raw), (raw == name || WindowCaptureScope.allowsText(name)) { names[id] = String(name.prefix(80)) }
        }
        return names
    }
}

extension ReachRow where ID == AXUIElement {
    @MainActor
    func selectAX(authority: LiveExecutionAuthority, surface: Surface?, locked: Bool?,
                  expectedSelection: [ID], approved: Bool,
                  current: () -> Bool, refresh: () -> ReachWindow<ID>?) async -> Outcome {
        func writable(_ element: ID, _ key: String) -> Bool {
            var flag = DarwinBoolean(false)
            return AXUIElementIsAttributeSettable(element, key as CFString, &flag) == .success && flag.boolValue
        }
        func selection() -> [ID]? {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(list, kAXSelectedRowsAttribute as CFString, &value) == .success,
                  let items = value as? [AnyObject],
                  items.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() }) else { return nil }
            return items.map { $0 as! ID }
        }
        let decision = decision(surface: surface, previous: expectedSelection, locked: locked)
        guard decision == .select || (decision == .ask && approved),
              selection() == expectedSelection else { return .refused }
        let container = writable(list, kAXSelectedRowsAttribute)
        guard container || ((expectedSelection.isEmpty || expectedSelection == [row]) && writable(row, kAXSelectedAttribute)) else { return .refused }
        return await select(approvedTwin: approved, current: current, refresh: refresh, write: {
            guard selection() == expectedSelection, current(), !Task.isCancelled, authority.commitWrite() else { return false }
            if container {
                return AXUIElementSetAttributeValue(list, kAXSelectedRowsAttribute as CFString, [row] as CFArray) == .success
            }
            return AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success
        }, selected: selection)
    }
}
