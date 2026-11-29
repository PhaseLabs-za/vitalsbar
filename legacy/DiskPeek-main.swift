// DiskPeek — terminal-aesthetic menu-bar disk monitor ("hacker edition")
// Phosphor-green block gauge, blinking cursor, box-drawing menu,
// live sweep targets scanned from cleansweep.sh, one-click purge.

import AppKit

// MARK: - palette (phosphor terminal)

let PH_GREEN  = NSColor(calibratedRed: 0.20, green: 1.00, blue: 0.45, alpha: 1)
let PH_AMBER  = NSColor(calibratedRed: 1.00, green: 0.72, blue: 0.10, alpha: 1)
let PH_RED    = NSColor(calibratedRed: 1.00, green: 0.22, blue: 0.35, alpha: 1)
let PH_DIM    = NSColor(calibratedRed: 0.45, green: 0.80, blue: 0.55, alpha: 0.85)
let PH_GHOST  = NSColor(calibratedRed: 0.30, green: 0.55, blue: 0.38, alpha: 0.9)

func phMono(_ size: CGFloat, _ weight: NSFont.Weight = .bold) -> NSFont {
    NSFont.monospacedSystemFont(ofSize: size, weight: weight)
}

func attr(_ s: String, _ color: NSColor, _ font: NSFont = phMono(11)) -> NSAttributedString {
    NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
}

// MARK: - delegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var tickTimer: Timer?
    var blink = false
    var cursor = true

    var lastInfo: DiskInfo?

    // sweep scan state
    let sweepScript = "/Users/raven/test5/diskpeek/cleansweep.sh"
    var sweepCache: [(num: Int, line: String)] = []
    var sweepScanning = false
    var sweepScannedAt: Date? = nil
    weak var sweepSubmenu: NSMenu?

    // thresholds in GB
    let warnBelow: Double = 25
    let dangerBelow: Double = 10

    // MARK: lifecycle

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildMenu()
        refresh()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.tick()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.refresh() }
    }

    func tick() {
        blink.toggle()
        if blink { cursor.toggle() }
        if let info = lastInfo { paintButton(info) }
    }

    // MARK: disk stats

    struct DiskInfo { let total: Double, free: Double, purgeable: Double }

    func readDisk(_ path: String = "/") -> DiskInfo? {
        let fm = FileManager.default
        guard
            let attrs = try? fm.attributesOfFileSystem(forPath: path),
            let totalNum = attrs[.systemSize] as? NSNumber,
            let freeNum   = attrs[.systemFreeSize] as? NSNumber
        else { return nil }
        let url = URL(fileURLWithPath: path)
        var important: Int64 = 0
        if let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let v = vals.volumeAvailableCapacityForImportantUsage { important = v }
        let total = totalNum.doubleValue, free = freeNum.doubleValue
        return DiskInfo(total: total, free: free, purgeable: max(Double(important) - free, 0))
    }

    func gb(_ bytes: Double) -> String {
        bytes.isNaN || bytes == 0 ? "0" : String(format: "%.1f", bytes / 1_000_000_000)
    }

    // MARK: the gauge

    func statusColor(_ info: DiskInfo) -> NSColor {
        let g = info.free / 1e9
        return g < dangerBelow ? PH_RED : g < warnBelow ? PH_AMBER : PH_GREEN
    }

    /// unicode block gauge, 10 cells
    func gauge(_ frac: Double, cells: Int = 10) -> (filled: String, empty: String) {
        let f = Int((frac * Double(cells)).rounded())
        return (String(repeating: "█", count: max(0, min(cells, f))),
                String(repeating: "░", count: max(0, cells - max(0, min(cells, f)))))
    }

    func refresh() {
        guard let info = readDisk() else { return }
        lastInfo = info
        paintButton(info)
        rebuildStats(info)
    }

    func paintButton(_ info: DiskInfo) {
        let frac  = max(0, min(1, info.free / info.total))
        let col   = statusColor(info)
        let bar   = gauge(frac)
        let cur   = cursor ? "_" : " "

        // critical disks pulse by alternating bright/dim number
        let numCol: NSColor
        if info.free / 1e9 < dangerBelow {
            numCol = blink ? PH_RED : PH_RED.withAlphaComponent(0.55)
        } else { numCol = col }

        let p = NSMutableParagraphStyle(); p.alignment = .center
        let title = NSMutableAttributedString()
        title.append(attr("[", PH_GHOST))
        title.append(attr(bar.filled, col))
        title.append(attr(bar.empty, PH_GHOST))
        title.append(attr("]", PH_GHOST))
        title.append(attr(" \(gb(info.free))G", numCol))
        title.append(attr(cur, col))

        statusItem.button?.attributedTitle = title
        statusItem.button?.toolTip =
            "diskpeek v1.1 :: \(gb(info.free))G free / \(gb(info.total))G :: \(Int(frac * 100))%"
    }

    // MARK: menu

    var statsItems: [NSMenuItem] = []
    var sweepParent: NSMenuItem!
    var logItem: NSMenuItem!

    func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self

        let header = NSMenuItem(); menu.addItem(header); statsItems.append(header)

        for _ in 0..<6 {
            let it = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            menu.addItem(it); statsItems.append(it)
        }
        menu.addItem(.separator())

        sweepParent = NSMenuItem(title: "SWEEP TARGETS ›", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.delegate = self
        sweepParent.submenu = sub
        menu.addItem(sweepParent)

        menu.addItem(.separator())

        let cs = NSMenuItem(title: "> run_full_sweep.sh", action: #selector(runFullSweep), keyEquivalent: "c")
        let slog = NSMenuItem(title: "> tail_cleanup.log", action: #selector(openLog), keyEquivalent: "l")
        let snap = NSMenuItem(title: "> rescan_now", action: #selector(refreshNow), keyEquivalent: "r")
        [cs, slog, snap].forEach { $0.target = self; menu.addItem($0) }

        menu.addItem(.separator())
        let quit = NSMenuItem(title: "> exit_diskpeek", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)

        statusItem.menu = menu
        rebuildSweepPlaceholder()
    }

    func rebuildStats(_ info: DiskInfo) {
        let used = info.total - info.free
        let frac = max(0, min(1, info.free / info.total))
        let bar  = gauge(1 - frac)   // used portion, inverted perspective in the stats box
        let verdict: (String, NSColor) = info.free / 1e9 < dangerBelow
            ? ("STATUS: CRITICAL ███████ ALERT", PH_RED)
            : info.free / 1e9 < warnBelow
            ? ("STATUS: DEGRADED ░ monitoring", PH_AMBER)
            : ("STATUS: NOMINAL", PH_GREEN)

        let lines: [(NSAttributedString)] = [
            attr("┌─ DISKPEEK ──────────────┐", PH_GHOST, phMono(11, .regular)),
            attr("│ vol    macintosh_hd", PH_DIM, phMono(11, .regular)),
            attr(String(format: "│ used   %@G / %@G  %@", gb(used), gb(info.total), ""), PH_DIM, phMono(11, .regular)),
            attr("│ used▓  [" + bar.filled + bar.empty + "]", PH_DIM, phMono(11, .regular)),
            attr(String(format: "│ free   %.1f%%  (+%@G purgeable)", frac * 100, gb(info.purgeable)), PH_DIM, phMono(11, .regular)),
            attr("└─ " + verdict.0, verdict.1, phMono(11, .regular)),
        ]
        for (i, a) in lines.enumerated() { statsItems[i].attributedTitle = a }
    }

    // MARK: sweep submenu

    func menuWillOpen(_ menu: NSMenu) {
        if menu === sweepParent?.submenu {
            if sweepCache.isEmpty || sweepStale() { startSweepScan() }
        }
    }
    func sweepStale() -> Bool {
        guard let t = sweepScannedAt else { return true }
        return Date().timeIntervalSince(t) > 600      // rescan if older than 10 min
    }

    func rebuildSweepPlaceholder() {
        let sub = NSMenu()
        let it = NSMenuItem(title: sweepScanning ? "scanning caches…" : "(scan pending — open again)",
                            action: nil, keyEquivalent: "")
        it.isEnabled = false
        it.attributedTitle = attr(sweepScanning ? "· scanning caches …" : "· scan pending …", PH_GHOST, phMono(11, .regular))
        sub.addItem(it)
        sweepParent?.submenu = sub
    }

    func startSweepScan() {
        guard !sweepScanning else { return }
        guard FileManager.default.isExecutableFile(atPath: sweepScript) else { return }
        sweepScanning = true
        rebuildSweepPlaceholder()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: self.sweepScript)
            p.arguments = ["--scan"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            do { try p.run() } catch { self.finishSweep([]); return }

            var data = Data()
            pipe.fileHandleForReading.readabilityHandler = { h in data.append(h.availableData) }
            p.waitUntilExit()
            pipe.fileHandleForReading.readabilityHandler = nil
            data.append(pipe.fileHandleForReading.readDataToEndOfFile())

            // strip ANSI escapes, parse "[ N] name ....  SIZE (n items)"
            let out = String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "\u{1b}[0;36m", with: "")
                .replacingOccurrences(of: "\u{1b}[0;33m", with: "")
                .replacingOccurrences(of: "\u{1b}[0;32m", with: "")
                .replacingOccurrences(of: "\u{1b}[0;31m", with: "")
                .replacingOccurrences(of: "\u{1b}[2m", with: "")
                .replacingOccurrences(of: "\u{1b}[0m", with: "")

            var found: [(Int, String)] = []
            for raw in out.split(separator: "\n") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("["), let bracketEnd = line.firstIndex(of: "]") else { continue }
                let numStr = line[line.index(after: line.startIndex)..<bracketEnd]
                    .trimmingCharacters(in: CharacterSet(charactersIn: " "))
                guard let num = Int(numStr) else { continue }
                found.append((num, line))
            }
            self.finishSweep(found)
        }
    }

    func finishSweep(_ results: [(num: Int, line: String)]) {
        sweepCache = results
        sweepScanning = false
        sweepScannedAt = Date()
        DispatchQueue.main.async { [weak self] in self?.renderSweepSubmenu() }
    }

    func renderSweepSubmenu() {
        let sub = NSMenu()
        let head = NSMenuItem(title: "// cache zones — click to purge", action: nil, keyEquivalent: "")
        head.isEnabled = false
        head.attributedTitle = attr("// click a zone to purge it_", PH_GHOST, phMono(11, .regular))
        sub.addItem(head)

        if sweepCache.isEmpty {
            let e = NSMenuItem(title: "(nothing reclaimable)", action: nil, keyEquivalent: "")
            e.isEnabled = false
            sub.addItem(e)
        }
        for entry in sweepCache {
            let it = NSMenuItem(title: entry.line, action: #selector(purgeCategory(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = entry.num
            it.attributedTitle = attr(entry.line, PH_GREEN, phMono(10.5, .regular))
            sub.addItem(it)
        }
        sweepParent?.submenu = sub
    }

    @objc func purgeCategory(_ sender: NSMenuItem) {
        guard let n = sender.representedObject as? Int else { return }
        runInTerminal("\(sweepScript) --clean \(n); echo '[diskpeek] purge done — ✓'; read -p '⏎ close' _")
        sweepCache.removeAll(); sweepScannedAt = nil
    }

    // MARK: actions

    @objc func runFullSweep() { runInTerminal(sweepScript) }
    @objc func openLog() {
        let log = NSHomeDirectory() + "/Library/Logs/diskpeek/cleanup.log"
        if FileManager.default.fileExists(atPath: log) {
            runInTerminal("tail -n 40 '\(log)' | column -t -s $'\\t'")
        } else {
            runInTerminal("echo '[diskpeek] log empty — nothing harvested yet'")
        }
    }
    @objc func refreshNow() { refresh() }

    func runInTerminal(_ cmd: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e",
            "tell application \"Terminal\"\nactivate\ndo script \"\(cmd.replacingOccurrences(of: "\"", with: "\\\""))\"\nend tell"]
        try? p.run()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
