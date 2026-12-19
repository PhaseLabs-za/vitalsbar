// DiskMonitor.swift — disk vitals module (port of DiskPeek)
// Block gauge in the menu bar, box-drawn stats sheet, live sweep targets
// scanned from cleansweep.sh, one-click purge. Palette consumed from
// Theme.swift; state is text+glyph redundant, never color-only.

import AppKit

final class DiskPanel: NSObject, NSMenuDelegate {
    private(set) var statusItem: NSStatusItem?
    private(set) var menu: NSMenu?
    var blink = false
    var cursor = true

    var lastInfo: DiskInfo?

    // sweep scan state
    let sweepScript = NSHomeDirectory() + "/Library/Application Support/VitalsBar/cleansweep.sh"
    var sweepCache: [(name: String, line: String)] = []
    var sweepScanning = false
    var sweepScannedAt: Date? = nil
    weak var sweepSubmenu: NSMenu?

    // thresholds in GB
    let warnBelow: Double = 25
    let dangerBelow: Double = 10

    // MARK: lifecycle

    /// compact=true: build everything EXCEPT our own status item — the
    /// CompactBar hosts our sheet as a submenu and paints the fragment.
    func install(compact: Bool = false) {
        guard VitalsSettingsStore.enabled("disk") else { return }
        if !compact {
            let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem = si
        }
        buildMenu()
        refresh()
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

    func statusInk(_ info: DiskInfo) -> NSColor {
        let g = info.free / 1e9
        return g < dangerBelow ? inkCrit : g < warnBelow ? inkWarn : inkOK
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
        let col   = statusInk(info)
        let bar   = gauge(frac)
        let cur   = cursor ? "_" : " "

        // critical disks pulse by alternating bright/deep number — a motion
        // cue layered on top of the color cue, never instead of it
        let numCol: NSColor
        if info.free / 1e9 < dangerBelow {
            numCol = blink ? inkCrit : inkCrit.blended(withFraction: 0.45, of: .black) ?? inkCrit
        } else { numCol = col }

        let p = NSMutableParagraphStyle(); p.alignment = .center
        let title = NSMutableAttributedString()
        title.append(attr("[", inkFrame))
        title.append(attr(bar.filled, col))
        title.append(attr(bar.empty, inkFrame))
        title.append(attr("]", inkFrame))
        title.append(attr(" \(gb(info.free))G", numCol))
        title.append(attr(cur, col))

        statusItem?.button?.attributedTitle = title
        statusItem?.button?.toolTip =
            "vitalsbar/disk :: \(gb(info.free))G free / \(gb(info.total))G :: \(Int(frac * 100))%"
    }

    // MARK: menu

    var statsItems: [NSMenuItem] = []
    var sweepParent: NSMenuItem!

    func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self

        let header = NSMenuItem(); header.isEnabled = false; menu.addItem(header); statsItems.append(header)

        for _ in 0..<6 {
            let it = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            it.isEnabled = false               // stat lines are display-only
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

        menu.addItem(DisplayModeToggle.shared.menuItem())
        let quit = NSMenuItem(title: "> exit_vitalsbar",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem?.menu = menu
        self.menu = menu
        rebuildSweepPlaceholder()
    }

    func rebuildStats(_ info: DiskInfo) {
        let used = info.total - info.free
        let frac = max(0, min(1, info.free / info.total))
        let bar  = gauge(1 - frac)   // used portion, inverted perspective in the stats box
        let verdict: (String, NSColor) = info.free / 1e9 < dangerBelow
            ? ("STATUS: CRITICAL ███████ ALERT", inkCrit)
            : info.free / 1e9 < warnBelow
            ? ("STATUS: DEGRADED ░ monitoring", inkWarn)
            : ("STATUS: NOMINAL", inkOK)

        let lines: [(NSAttributedString)] = [
            attr("┌─ DISK ──────────────────┐", inkFrame, phMono(11, .regular)),
            attr("│ vol    macintosh_hd", inkValue, phMono(11, .regular)),
            attr(String(format: "│ used   %@G / %@G  %@", gb(used), gb(info.total), ""), inkValue, phMono(11, .regular)),
            attr("│ used▓  [" + bar.filled + bar.empty + "]", inkGraph, phMono(11, .regular)),
            attr(String(format: "│ free   %.1f%%  (+%@G purgeable)", frac * 100, gb(info.purgeable)), inkValue, phMono(11, .regular)),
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
        sub.delegate = self          // delegate must ride every replacement menu,
        let it = NSMenuItem(title: sweepScanning ? "scanning caches…" : "(scan pending — open again)", // or menuWillOpen staleness checks die
                            action: nil, keyEquivalent: "")
        it.isEnabled = false
        it.attributedTitle = attr(sweepScanning ? "· scanning caches …" : "· scan pending …", inkFrame, phMono(11, .regular))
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

            p.waitUntilExit()
            // Single-owner read: drain fully AFTER exit — no readabilityHandler
            // racing readDataToEndOfFile for the same buffer.
            let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()

            // strip ANSI escapes, parse "[ N] name ....  SIZE (n items)"
            let out = String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "\u{1b}[0;36m", with: "")
                .replacingOccurrences(of: "\u{1b}[0;33m", with: "")
                .replacingOccurrences(of: "\u{1b}[0;32m", with: "")
                .replacingOccurrences(of: "\u{1b}[0;31m", with: "")
                .replacingOccurrences(of: "\u{1b}[2m", with: "")
                .replacingOccurrences(of: "\u{1b}[0m", with: "")

            var found: [(name: String, line: String)] = []
            for raw in out.split(separator: "\n") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("["), let bracketEnd = line.firstIndex(of: "]") else { continue }
                guard let name = parseSweepZoneName(line, after: bracketEnd) else { continue }
                found.append((name, line))
            }
            self.finishSweep(found)
        }
    }

    func finishSweep(_ results: [(name: String, line: String)]) {
        // ALL sweep-state mutation is main-confined (callers may arrive on the
        // scan queue or the Process-error path); menuWillOpen/purgeCategory
        // read these fields on main.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.sweepCache = results
            self.sweepScanning = false
            self.sweepScannedAt = Date()
            self.renderSweepSubmenu()
        }
    }

    func renderSweepSubmenu() {
        let sub = NSMenu()
        sub.delegate = self          // keep the menuWillOpen staleness hook alive
        let head = NSMenuItem(title: "// cache zones — click to purge", action: nil, keyEquivalent: "")
        head.isEnabled = false
        head.attributedTitle = attr("// click a zone to purge it_", inkFrame, phMono(11, .regular))
        sub.addItem(head)

        if sweepCache.isEmpty {
            let e = NSMenuItem(title: "(nothing reclaimable)", action: nil, keyEquivalent: "")
            e.isEnabled = false
            sub.addItem(e)
        }
        for entry in sweepCache {
            let it = NSMenuItem(title: entry.line, action: #selector(purgeCategory(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = entry.name
            it.attributedTitle = attr(entry.line, inkOK, phMono(10.5, .regular))
            sub.addItem(it)
        }
        sweepParent?.submenu = sub
    }

    /// Zone identity is the category NAME, never the scan's positional number:
    /// `--clean-name` re-collects categories, and conditional zones (brew,
    /// iOS DeviceSupport) shift the numbering between scan and click.
    /// Line shape (ANSI already stripped): `[ N] name<pad> size (count items)`.
    func parseSweepZoneName(_ line: String, after bracketEnd: String.Index) -> String? {
        var rest = line[line.index(after: bracketEnd)...]
            .trimmingCharacters(in: .whitespaces)
        // strip the known tail: " 12.3 GiB  (4 items)"
        guard let range = rest.range(of: #"\s[0-9.]+ (B|KiB|MiB|GiB|TiB)\s+\([0-9]+ items\)$"#,
                                     options: .regularExpression) else { return nil }
        rest = rest[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? nil : rest
    }

    @objc func purgeCategory(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        let quoted = name.replacingOccurrences(of: "'", with: "'\\''")
        runInTerminal("'\(sweepScript)' --clean-name '\(quoted)'; echo '[vitalsbar] purge done — ✓'; read 'x?⏎ close' _")
        sweepCache.removeAll(); sweepScannedAt = nil
    }

    // MARK: actions

    @objc func runFullSweep() { runInTerminal("'\(sweepScript)'") }
    @objc func openLog() {
        let log = NSHomeDirectory() + "/Library/Logs/diskpeek/cleanup.log"
        if FileManager.default.fileExists(atPath: log) {
            runInTerminal("tail -n 40 '\(log)' | column -t -s $'\\t'")
        } else {
            runInTerminal("echo '[vitalsbar] log empty — nothing harvested yet'")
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
