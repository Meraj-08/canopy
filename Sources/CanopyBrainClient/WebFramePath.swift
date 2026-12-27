import ApplicationServices
import Foundation

/// Only the local approval card sees the frame origin. Never display a path,
/// query, fragment, user info or an opaque URL as a site.
struct WebFrameSite: Equatable, Sendable {
    private let origins: [String?]

    init(_ addresses: [String]) {
        origins = addresses.map { address in
            guard let parts = URLComponents(string: address),
                  let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
                  let host = parts.url?.host()?.lowercased(), !host.isEmpty,
                  host.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) ||
                      [45, 46, 58, 91, 93].contains($0) }) else { return nil }
            let port = parts.port ?? (scheme == "https" ? 443 : 80)
            guard (1...65535).contains(port) else { return nil }
            let standard = scheme == "https" ? 443 : 80
            return scheme + "://" + host + (port == standard ? "" : ":\(port)")
        }
    }

    static func approvalDetail(kind: String, target: Self?, referenced: Self?, focused: Self?) -> String? {
        // A known top-level target has no frame detail. It must still win
        // over a field that happens to have keyboard focus.
        let site = target ?? ((kind == "type" || kind == "press") ? focused : referenced)
        return site?.detail
    }

    var embedded: Bool { origins.count > 1 }
    var detail: String? {
        guard embedded else { return nil }
        return origins.last.flatMap { $0 }.map { "Frame from " + $0 } ?? "Unknown frame site"
    }

    func review(_ decision: ActionRisk) -> ActionRisk {
        guard embedded, origins.contains(where: { $0 == nil || $0 != origins[0] }) else { return decision }
        return decision.raised(to: .ask("Check the site in this frame."))
    }
}

/// A page and its nested documents in outer-to-inner order. AX can retain
/// the web area on reload while replacing the document roots beneath it.
struct WebFramePath<Node: Hashable>: Equatable {
    struct Layer: Equatable {
        let area: Node
        let url: String
        let bounds: CGRect
        let children: [Node]
        let hidden: Bool

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.area == rhs.area && lhs.url.utf8.elementsEqual(rhs.url.utf8) &&
                lhs.bounds == rhs.bounds && lhs.children == rhs.children && lhs.hidden == rhs.hidden
        }
    }

    private let layers: [Layer]
    private let tabs: [Node: Bool]
    var site: WebFrameSite { WebFrameSite(layers.map(\.url)) }

    static func capture(areas: [Node], tabs: [Node: Bool], read: (Node) -> Layer?) -> Self? {
        guard !areas.isEmpty else { return nil }
        var layers = [Layer]()
        for area in areas {
            guard let layer = read(area), !layer.hidden, !layer.bounds.isEmpty,
                  !layer.bounds.isInfinite, !layer.children.isEmpty else { return nil }
            layers.append(layer)
        }
        return Self(layers: layers, tabs: tabs)
    }

    func contains(_ point: CGPoint) -> Bool {
        layers.allSatisfy { $0.bounds.contains(point) }
    }
}

/// Built once per observation. Reuse the document reads across controls in
/// one scan only. A failed web read must never fall back to a native control.
@MainActor
struct WebFrameReferences {
    private typealias Path = WebFramePath<AXUIElement>
    private var layers: [AXUIElement: Path.Layer] = [:]
    private var paths: [AXUIElement: Path] = [:]
    private var unavailable: Set<AXUIElement> = []

    func contains(_ control: AXUIElement) -> Bool { paths[control] != nil || unavailable.contains(control) }
    func enabled(_ control: AXUIElement) -> Bool { !unavailable.contains(control) }
    func site(_ control: AXUIElement?) -> WebFrameSite? { control.flatMap { paths[$0]?.site } }

    mutating func record(_ control: AXUIElement, chain: [AXUIElement], cache: AXReadCache<AXUIElement>,
                         tabs: [AXUIElement: Bool], page: AXUIElement?, browser: Bool,
                         children: (AXUIElement, Int) -> (nodes: [AXUIElement], status: AXScanStatus)) {
        let areas = chain.reversed().filter { cache.string($0, kAXRoleAttribute) == "AXWebArea" }
        guard !areas.isEmpty else { return }
        guard (!browser || areas.first == page),
              !chain.contains(where: { cache.bool($0, "AXHidden") == true }),
              let path = Path.capture(areas: areas, tabs: tabs, read: { area in
                  if let layer = layers[area] { return layer }
                  let roots = children(area, 1200)
                  guard roots.status == .complete, let bounds = cache.frame(area),
                        cache.bool(area, "AXLoaded") != false, cache.bool(area, "AXBusy") != true else { return nil }
                  let layer = Path.Layer(area: area, url: Self.address(cache.read(area, kAXURLAttribute)),
                                         bounds: bounds, children: roots.nodes, hidden: false)
                  layers[area] = layer
                  return layer
              }) else {
            unavailable.insert(control)
            return
        }
        paths[control] = path
    }

    static func address(_ value: CFTypeRef?) -> String {
        (value as? URL)?.absoluteString ?? (value as? String) ?? ""
    }

    func clips(_ control: AXUIElement, point: CGPoint) -> Bool {
        paths[control]?.contains(point) == false
    }

    func matches(_ control: AXUIElement, chain: @autoclosure () -> [AXUIElement]?,
                 tabs: [AXUIElement: Bool], selected: (AXUIElement) -> Bool?,
                 page: AXUIElement?, browser: @autoclosure () -> Bool,
                 children: (AXUIElement, Int) -> (nodes: [AXUIElement], status: AXScanStatus)) -> Bool {
        // Native controls stay entirely on the normal covering path.
        guard contains(control) else { return true }
        guard let original = paths[control], let chain = chain() else { return false }
        var liveTabs = [AXUIElement: Bool]()
        for tab in tabs.keys { liveTabs[tab] = selected(tab) }
        var current = Self()
        current.record(control, chain: chain, cache: .window(), tabs: liveTabs,
                       page: page, browser: browser(), children: children)
        return original == current.paths[control]
    }
}
