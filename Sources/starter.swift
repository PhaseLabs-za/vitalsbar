// starter.swift — VitalsBar companion launcher (keeps a fork alive)
// The main app is LSUIElement: no Dock icon, and when it's quit there is
// no UI anywhere to bring it back short of launchctl. This companion runs
// under its OWN KeepAlive LaunchAgent so its icon is effectively immortal:
//
//   ⏻ ● vitalsbar running     (green dot; items enabled)
//   ⏻ ○ vitalsbar stopped     (amber dot; start/restart armed)
//
// On launch it auto-starts the main app if not running (heals the
// login-window race where agents load before the GUI session settles).

import AppKit

let MAIN_BUNDLE_ID = "local.raven.vitalsbar"
let MAIN_APP_PATH = "/Applications/VitalsBar.app"

final class StarterPanel: NSObject, NSMenuDelegate {
    private(set) var statusItem: NSStatusItem?
    var statusLine: NSMenuItem?
    var startItem: NSMenuItem?
    var restartItem: NSMenuItem?
    var flipItem: NSMenuItem?

    func install() {
        let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = si

        let menu = NSMenu()
        menu.delegate = self

        let line = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        line.isEnabled = false
        menu.addItem(line)
        statusLine = line

        let start = NSMenuItem(title: "> start_vitalsbar", action: #selector(startMain), keyEquivalent: "s")
        start.target = self
        let restart = NSMenuItem(title: "> restart_vitalsbar", action: #selector(restartMain), keyEquivalent: "r")
        restart.target = self
        menu.addItem(start); menu.addItem(restart)
        startItem = start; restartItem = restart

        // display-mode flip lives here, under the power controls: this menu
        // is reachable in BOTH modes and even while the main app is stopped.
        // Flipping rewrites settings.json, then bounces the MAIN app — its
        // LaunchAgent KeepAlive relaunches it obeying the new mode.
        let flip = NSMenuItem(title: "", action: #selector(toggleDisplay), keyEquivalent: "x")
        flip.target = self
        menu.addItem(flip)
        flipItem = flip

        // per-widget activation matrix — same bounce-to-apply contract.
        // A submenu keeps the top level to three actionable rows.
        let widgetsItem = NSMenuItem(title: "> widgets ▸", action: nil, keyEquivalent: "")
        let widgetsMenu = NSMenu()
        widgetsMenu.delegate = self            // re-glyph on every open
        for w in VitalsSettingsStore.widgetIDs {
            let it = NSMenuItem(title: w.label, action: #selector(toggleWidget(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = w.id
            widgetsMenu.addItem(it)
        }
        widgetsItem.submenu = widgetsMenu
        menu.addItem(widgetsItem)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "> quit_starter (relaunches via agent)",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        statusItem?.menu = menu
        refreshIcon()
        healIfNeeded()                       // auto-start on launch if dead
        // watchdog heartbeat: every 5 s re-check and revive if the main app
        // vanished outside launchd's protection (manual unload, crash loop…)
        Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            guard let self, !self.mainRunning() else { return }
            self.startMain()
        }
    }

    // MARK: state

    func mainRunning() -> Bool {
        NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier == MAIN_BUNDLE_ID && !$0.isTerminated
        }
    }

    func healIfNeeded() {
        if !mainRunning() { startMain() }
    }

    // MARK: paint

    func refreshIcon() {
        let running = mainRunning()
        let dot = running ? "●" : "○"
        let ink = running ? inkOK : inkWarn
        let title = NSMutableAttributedString()
        title.append(attr("⏻ ", inkFrame))
        title.append(attr(dot, ink))
        title.append(attr(" vb_", blinkIcon() ? ink : ink.withAlphaComponent(0.25)))
        statusItem?.button?.attributedTitle = title
        statusItem?.button?.toolTip = running
            ? "vitalsbar/starter :: running"
            : "vitalsbar/starter :: STOPPED — click to revive"
    }

    /// tiny life-sign: cursor breathes while running (steady while stopped —
    /// no motion when something's wrong, motion ≠ state here)
    func blinkIcon() -> Bool {
        Int(Date().timeIntervalSince1970) % 2 == 0
    }

    // MARK: NSMenuDelegate — refresh the sheet each open

    func menuWillOpen(_ menu: NSMenu) {
        let running = mainRunning()
        statusLine?.attributedTitle = attr(
            running ? "● vitalsbar — running" : "○ vitalsbar — STOPPED",
            running ? inkOK : inkWarn, phMono(11, .regular))
        startItem?.isEnabled = !running
        restartItem?.isEnabled = running
        flipItem?.attributedTitle = attr(
            VitalsSettingsStore.load().compact
                ? "> expand_organs (restarts vb)"
                : "> compact_organs (restarts vb)",
            inkValue, phMono(11, .regular))
        if menu !== statusItem?.menu {
            // the widgets submenu: refresh ◉/○ state per row
            let on = VitalsSettingsStore.load().widgets
            for item in menu.items {
                guard let id = item.representedObject as? String else { continue }
                let isEnabled = on[id] ?? true
                item.attributedTitle = attr(
                    (isEnabled ? "◉ " : "○ ") + item.title,
                    isEnabled ? inkOK : inkFrame, phMono(11, .regular))
            }
        }
        refreshIcon()
    }

    /// widget toggle from the starter menu: flip the flag, bounce the main
    /// app so it re-reads settings at launch
    @objc func toggleWidget(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        VitalsSettingsStore.toggleWidget(id)
        restartMain()
    }

    // MARK: actions

    @objc func startMain() {
        guard !mainRunning() else { return }
        NSWorkspace.shared.openApplication(
            at: URL(fileURLWithPath: MAIN_APP_PATH), configuration: .init())
        // give the process a beat, then repaint the dot
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.refreshIcon()
        }
    }

    @objc func restartMain() {
        if let app = NSWorkspace.shared.runningApplications.first(where: {
            $0.bundleIdentifier == MAIN_BUNDLE_ID }) {
            app.terminate()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.startMain()
        }
    }

    /// flip compact ↔ expanded, then bounce the main app (its agent brings
    /// it back obeying the flipped settings.json). Works even when stopped —
    /// startMain() below revives it directly in the new mode.
    @objc func toggleDisplay() {
        VitalsSettingsStore.toggleCompact()
        restartMain()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.refreshIcon()
        }
    }
}

let app = NSApplication.shared
let delegate = StarterPanel()
NSApp.setActivationPolicy(.accessory)
delegate.install()
app.run()
