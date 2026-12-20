import AppKit
import ServiceManagement

enum Layout: String, CaseIterable {
    case stacked   // upload on top, download below (two small lines)
    case inline    // "↓ 1.2 MB/s  ↑ 80 KB/s" on one line
    case downOnly  // just download

    var title: String {
        switch self {
        case .stacked:  return "Stacked (two lines)"
        case .inline:   return "Single line"
        case .downOnly: return "Download only"
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private let updater = UpdateChecker()

    // Two counter snapshots, swapped each tick so the dictionary storage is reused.
    private var lastCounters: InterfaceCounters = [:]
    private var currentCounters: InterfaceCounters = [:]
    private var lastSampleTime = ProcessInfo.processInfo.systemUptime
    private var sessionTotal = NetCounters(received: 0, sent: 0)
    private var downSpeed: Double = 0
    private var upSpeed: Double = 0

    // Idle pacing: poll slowly while nothing is moving, speed up as soon as traffic appears.
    private static let idleInterval: TimeInterval = 5
    private static let idleSampleThreshold = 3
    private var idleSamples = 0
    private var isSlowedForIdle = false

    /// Rendering is skipped while the screens are asleep; refreshed on wake.
    private var isScreenAsleep = false

    // Last frame drawn and cached render constants, so unchanged frames cost nothing.
    private struct RenderState: Equatable {
        let unit: SpeedUnit
        let layout: Layout
        let down: String
        let up: String
        let totalDown: String
        let totalUp: String
    }
    private struct RenderStyleKey: Hashable {
        let fontSize: CGFloat
        let weight: CGFloat
    }
    private struct RenderStyle {
        let font: NSFont
        let attrs: [NSAttributedString.Key: Any]
        let baseColumnWidth: CGFloat
    }
    private var lastRendered: RenderState?
    private var renderStyles: [RenderStyleKey: RenderStyle] = [:]

    // Menu items updated live while the menu is open
    private let downItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let upItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let totalItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")

    // MARK: Settings (persisted in UserDefaults)

    private let defaults = UserDefaults.standard

    private var unit: SpeedUnit {
        get { SpeedUnit(rawValue: defaults.string(forKey: "unit") ?? "") ?? .bytes }
        set { defaults.set(newValue.rawValue, forKey: "unit"); refreshDisplay() }
    }

    private var layout: Layout {
        get { Layout(rawValue: defaults.string(forKey: "layout") ?? "") ?? .stacked }
        set { defaults.set(newValue.rawValue, forKey: "layout"); refreshDisplay() }
    }

    private var interval: TimeInterval {
        get { let v = defaults.double(forKey: "interval"); return v > 0 ? v : 1 }
        set { defaults.set(newValue, forKey: "interval"); idleSamples = 0; isSlowedForIdle = false; startTimer() }
    }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Remembers where the user ⌘-dragged the icon in the menu bar.
        statusItem.autosaveName = "NetMeterStatusItem"
        statusItem.button?.imagePosition = .imageOnly

        let menu = NSMenu()
        menu.autoenablesItems = false // respect each item's isEnabled
        menu.delegate = self
        statusItem.menu = menu

        _ = NetworkMonitor.readCounters(into: &lastCounters)
        lastSampleTime = ProcessInfo.processInfo.systemUptime

        refreshDisplay()
        startTimer()
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(screenDidSleep),
                              name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screenDidWake),
                              name: NSWorkspace.screensDidWakeNotification, object: nil)
        enableLaunchAtLoginOnFirstRun()
    }

    @objc private func screenDidSleep() { isScreenAsleep = true }

    @objc private func screenDidWake() {
        isScreenAsleep = false
        refreshDisplay()
    }

    private func startTimer() {
        timer?.invalidate()
        let effective = isSlowedForIdle ? max(interval, Self.idleInterval) : interval
        let t = Timer(timeInterval: effective, repeats: true) { [weak self] _ in self?.sample() }
        t.tolerance = max(0.05, effective * 0.1) // let the system coalesce wakeups
        RunLoop.main.add(t, forMode: .common) // keep ticking while the menu is open
        timer = t
    }

    private func sample() {
        guard NetworkMonitor.readCounters(into: &currentCounters) else { return }
        let time = ProcessInfo.processInfo.systemUptime
        let elapsed = time - lastSampleTime

        var moved = NetCounters(received: 0, sent: 0)
        if elapsed > 0 {
            moved = currentCounters.delta(since: lastCounters)
            downSpeed = Double(moved.received) / elapsed
            upSpeed = Double(moved.sent) / elapsed
            sessionTotal.received &+= moved.received
            sessionTotal.sent &+= moved.sent
        }
        swap(&lastCounters, &currentCounters)
        lastSampleTime = time

        updateIdlePacing(hadTraffic: moved.received > 0 || moved.sent > 0)
        refreshDisplay()
    }

    /// Drops to a slow poll after a few quiet samples and snaps back to the
    /// user's interval as soon as any traffic shows up.
    private func updateIdlePacing(hadTraffic: Bool) {
        if hadTraffic {
            idleSamples = 0
            if isSlowedForIdle {
                isSlowedForIdle = false
                startTimer()
            }
        } else {
            idleSamples += 1
            if !isSlowedForIdle, idleSamples >= Self.idleSampleThreshold {
                isSlowedForIdle = true
                startTimer()
            }
        }
    }

    // MARK: Menu bar rendering

    private func refreshDisplay() {
        guard let button = statusItem?.button, !isScreenAsleep else { return }
        let unit = self.unit
        let layout = self.layout
        let downText = SpeedFormatter.speed(downSpeed, unit: unit)
        let upText = SpeedFormatter.speed(upSpeed, unit: unit)
        let totalDown = SpeedFormatter.total(sessionTotal.received)
        let totalUp = SpeedFormatter.total(sessionTotal.sent)

        // Nothing changed since the last frame: skip re-rendering and re-laying out.
        let state = RenderState(unit: unit, layout: layout, down: downText, up: upText,
                                totalDown: totalDown, totalUp: totalUp)
        guard state != lastRendered else { return }
        lastRendered = state

        // Arrows go at the END so they stay pinned to the right edge of each
        // fixed-width column; only the numbers move as the speed changes.
        let down = downText + " ↓"
        let up = upText + " ↑"

        switch layout {
        case .stacked:  button.image = render(rows: [[up], [down]], fontSize: 9.5, weight: .medium)
        case .inline:   button.image = render(rows: [[down, up]], fontSize: 12, weight: .regular)
        case .downOnly: button.image = render(rows: [[down]], fontSize: 12, weight: .regular)
        }
        button.toolTip = "Download: \(downText)\nUpload: \(upText)"

        downItem.title = "Download:  " + downText
        upItem.title = "Upload:      " + upText
        totalItem.title = "Since launch:  ↓ \(totalDown)  ↑ \(totalUp)"
    }

    /// Draws text as a grid of fixed-width, right-aligned columns.
    /// The column width comes from the widest possible value, so the image
    /// size and the arrow positions never change as the numbers do.
    private func render(rows: [[String]], fontSize: CGFloat, weight: NSFont.Weight) -> NSImage {
        let style = renderStyle(fontSize: fontSize, weight: weight)
        let rowWidth = rows.flatMap { $0 }
            .map { ceil(($0 as NSString).size(withAttributes: style.attrs).width) }
            .max() ?? 0
        let columnWidth = max(style.baseColumnWidth, rowWidth)
        let gap: CGFloat = 8
        let columns = CGFloat(rows.map(\.count).max() ?? 1)
        let w = columnWidth * columns + gap * (columns - 1)
        let h: CGFloat = 22
        let lineHeight = ceil(style.font.ascender - style.font.descender)
        let rowStep = rows.count > 1 ? min(lineHeight, h / CGFloat(rows.count)) : lineHeight
        let top = (h - rowStep * CGFloat(rows.count - 1) - lineHeight) / 2

        let image = NSImage(size: NSSize(width: w, height: h), flipped: true) { _ in
            for (r, row) in rows.enumerated() {
                for (c, text) in row.enumerated() {
                    let x = CGFloat(c) * (columnWidth + gap)
                    let y = top + CGFloat(r) * rowStep
                    (text as NSString).draw(in: NSRect(x: x, y: y, width: columnWidth, height: lineHeight),
                                            withAttributes: style.attrs)
                }
            }
            return true
        }
        image.isTemplate = true // auto-adapts to light/dark menu bar
        return image
    }

    /// Font, attributes and baseline column width depend only on
    /// (font size, weight), so build them once and reuse them.
    private func renderStyle(fontSize: CGFloat, weight: NSFont.Weight) -> RenderStyle {
        let key = RenderStyleKey(fontSize: fontSize, weight: weight.rawValue)
        if let cached = renderStyles[key] { return cached }

        let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: weight)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph,
                                                    .foregroundColor: NSColor.black]

        // Every speed text is at most 3 digits (or d.d) plus a label from
        // speedLabels; covering both units keeps the column width fixed.
        let widest = SpeedUnit.allCases.flatMap { unit in
            unit.speedLabels.flatMap { ["888 \($0) ↓", "888 \($0) ↑"] }
        }
        let width = ceil(widest.map { ($0 as NSString).size(withAttributes: attrs).width }.max() ?? 0)
        let style = RenderStyle(font: font, attrs: attrs, baseColumnWidth: width)
        renderStyles[key] = style
        return style
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        refreshDisplay()

        for item in [downItem, upItem, totalItem] {
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(.separator())

        menu.addItem(submenu("Units", SpeedUnit.allCases.map { u in
            (u.title, u == unit, { [weak self] in self?.unit = u })
        }))
        menu.addItem(submenu("Layout", Layout.allCases.map { l in
            (l.title, l == layout, { [weak self] in self?.layout = l })
        }))
        menu.addItem(submenu("Update Every", [0.5, 1, 2, 5].map { s in
            (s == 0.5 ? "0.5 seconds" : "\(Int(s)) second\(s == 1 ? "" : "s")", s == interval,
             { [weak self] in self?.interval = s })
        }))

        let login = ActionItem(title: "Launch at Login") { [weak self] in self?.toggleLaunchAtLogin() }
        login.state = launchAtLoginIsOn ? .on : .off
        if SMAppService.mainApp.status == .requiresApproval {
            login.title = "Launch at Login (approve in System Settings)"
        }
        menu.addItem(login)

        let update = ActionItem(title: updater.isChecking ? "Checking for Updates…" : "Check for Updates…") {
            [weak self] in self?.updater.check()
        }
        update.isEnabled = !updater.isChecking
        menu.addItem(update)

        menu.addItem(.separator())
        let tip = NSMenuItem(title: "Tip: hold ⌘ and drag to move this icon", action: nil, keyEquivalent: "")
        tip.isEnabled = false
        menu.addItem(tip)
        menu.addItem(ActionItem(title: "Quit NetMeter", key: "q") { NSApp.terminate(nil) })
    }

    private func submenu(_ title: String, _ options: [(String, Bool, () -> Void)]) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (name, selected, action) in options {
            let item = ActionItem(title: name, handler: action)
            item.state = selected ? .on : .off
            sub.addItem(item)
        }
        parent.submenu = sub
        return parent
    }

    /// True for installed copies (in /Applications or ~/Applications), so a
    /// development build run from the project folder never registers itself.
    private var isInstalled: Bool {
        let path = Bundle.main.bundlePath
        return path.hasPrefix("/Applications/") || path.hasPrefix(NSHomeDirectory() + "/Applications/")
    }

    private var launchAtLoginIsOn: Bool {
        let status = SMAppService.mainApp.status
        return status == .enabled || status == .requiresApproval
    }

    /// On the first run of an installed copy, start NetMeter at every login
    /// automatically. After that the user's choice in the menu is respected.
    private func enableLaunchAtLoginOnFirstRun() {
        guard isInstalled, !defaults.bool(forKey: "launchAtLoginConfigured") else { return }
        if !launchAtLoginIsOn { try? SMAppService.mainApp.register() }
        if launchAtLoginIsOn { defaults.set(true, forKey: "launchAtLoginConfigured") } // else retry next launch
    }

    private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if launchAtLoginIsOn {
                try service.unregister()
            } else {
                try service.register()
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems() // let the user approve it
                }
            }
            defaults.set(true, forKey: "launchAtLoginConfigured")
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't change Launch at Login"
            alert.informativeText = "\(error.localizedDescription)\n\nTip: move NetMeter.app into your Applications folder first."
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }
}

/// NSMenuItem that runs a closure when clicked.
final class ActionItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, key: String = "", handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func run() { handler() }
}
