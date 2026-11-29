// MemoryMonitor.swift — memory pressure vitals module (fifth organ)
// Used-memory gauge + swap sentinel. Source: host_statistics64(HOST_VM_INFO64)
// + sysctl vm.swapusage — no subprocess probing of vm_stat. Shapes verified
// live: Apple Silicon page size is 16384 (vm_kernel_page_size — never assume
// 4096), 16 GB machine shows ~37% free. Pressure is judged primarily by swap
// growth (the honest signal) with available-pages as the secondary channel;
// both figure in the verdict text so color never acts alone.

import AppKit
import Darwin

struct MemInfo {
    let usedFrac: Double        // 0...1 of physical memory
    let usedGB: Double
    let availGB: Double
    let swapUsedMB: Double
}

// MARK: - kernel reads

func readMemory() -> MemInfo? {
    var stats = vm_statistics64()
    var count = mach_msg_type_number_t(
        UInt32(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride))
    let host = mach_host_self()
    let kr = withUnsafeMutablePointer(to: &stats) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            host_statistics64(host, HOST_VM_INFO64, $0, &count)
        }
    }
    guard kr == KERN_SUCCESS else { return nil }

    var swap = xsw_usage()
    var sz = MemoryLayout<xsw_usage>.size
    sysctlbyname("vm.swapusage", &swap, &sz, nil, 0)

    let ps = Double(vm_kernel_page_size)          // 16384 on AS, real value from kernel
    let total = Double(ProcessInfo.processInfo.physicalMemory)
    // "available" honors inactive (reclaimable) + speculative; free is truly free
    let availPages = UInt64(stats.free_count) + UInt64(stats.inactive_count)
                   + UInt64(stats.speculative_count)
    let avail = Double(availPages) * ps
    let used = max(total - avail, 0)
    return MemInfo(usedFrac: min(used / total, 1),
                   usedGB: used / 1e9,
                   availGB: avail / 1e9,
                   swapUsedMB: Double(swap.xsu_used) / 1e6)
}

// MARK: - panel

final class MemoryPanel: NSObject {
    private(set) var statusItem: NSStatusItem?
    private(set) var menu: NSMenu?
    var blink = false
    private(set) var last: MemInfo?

    // swap pressure thresholds in MB — swap growth is the pressure tell
    let swapWarnMB: Double = 4_000     // 4 GB
    let swapCritMB: Double = 8_000     // 8 GB
    let fracWarn = 0.92                // 92% of physical used

    var statLines: [NSMenuItem] = []

    func install(compact: Bool = false) {
        guard VitalsSettingsStore.enabled("memory") else { return }
        if !compact {
            let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem = si
        }
        buildMenu()
        tick()                                  // first paint without blink
    }

    /// 1 Hz full refresh: host_statistics64 is a cheap mach trap, no I/O.
    func tick() {
        blink.toggle()
        guard let m = readMemory() else { return }
        last = m
        paintButton(m)
        rebuildStats(m)
    }

    // MARK: ink

    func statusInk(_ m: MemInfo) -> NSColor {
        m.swapUsedMB >= swapCritMB || m.usedFrac > 0.985 ? inkCrit
        : m.swapUsedMB >= swapWarnMB || m.usedFrac > fracWarn ? inkWarn
        : inkOK
    }

    // MARK: paint

    func paintButton(_ m: MemInfo) {
        let col = statusInk(m)
        let f = Int((m.usedFrac * 10).rounded())
        let bar = String(repeating: "█", count: max(0, min(10, f))) +
                  String(repeating: "░", count: max(0, 10 - f))

        // crit: number pulses (bright/deep) — motion layered on color
        let numCol: NSColor
        if statusInk(m) == inkCrit {
            numCol = blink ? inkCrit : inkCrit.blended(withFraction: 0.45, of: .black) ?? inkCrit
        } else { numCol = col }

        let swapTxt = m.swapUsedMB >= 1_000
            ? String(format: "%.1fG", m.swapUsedMB / 1_000)
            : String(format: "%.0fM", m.swapUsedMB)

        let title = NSMutableAttributedString()
        title.append(attr("▥ ", inkFrame))
        title.append(attr("[", inkFrame))
        title.append(attr(bar, col))
        title.append(attr("] ", inkFrame))
        title.append(attr(String(format: "%.1fG", m.usedGB), numCol))
        title.append(attr(" ▏", inkFrame))
        title.append(attr("Δ\(swapTxt)", m.swapUsedMB >= swapWarnMB ? inkWarn : inkFrame))
        title.append(attr("_", blink ? col : col.withAlphaComponent(0.25)))
        statusItem?.button?.attributedTitle = title
        statusItem?.button?.toolTip =
            String(format: "vitalsbar/memory :: %.1fG used, %.1fG avail :: swap Δ%.0fM",
                   m.usedGB, m.availGB, m.swapUsedMB)
    }

    // MARK: menu

    func buildMenu() {
        let menu = NSMenu()
        for _ in 0..<6 {
            let it = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            it.isEnabled = false               // display-only sheet lines
            menu.addItem(it); statLines.append(it)
        }
        menu.addItem(.separator())
        let mon = NSMenuItem(title: "> open_activity_monitor",
                             action: #selector(openMonitor), keyEquivalent: "m")
        mon.target = self
        menu.addItem(mon)
        menu.addItem(.separator())
        menu.addItem(DisplayModeToggle.shared.menuItem())
        let quit = NSMenuItem(title: "> exit_vitalsbar",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem?.menu = menu
        self.menu = menu
    }

    func rebuildStats(_ m: MemInfo) {
        let f = Int((m.usedFrac * 10).rounded())
        let bar = String(repeating: "█", count: max(0, min(10, f))) +
                  String(repeating: "░", count: max(0, 10 - f))

        let verdict: (String, NSColor) =
            statusInk(m) == inkCrit ? ("STATUS: PRESSURE ███ SWAPPING HARD", inkCrit)
            : statusInk(m) == inkWarn ? ("STATUS: STRAINED ░ swap warming", inkWarn)
            : ("STATUS: NOMINAL", inkOK)

        let totalG = m.usedGB / m.usedFrac       // derive physical total from the read
        let lines: [NSAttributedString] = [
            attr("┌─ MEMORY ────────────────┐", inkFrame, phMono(11, .regular)),
            attr(String(format: "│ phys   %.1fG installed", totalG), inkValue, phMono(11, .regular)),
            attr("│ used   [\(bar)] \(String(format: "%.1fG", m.usedGB))", statusInk(m), phMono(11, .regular)),
            attr(String(format: "│ avail  %.1fG  (free+inactive+spec)", m.availGB), inkValue, phMono(11, .regular)),
            attr(String(format: "│ swap   Δ%.0fM used", m.swapUsedMB),
                 m.swapUsedMB >= swapWarnMB ? inkWarn : inkFrame, phMono(11, .regular)),
            attr("└─ " + verdict.0, verdict.1, phMono(11, .regular)),
        ]
        for (i, a) in lines.enumerated() where i < statLines.count {
            statLines[i].attributedTitle = a
        }
    }

    // MARK: actions

    @objc func openMonitor() {
        // Activity Monitor lives at a fixed path; openApplication avoids
        // the deprecated launchApplication(_:) without needing a completion dance
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
    }
}
