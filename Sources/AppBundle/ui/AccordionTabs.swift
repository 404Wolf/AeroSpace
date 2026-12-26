import AppKit
import Common

final class WindowTab: NSButton {
    var windowID: OpaqueWindowId?
}

final class AccordionTabPanel: NSPanel {
    private let row = NSStackView()
    private let surface = NSView()
    private var displayed: [String] = []
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isReleasedWhenClosed = false
        surface.wantsLayer = true
        surface.layer?.backgroundColor = NSColor(srgbRed: 0.10, green: 0.12, blue: 0.15, alpha: 1).cgColor
        surface.layer?.cornerRadius = 9
        surface.layer?.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        contentView = surface
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.spacing = 2
        row.translatesAutoresizingMaskIntoConstraints = false
        surface.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: 4),
            row.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -4),
            row.topAnchor.constraint(equalTo: surface.topAnchor, constant: 2),
            row.heightAnchor.constraint(equalToConstant: AccordionTabs.height - 4),
        ])
    }

    func render(_ tabs: [AccordionTab], rect: Rect, target: AnyObject, action: Selector) {
        guard let primary = NSScreen.screens.first else { orderOut(nil); return }
        // JankyBorders owns the complete outer outline. This panel only
        // fills the reserved title strip, leaving window content untouched.
        let panelFrame = CGRect(x: rect.minX, y: primary.frame.maxY - rect.minY - rect.height - 1,
                                width: rect.width, height: rect.height + 1)
        guard NSScreen.screens.contains(where: { $0.frame.intersects(panelFrame) }) else { orderOut(nil); return }
        if frame != panelFrame { setFrame(panelFrame, display: true) }
        let signature = tabs.map { "\($0.id):\($0.title):\($0.active)" }
        if signature != displayed {
            displayed = signature
            for view in row.arrangedSubviews {
                row.removeArrangedSubview(view)
                view.removeFromSuperview()
            }
            for window in tabs {
                let active = window.active
                let button = WindowTab()
                button.windowID = window.id
                button.isBordered = false
                button.target = target
                button.action = action
                button.toolTip = window.title
                button.wantsLayer = true
                button.layer?.cornerRadius = 3
                button.layer?.backgroundColor = (active
                    ? NSColor(calibratedRed: 0.23, green: 0.32, blue: 0.43, alpha: 1)
                    : NSColor(calibratedRed: 0.15, green: 0.17, blue: 0.21, alpha: 1)).cgColor
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                paragraph.lineBreakMode = .byTruncatingTail
                button.attributedTitle = NSAttributedString(string: window.title, attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: active ? .semibold : .regular),
                    .foregroundColor: active ? NSColor.white : NSColor(calibratedWhite: 0.76, alpha: 1),
                    .paragraphStyle: paragraph,
                ])
                button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                row.addArrangedSubview(button)
            }
        }
        if !isVisible { orderFrontRegardless() }
    }
}


struct AccordionTab {
    let id: OpaqueWindowId
    let title: String
    let active: Bool
}

@MainActor
final class AccordionTabs {
    static let shared = AccordionTabs()
    static let height: CGFloat = 24

    static func reservedHeight(childCount: Int, enabled: Bool) -> CGFloat {
        enabled && childCount > 0 ? height : 0
    }
    private var panels: [ObjectIdentifier: AccordionTabPanel] = [:]
    private var visible: Set<ObjectIdentifier> = []
    private var titles: [OpaqueWindowId: String] = [:]
    private var states: [ObjectIdentifier: (tabs: [AccordionTab], rect: Rect)] = [:]
    private var fetching: Set<ObjectIdentifier> = []
    private var borderEntries: [UInt32: String] = [:]
    private var lastBorderSnapshot: String? = nil
    private var lastBorderSend = Date.distantPast
    private let borderQueue = DispatchQueue(label: "aerospace.jankyborders")

    private func sendBorderSnapshot() {
        let snapshot = borderEntries.keys.sorted().compactMap { borderEntries[$0] }.joined(separator: ";")
        // Retry an unchanged snapshot occasionally in case JankyBorders
        // has restarted independently. The queue preserves focus order.
        guard snapshot != lastBorderSnapshot || Date().timeIntervalSince(lastBorderSend) > 2 else { return }
        lastBorderSnapshot = snapshot
        lastBorderSend = Date()
        guard let executable = ProcessInfo.processInfo.environment["AEROSPACE_BORDERS_EXECUTABLE"] else { return }
        borderQueue.async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["aerospace_tabs=" + snapshot]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            if (try? process.run()) != nil { process.waitUntilExit() }
        }
    }

    func beginLayout() {
        visible.removeAll()
        borderEntries.removeAll()
    }

    func finishLayout() {
        for id in Array(panels.keys) where !visible.contains(id) {
            panels.removeValue(forKey: id)?.close()
            states.removeValue(forKey: id)
        }
        sendBorderSnapshot()
    }

    // Paint the bar during layout. Fetch AX titles separately so a slow app
    // cannot delay the bar, change of focus, or workspace switch.
    func show(_ container: TilingContainer, children: [TreeNode], active: Int, rect: Rect, outline: Rect) {
        let id = ObjectIdentifier(container)
        let representatives = children.enumerated().compactMap { index, child in
            (child.mostRecentWindowRecursive ?? child.anyLeafWindowRecursive).map { (index, $0) }
        }
        let tabs = representatives.map { index, window in
            AccordionTab(id: window.windowId, title: titles[window.windowId] ?? window.app.name ?? "Window", active: index == active)
        }
        guard !tabs.isEmpty else { return }
        visible.insert(id)
        // One native outline per outermost stack. JankyBorders hides every
        // other member's outline, and extends the selected child's border
        // to the actual container rectangle, including the header.
        let allIDs = container.allInhabitedLeafWindowsRecursive.compactMap { window in
            (window as? MacWindow)?.macApp.nativeWindowId(of: window.windowId)
        }
        if allIDs.allSatisfy({ borderEntries[$0] == nil }),
           let front = representatives.first(where: { $0.0 == active })?.1 as? MacWindow,
           let frontID = front.macApp.nativeWindowId(of: front.windowId)
        {
            for wid in allIDs { borderEntries[wid] = "\(wid),-1,0,0,0,0" }
            borderEntries[frontID] = "\(frontID),\(Int(rect.height)),\(outline.minX),\(outline.minY),\(outline.width),\(outline.height)"
        }
        states[id] = (tabs, rect)
        let panel = panels[id] ?? AccordionTabPanel()
        panels[id] = panel
        panel.render(tabs, rect: rect, target: self, action: #selector(selectTab(_:)))

        guard fetching.insert(id).inserted else { return }
        Task.startUnstructured { @MainActor in
            defer { self.fetching.remove(id) }
            for (_, window) in representatives {
                if let title = try? await window.getTitle(.cancellable), !title.isEmpty {
                    self.titles[window.windowId] = title
                }
            }
            guard let state = self.states[id], let panel = self.panels[id] else { return }
            let refreshed = state.tabs.map { tab in
                AccordionTab(id: tab.id, title: self.titles[tab.id] ?? tab.title, active: tab.active)
            }
            panel.render(refreshed, rect: state.rect, target: self, action: #selector(self.selectTab(_:)))
        }
    }

    @objc private func selectTab(_ tab: WindowTab) {
        guard let id = tab.windowID, let token = RunSessionGuard.isServerEnabled else { return }
        Task.startUnstructured { @MainActor in
            try await runLightSession(.globalObserver("accordion-tab"), token) {
                _ = Window.get(byId: id)?.focusWindow()
            }
        }
    }
}
