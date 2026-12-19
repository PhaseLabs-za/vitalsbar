// CompactBar.swift — single-item mode + settings store (sixth organ holder)
// When settings.json has {"compact": true}, all five vitals collapse into ONE
// menu-bar item: fragments per organ separated by ▏, trailing cursor colored
// by the WORST organ state, and each organ's full stat sheet reachable as a
// submenu (panels keep rebuilding their sheets; they just stop owning their
// own status items). Toggle flips the JSON and quits — LaunchAgent KeepAlive
// relaunches in the new mode within a beat.

import AppKit

// MARK: - display-mode toggle (shared target for every menu, both modes)

/// One target/serve pair used by all six menus: the five organ sheets
/// (expanded mode) and the compact root menu. Title reflects the direction
/// of travel; flipping rewrites settings.json and quits — KeepAlive
/// relaunches into the other mode within a beat.
final class DisplayModeToggle: NSObject {
    static let shared = DisplayModeToggle()

    func menuItem() -> NSMenuItem {
        let compact = VitalsSettingsStore.load().compact
        let it = NSMenuItem(
            title: compact ? "> expand_organs (relaunch)" : "> compact_organs (relaunch)",
            action: #selector(toggle), keyEquivalent: "x")
        it.target = self
        return it
    }

    @objc func toggle() {
        var s = VitalsSettingsStore.load()
        s.compact.toggle()
        VitalsSettingsStore.write(s)
        NSApp.terminate(nil)
    }
}

// MARK: - compact bar

final class CompactBar: NSObject {
    private(set) var statusItem: NSStatusItem?
    var blink = false

    weak var disk: DiskPanel?
    weak var net: NetPanel?
    weak var credit: CreditPanel?
    weak var battery: BatteryPanel?
    weak var memory: MemoryPanel?
    weak var cost: CostPanel?

    func install(disk: DiskPanel, net: NetPanel, credit: CreditPanel,
                 battery: BatteryPanel, memory: MemoryPanel, cost: CostPanel) {
        self.disk = disk; self.net = net; self.credit = credit
        self.battery = battery; self.memory = memory; self.cost = cost
        let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = si
        buildMenu()
        tick()                                    // first paint
    }

    /// 1 Hz: re-compose fragments from the panels' freshly ticked state.
    func tick() {
        blink.toggle()
        compose()
    }

    // MARK: composition

    func compose() {
        let title = NSMutableAttributedString()
        var worst: NSColor = inkOK
        var first = true

        func seg(_ frag: NSAttributedString?, ink: NSColor) {
            guard let frag else { return }
            if !first { title.append(attr(" ▏ ", inkFrame)) }   // breathing room
            title.append(frag)
            worst = worse(worst, ink)
            first = false
        }

        seg(diskFragment(), ink: disk.map { diskInk($0) } ?? inkFrame)
        seg(netFragment(),  ink: net.map { netInk($0) } ?? inkFrame)
        seg(creditFragment(), ink: credit.map { creditInk($0) } ?? inkFrame)
        seg(batteryFragment(), ink: battery.map { batteryInk($0) } ?? inkFrame)
        seg(memoryFragment(), ink: memory.map { memInk($0) } ?? inkFrame)
        seg(costFragment(), ink: cost.map { costInk($0) } ?? inkFrame)

        let cur: NSColor = blink ? worst : worst.withAlphaComponent(0.25)
        title.append(attr("_", cur))
        statusItem?.button?.attributedTitle = title
        statusItem?.button?.toolTip = "vitalsbar/compact :: 5 organs in one item"
    }

    /// crude perceptual rank: crit > warn > ok/frame
    func worse(_ a: NSColor, _ b: NSColor) -> NSColor {
        func rank(_ c: NSColor) -> Int {
            if c === inkCrit || c.isEqual(inkCrit) { return 3 }
            if c === inkWarn || c.isEqual(inkWarn) { return 2 }
            if c === inkOK   || c.isEqual(inkOK)   { return 1 }
            return 0
        }
        return rank(a) >= rank(b) ? a : b
    }

    // MARK: fragments (each panel's own paint idiom, condensed)

    func diskInk(_ d: DiskPanel) -> NSColor {
        guard let i = d.lastInfo else { return inkFrame }
        let g = i.free / 1e9
        return g < d.dangerBelow ? inkCrit : g < d.warnBelow ? inkWarn : inkOK
    }
    func diskFragment() -> NSAttributedString? {
        guard let d = disk, let i = d.lastInfo,
              VitalsSettingsStore.enabled("disk") else { return nil }
        let frac = max(0, min(1, i.free / i.total))
        let f = Int((frac * 10).rounded())
        let t = NSMutableAttributedString()
        t.append(attr("[", inkFrame))
        t.append(attr(String(repeating: "█", count: f), diskInk(d)))
        t.append(attr(String(repeating: "░", count: 10 - f), inkFrame))
        t.append(attr("]", inkFrame))
        t.append(attr("\(d.gb(i.free))G", diskInk(d)))
        return t
    }

    func netInk(_ n: NetPanel) -> NSColor {
        let hot = max(n.rxHist.last ?? 0, n.txHist.last ?? 0)
        return hot > n.redAbove ? inkCrit : hot > n.amberAbove ? inkWarn : inkOK
    }
    func netFragment() -> NSAttributedString? {
        guard let netPanel = net, VitalsSettingsStore.enabled("net") else { return nil }
        let dl = (netPanel.rxHist.last ?? 0), ul = (netPanel.txHist.last ?? 0)
        guard dl > 0 || ul > 0 || !netPanel.rxHist.isEmpty else { return nil }
        let ink = netInk(netPanel)
        let t = NSMutableAttributedString()
        t.append(attr("▼", ink))
        t.append(attr(compactRate(dl), ink))
        t.append(attr(" ▲", ink))
        t.append(attr(compactRate(ul), ink))
        t.append(attr(" " + miniSpark(netPanel.rxHist, netPanel.txHist), inkGraph))
        return t
    }
    /// un-pad the shared rate() — compact dislikes leading spaces
    func compactRate(_ bps: Double) -> String {
        rate(bps).replacingOccurrences(of: " ", with: "")
    }
    /// interleaved 8-cell spark: down/up samples alternate so one trend reads
    func miniSpark(_ rx: [Double], _ tx: [Double]) -> String {
        let BLK8: [Character] = ["▁","▂","▃","▄","▅","▆","▇","█"]
        let tailRX = Array(rx.suffix(8)), tailTX = Array(tx.suffix(8))
        let peak = max((tailRX + tailTX).max() ?? 0, 1024)
        var out = ""
        for i in 0..<4 {
            for s in [tailRX, tailTX] {
                guard i < s.count else { out.append("▁"); continue }
                out.append(BLK8[min(7, Int((s[i] / peak) * 7))])
            }
        }
        return out
    }

    func creditInk(_ c: CreditPanel) -> NSColor {
        guard let b = c.aggregated() else { return inkFrame }
        return c.statusInk(b)
    }
    func creditFragment() -> NSAttributedString? {
        guard let c = credit, VitalsSettingsStore.enabled("credits") else { return nil }
        let t = NSMutableAttributedString()
        guard let b = c.aggregated() else {
            t.append(attr("❖ setup", inkFrame))
            return t
        }
        let ink = creditInk(c)
        t.append(attr("❖", ink))
        if c.balances.count > 1 { t.append(attr(String(b.name.prefix(2)), inkFrame)) }
        t.append(attr("$", ink))
        t.append(attr(String(format: "%.0f", b.remaining), ink))
        // runway rides along once it is a warning — compact has no room for a
        // word, so the ▸ glyph and the ink tier carry it
        if let hours = c.estimates[b.name]?.runwayHours,
           c.estimates[b.name]?.confidence != .learning,
           c.dryTier(b.name)?.ink !== inkOK {
            t.append(attr("▸", inkFrame))
            t.append(attr(compactRunway(hours), ink))
        }
        return t
    }

    func compactRunway(_ hours: Double) -> String {
        if hours * 60 < 60 { return String(format: "%.0fm", max(hours * 60, 1)) }
        if hours < 48 { return String(format: "%.0fh", hours) }
        return String(format: "%.0fd", hours / 24)
    }

    func batteryInk(_ b: BatteryPanel) -> NSColor {
        guard let i = b.last else { return inkFrame }
        return b.statusInk(i)
    }
    func batteryFragment() -> NSAttributedString? {
        guard let b = battery, let i = b.last,
              VitalsSettingsStore.enabled("battery") else { return nil }
        let ink = batteryInk(b)
        let t = NSMutableAttributedString()
        t.append(attr("▮\(i.percent)%", ink))
        if i.charging { t.append(attr("⚡", inkWarn)) }
        return t
    }

    func memInk(_ m: MemoryPanel) -> NSColor {
        guard let i = m.last else { return inkFrame }
        return m.statusInk(i)
    }

    func costInk(_ c: CostPanel) -> NSColor {
        guard let a = c.aggregated() else { return inkFrame }
        return c.ink(a.mtdUSD)
    }
    func costFragment() -> NSAttributedString? {
        guard let c = cost, !c.dormant,
              VitalsSettingsStore.enabled("cost_railway") || VitalsSettingsStore.enabled("cost_aws"),
              let a = c.aggregated() else { return nil }
        let ink = costInk(c)
        let t = NSMutableAttributedString()
        t.append(attr("Σ$", ink))
        t.append(attr(String(format: "%.2f", a.mtdUSD), ink))
        return t
    }
    func memoryFragment() -> NSAttributedString? {
        guard let m = memory, let i = m.last,
              VitalsSettingsStore.enabled("memory") else { return nil }
        let ink = memInk(m)
        let f = Int((i.usedFrac * 5).rounded())          // 5 cells, compact
        let t = NSMutableAttributedString()
        t.append(attr("▥", inkFrame))
        t.append(attr(String(repeating: "█", count: f) + String(repeating: "░", count: 5 - f), ink))
        t.append(attr(String(format: "%.1fG", i.usedGB), ink))
        return t
    }

    // MARK: menu — each organ's full sheet hangs off as a submenu

    func buildMenu() {
        let menu = NSMenu()

        func organ(_ name: String, panel: NSObject?, key: String) {
            guard let p = panel else { return }
            let sel = NSSelectorFromString("menu")
            guard p.responds(to: sel), let m = p.perform(sel)?.takeUnretainedValue() as? NSMenu else { return }
            let it = NSMenuItem(title: name, action: nil, keyEquivalent: key)
            it.submenu = m
            menu.addItem(it)
        }
        organ("> disk_sheet", panel: disk, key: "1")
        organ("> net_sheet", panel: net, key: "2")
        organ("> credits_sheet", panel: credit, key: "3")
        organ("> power_sheet", panel: battery, key: "4")
        organ("> memory_sheet", panel: memory, key: "5")
        if let c = cost, !c.dormant {
            organ("> cost_sheet", panel: c, key: "6")
        }
        menu.addItem(.separator())

        menu.addItem(DisplayModeToggle.shared.menuItem())
        let quit = NSMenuItem(title: "> exit_vitalsbar",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem?.menu = menu
    }

    /// flips settings.json; KeepAlive relaunch applies it within a beat
    @objc func toggleCompact() {
        var s = VitalsSettingsStore.load()
        s.compact.toggle()
        VitalsSettingsStore.write(s)
        NSApp.terminate(nil)
    }
}
