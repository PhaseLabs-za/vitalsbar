// NetMonitor.swift — network vitals module (port of NetPulse)
// Sparklines of ▼download ▲upload sampled 1×/s from the kernel's route
// table via sysctl(NET_RT_IFLIST2) — no subprocesses, byte counters from
// if_data64, deltas → rates, session peaks, box-drawn stat block.
// Palette consumed from Theme.swift; a single shared cursor idiom.

import AppKit
import Darwin

// MARK: - kernel counters

let NET_RT_IFLIST2: Int32 = 6   // sys/socket.h flag for "interface list with addresses" (NOT 0x12 — that's RTM_IFINFO2)
let RTM_IFINFO2: u_char = 0x12

struct IfaceCounters { let rx: UInt64, tx: UInt64 }

/// Walk the kernel's interface list once; per-interface lifetime byte counters.
func readCounters() -> [String: IfaceCounters] {
    var mib: [Int32] = [CTL_NET, AF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
    var len: Int = 0
    guard sysctl(&mib, 6, nil, &len, nil, 0) == 0, len > 0 else { return [:] }
    var buf = [UInt8](repeating: 0, count: len)
    guard sysctl(&mib, 6, &buf, &len, nil, 0) == 0 else { return [:] }

    var result: [String: IfaceCounters] = [:]
    buf.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        var off = 0
        while off + 4 <= len {
            // every rt_msghdr begins with {msglen, version, type}
            let hdr = raw.load(fromByteOffset: off, as: rt_msghdr.self)
            guard Int(hdr.rtm_msglen) > 0 else { break }
            if hdr.rtm_type == RTM_IFINFO2,
               Int(hdr.rtm_msglen) >= MemoryLayout<if_msghdr2>.size {
                let msg = raw.loadUnaligned(fromByteOffset: off, as: if_msghdr2.self)
                let d = msg.ifm_data
                var nameBuf = [CChar](repeating: 0, count: 128)
                let idx = UInt32(msg.ifm_index)
                let ok = nameBuf.withUnsafeMutableBufferPointer { bp in
                    if_indextoname(idx, bp.baseAddress!) != nil
                }
                let name = ok ? String(cString: nameBuf) : "if\(idx)"
                result[name] = IfaceCounters(rx: d.ifi_ibytes, tx: d.ifi_obytes)
            }
            off += Int(hdr.rtm_msglen)
        }
    }
    return result
}

// MARK: - formatting

let BLK: [Character] = ["▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]

func sparkBlock(_ hist: [Double], cells: Int = 10) -> String {
    let tail = hist.suffix(cells)
    guard !tail.isEmpty else { return String(repeating: "▁", count: cells) }
    let peak = max(tail.max() ?? 0, 1024)          // ≥1 KB/s floor: idle ≠ flat-blank
    let drawn = tail.map {
        BLK[min(BLK.count - 1, Int(($0 / peak) * Double(BLK.count - 1)))]
    }
    return String(drawn + Array(repeating: "▁", count: max(0, cells - drawn.count)))
}

func rate(_ bytesPerSec: Double) -> String {
    let kb = bytesPerSec / 1024
    if kb < 1    { return "idle " }
    if kb < 1024 { return String(format: "%5.0fK/s", kb) }
    let mb = kb / 1024
    if mb < 100  { return String(format: "%4.1fM/s", mb) }   // ≤ 7 chars: "99.9M/s"
    return String(format: "%5.0fM/s", mb)                    // ≥ 100 M/s: " 125M/s"
}

func vol(_ b: Double) -> String {
    if b >= 1_000_000_000 { return String(format: "%.1fG", b / 1_000_000_000) }
    if b >= 1_000_000     { return String(format: "%.0fM", b / 1_000_000) }
    return String(format: "%.0fK", b / 1_000)
}

func wrapDelta(_ now: UInt64, _ prev: UInt64) -> UInt64 {
    now >= prev ? now - prev : now            // counter wrapped around reboot/reset
}

func pad(_ s: String, _ n: Int) -> String {
    s.count >= n ? String(s.prefix(n)) : s + String(repeating: " ", count: n - s.count)
}

// MARK: - panel

final class NetPanel: NSObject {
    private(set) var statusItem: NSStatusItem?
    private(set) var menu: NSMenu?
    var blink = false

    var rxHist: [Double] = []                  // 1 Hz ring, 60 s
    var txHist: [Double] = []
    var lastCounters: [String: IfaceCounters] = [:]
    var lastStamp = Date()

    var sessionRx: Double = 0
    var sessionTx: Double = 0
    var peakRx: Double = 0
    var peakTx: Double = 0
    var paused = false

    let amberAbove = 20.0 * 1024 * 1024        // 20 MB/s
    let redAbove   = 60.0 * 1024 * 1024        // 60 MB/s

    var statLines: [NSMenuItem] = []

    func install(compact: Bool = false) {
        guard VitalsSettingsStore.enabled("net") else { return }
        if !compact {
            let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem = si
        }
        buildMenu()
        lastStamp = Date()
        refresh()
    }

    // MARK: sampling

    func refresh() {
        guard !paused else { paintPaused(); return }
        let now = Date()
        var dt = now.timeIntervalSince(lastStamp)
        lastStamp = now
        dt = min(max(dt, 0.05), 5.0)

        let all = readCounters()
        let counters = all.filter { $0.key.hasPrefix("en") }   // skip awdl/bridge/utun/lo0

        var drx = 0.0, dtx = 0.0
        if !lastCounters.isEmpty {
            for (name, c) in counters {
                if let prev = lastCounters[name] {
                    drx += Double(wrapDelta(c.rx, prev.rx)) / dt
                    dtx += Double(wrapDelta(c.tx, prev.tx)) / dt
                }
            }
        }
        lastCounters = counters
        sessionRx += drx; sessionTx += dtx
        peakRx = max(peakRx, drx); peakTx = max(peakTx, dtx)
        rxHist.append(drx); txHist.append(dtx)
        if rxHist.count > 60 { rxHist.removeFirst(rxHist.count - 60) }
        if txHist.count > 60 { txHist.removeFirst(txHist.count - 60) }

        paint(counters, drx: drx, dtx: dtx)
    }

    // MARK: paint

    func lineInk(drx: Double, dtx: Double) -> NSColor {
        let hot = max(drx, dtx)
        return hot > redAbove ? inkCrit : hot > amberAbove ? inkWarn : inkOK
    }

    func paint(_ counters: [String: IfaceCounters], drx: Double, dtx: Double) {
        let col = lineInk(drx: drx, dtx: dtx)
        // Anti-flicker: the status bar trims trailing whitespace, so any
        // space↔glyph swap changes item width every tick and shifts neighbors.
        // Cursor therefore stays "_" permanently and only its COLOR blinks.
        let curColor = blink ? col : col.withAlphaComponent(0.25)

        let title = NSMutableAttributedString()
        title.append(attr("▼", col))
        title.append(attr(" " + pad(rate(drx), 7), col))
        title.append(attr("  ▲", col))
        title.append(attr(" " + pad(rate(dtx), 7), col))
        title.append(attr(" ▏", inkFrame))
        title.append(attr(sparkBlock(rxHist), inkGraph))
        title.append(attr("_", curColor))
        statusItem?.button?.attributedTitle = title

        statusItem?.button?.toolTip =
            "vitalsbar/net :: ▼\(rate(drx)) ▲\(rate(dtx)) :: peak ▼\(rate(peakRx)) ▲\(rate(peakTx))"
        rebuildStats(counters, drx: drx, dtx: dtx)
    }

    func paintPaused() {
        statusItem?.button?.attributedTitle = attr(" ⁝⁝ net·held ", inkFrame, phMono(11))
        rebuildPaused()
    }

    // MARK: menu

    func buildMenu() {
        let menu = NSMenu()
        for _ in 0..<8 {
            let it = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            it.isEnabled = false               // stat lines are display-only
            menu.addItem(it); statLines.append(it)
        }
        menu.addItem(.separator())

        let pause = NSMenuItem(title: "> pause_feed", action: #selector(togglePause), keyEquivalent: "p")
        pause.target = self
        let copy = NSMenuItem(title: "> copy_rates_json", action: #selector(copyJSON), keyEquivalent: "c")
        copy.target = self
        menu.addItem(pause); menu.addItem(copy)
        menu.addItem(.separator())

        menu.addItem(DisplayModeToggle.shared.menuItem())
        let quit = NSMenuItem(title: "> exit_vitalsbar",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem?.menu = menu
        self.menu = menu
    }

    func rebuildStats(_ counters: [String: IfaceCounters], drx: Double, dtx: Double) {
        let status: (String, NSColor) = max(drx, dtx) > redAbove
            ? ("SATURATED ▉▉▉", inkCrit)
            : max(drx, dtx) > amberAbove
            ? ("HEAVY ██", inkWarn)
            : ("NOMINAL", inkOK)

        var lines: [NSAttributedString] = [
            attr("┌─ NET ─────────────────────┐", inkFrame, phMono(11, .regular)),
            attr(String(format: "│ ▼ now %@  peak %@", rate(drx), rate(peakRx)),
                 inkValue, phMono(11, .regular)),
            attr(String(format: "│ ▲ now %@  peak %@", rate(dtx), rate(peakTx)),
                 inkValue, phMono(11, .regular)),
            attr("│ ▾ \(sparkBlock(rxHist))  ▴ \(sparkBlock(txHist))",
                 inkGraph, phMono(11, .regular)),
            attr(String(format: "│ Σ session  ▼%@  ▲%@", vol(sessionRx), vol(sessionTx)),
                 inkValue, phMono(11, .regular)),
        ]

        for name in counters.keys.sorted().prefix(2) {
            let c = counters[name]!
            lines.append(attr("│ en▶ \(pad(name, 5)) boot ▼\(vol(Double(c.rx))) ▲\(vol(Double(c.tx)))",
                             inkFrame, phMono(11, .regular)))
        }
        while lines.count < 8 {
            lines.append(attr("│", inkFrame, phMono(11, .regular)))
        }
        lines[7] = attr("└─ STATUS: " + status.0, status.1, phMono(11, .regular))

        for (i, _) in statLines.enumerated() where i < lines.count {
            statLines[i].attributedTitle = lines[i]
        }
    }

    func rebuildPaused() {
        for (i, _) in statLines.enumerated() {
            statLines[i].attributedTitle = i == 0
                ? attr("┌─ NET — FEED HELD ──────┐", inkWarn, phMono(11, .regular))
                : NSAttributedString()
        }
    }

    // MARK: actions

    @objc func togglePause() { paused.toggle(); refresh() }

    @objc func copyJSON() {
        let json = "{\"down_bps\":\(rxHist.last ?? 0),\"up_bps\":\(txHist.last ?? 0)," +
                   "\"peak_down_bps\":\(peakRx),\"peak_up_bps\":\(peakTx)," +
                   "\"session_rx\":\(Int(sessionRx)),\"session_tx\":\(Int(sessionTx))}"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(json, forType: .string)
    }
}
