// NetPulse — terminal-aesthetic menu-bar network throughput monitor
// (companion to DiskPeek — same phosphor dialect, different organ)
//
// Sparklines of ▼download ▲upload sampled 1×/s from the kernel's route
// table via sysctl(NET_RT_IFLIST2) — no subprocesses, byte counters from
// if_data64, deltas → rates, session peaks, box-drawn stat block, and a
// blinking cursor because gravity.

import AppKit
import Darwin

// MARK: - palette (inherited from diskpeek)

let PH_GREEN  = NSColor(calibratedRed: 0.20, green: 1.00, blue: 0.45, alpha: 1)
let PH_AMBER  = NSColor(calibratedRed: 1.00, green: 0.72, blue: 0.10, alpha: 1)
let PH_RED    = NSColor(calibratedRed: 1.00, green: 0.22, blue: 0.35, alpha: 1)
let PH_DIM    = NSColor(calibratedRed: 0.45, green: 0.80, blue: 0.55, alpha: 0.85)
let PH_GHOST  = NSColor(calibratedRed: 0.30, green: 0.55, blue: 0.38, alpha: 0.9)
let PH_CYAN   = NSColor(calibratedRed: 0.30, green: 0.90, blue: 0.95, alpha: 1)

func phMono(_ size: CGFloat, _ weight: NSFont.Weight = .bold) -> NSFont {
    NSFont.monospacedSystemFont(ofSize: size, weight: weight)
}

func attr(_ s: String, _ color: NSColor, _ font: NSFont = phMono(11)) -> NSAttributedString {
    NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
}

func pad(_ s: String, _ n: Int) -> String {
    s.count >= n ? String(s.prefix(n)) : s + String(repeating: " ", count: n - s.count)
}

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
    return String(format: "%5.1fM/s", kb / 1024)
}

func gb(_ b: Double) -> String {
    if b >= 1_000_000_000 { return String(format: "%.1fG", b / 1_000_000_000) }
    if b >= 1_000_000     { return String(format: "%.0fM", b / 1_000_000) }
    return String(format: "%.0fK", b / 1_000)
}

func wrapDelta(_ now: UInt64, _ prev: UInt64) -> UInt64 {
    now >= prev ? now - prev : now            // counter wrapped around reboot/reset
}

// MARK: - delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    let statusItem: NSStatusItem = {
        let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        return si
    }()
    var tickTimer: Timer?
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

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)
        buildMenu()
        refresh()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.blink.toggle()
            self?.refresh()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.lastStamp = Date() }    // discard sleep-gap spike
    }

    func tickNow() { blink.toggle(); refresh() }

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

    func lineColor(drx: Double, dtx: Double) -> NSColor {
        let hot = max(drx, dtx)
        return hot > redAbove ? PH_RED : hot > amberAbove ? PH_AMBER : PH_GREEN
    }

    func paint(_ counters: [String: IfaceCounters], drx: Double, dtx: Double) {
        let col = lineColor(drx: drx, dtx: dtx)
        // Anti-flicker: the status bar trims trailing whitespace, so any
        // space↔glyph swap changes item width every tick and shifts neighbors.
        // Cursor therefore stays "_" permanently and only its COLOR blinks.
        let curColor = blink ? col : col.withAlphaComponent(0.15)

        let title = NSMutableAttributedString()
        title.append(attr("▼", col))
        title.append(attr(" " + pad(rate(drx), 7), col))
        title.append(attr("  ▲", col))
        title.append(attr(" " + pad(rate(dtx), 7), col))
        title.append(attr(" ▏", PH_GHOST))
        title.append(attr(sparkBlock(rxHist), PH_DIM))
        title.append(attr("_", curColor))
        statusItem.button?.attributedTitle = title

        statusItem.button?.toolTip =
            "netpulse v1.0 :: ▼\(rate(drx)) ▲\(rate(dtx)) :: peak ▼\(rate(peakRx)) ▲\(rate(peakTx))"
        rebuildStats(counters, drx: drx, dtx: dtx)
    }

    func paintPaused() {
        statusItem.button?.attributedTitle = attr(" ⁝⁝ netpulse·held ", PH_GHOST, phMono(11))
        rebuildPaused()
    }

    // MARK: menu

    func buildMenu() {
        let menu = NSMenu()
        for _ in 0..<8 {
            let it = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            menu.addItem(it); statLines.append(it)
        }
        menu.addItem(.separator())

        let pause = NSMenuItem(title: "> pause_feed", action: #selector(togglePause), keyEquivalent: "p")
        pause.target = self
        let copy = NSMenuItem(title: "> copy_rates_json", action: #selector(copyJSON), keyEquivalent: "c")
        copy.target = self
        menu.addItem(pause); menu.addItem(copy)
        menu.addItem(.separator())

        let quit = NSMenuItem(title: "> exit_netpulse",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem.menu = menu
    }

    func rebuildStats(_ counters: [String: IfaceCounters], drx: Double, dtx: Double) {
        let status: (String, NSColor) = max(drx, dtx) > redAbove
            ? ("SATURATED ▉▉▉", PH_RED)
            : max(drx, dtx) > amberAbove
            ? ("HEAVY ██", PH_AMBER)
            : ("NOMINAL", PH_GREEN)

        var lines: [NSAttributedString] = [
            attr("┌─ NETPULSE ───────────────┐", PH_GHOST, phMono(11, .regular)),
            attr(String(format: "│ ▼ now %@  peak %@", rate(drx), rate(peakRx)),
                 PH_DIM, phMono(11, .regular)),
            attr(String(format: "│ ▲ now %@  peak %@", rate(dtx), rate(peakTx)),
                 PH_DIM, phMono(11, .regular)),
            attr("│ ▾ \(sparkBlock(rxHist))  ▴ \(sparkBlock(txHist))",
                 PH_CYAN, phMono(11, .regular)),
            attr(String(format: "│ Σ session  ▼%@  ▲%@", gb(sessionRx), gb(sessionTx)),
                 PH_DIM, phMono(11, .regular)),
        ]

        for name in counters.keys.sorted().prefix(2) {
            let c = counters[name]!
            lines.append(attr("│ en▶ \(pad(name, 5)) boot ▼\(gb(Double(c.rx))) ▲\(gb(Double(c.tx)))",
                             PH_GHOST, phMono(11, .regular)))
        }
        while lines.count < 8 {
            lines.append(attr("│", PH_GHOST, phMono(11, .regular)))
        }
        lines[7] = attr("└─ STATUS: " + status.0, status.1, phMono(11, .regular))

        for (i, _) in statLines.enumerated() where i < lines.count {
            statLines[i].attributedTitle = lines[i]
        }
    }

    func rebuildPaused() {
        for (i, _) in statLines.enumerated() {
            statLines[i].attributedTitle = i == 0
                ? attr("┌─ NETPULSE — FEED HELD ───┐", PH_AMBER, phMono(11, .regular))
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

// MARK: - bootstrap

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
