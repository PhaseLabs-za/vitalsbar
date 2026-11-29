// BatteryMonitor.swift — power vitals module (fourth organ)
// Charge gauge + bolt when charging, time-remaining line, verdict sheet.
// Source: IOPSCopyPowerSourcesInfo (IOKit power sources blob) — no
// subprocess polling of pmset. Shapes verified live via `pmset -g batt`:
// percent int 0-100, isCharging bool, timeRemainingToEmpty minutes (-1 =
// calculating / AC). Palette from Theme.swift; state never color-only.

import AppKit
import IOKit.ps

struct PowerInfo {
    var hasBattery: Bool
    var onAC: Bool
    var charging: Bool
    var percent: Int            // 0...100
    var minsLeft: Int           // -1 = unknown/calculating (minutes per IOPSKeys.h)
}

// MARK: - IOKit blob read

func readPower() -> PowerInfo? {
    guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
          let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue()
              as? [CFTypeRef] else { return nil }

    var info = PowerInfo(hasBattery: false, onAC: true, charging: false,
                         percent: 0, minsLeft: -1)
    for src in list {
        guard let d = IOPSGetPowerSourceDescription(blob, src)?
                .takeUnretainedValue() as? [String: Any] else { continue }
        let state = d[kIOPSPowerSourceStateKey] as? String ?? ""
        guard state == kIOPSACPowerValue || state == kIOPSBatteryPowerValue
        else { continue }                                    // skip UPS noise
        info.hasBattery = true
        info.onAC = state == kIOPSACPowerValue
        info.charging = (d[kIOPSIsChargingKey] as? NSNumber)?.boolValue ?? false
        info.percent = (d[kIOPSCurrentCapacityKey] as? NSNumber)?.intValue ?? 0
        // IOPSKeys.h: "Time to Empty" (discharging) and "Time to Full Charge"
        // (charging) are minute-valued ints; -1/absent while calculating.
        let kTime = info.charging ? kIOPSTimeToFullChargeKey : kIOPSTimeToEmptyKey
        info.minsLeft = (d[kTime] as? NSNumber)?.intValue ?? -1
    }
    return info.hasBattery ? info : nil
}

// MARK: - panel

final class BatteryPanel: NSObject {
    private(set) var statusItem: NSStatusItem?
    private(set) var menu: NSMenu?
    var blink = false
    var last: PowerInfo?
    // thresholds in percent — judged while drawing from the battery only
    let warnBelow = 25
    let dangerBelow = 10

    var statLines: [NSMenuItem] = []

    func install(compact: Bool = false) {
        guard VitalsSettingsStore.enabled("battery") else { return }
        if !compact {
            let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem = si
        }
        buildMenu()
        refresh()
    }

    /// 1 Hz: cosmetics only — blink gate; IOKit blob re-read each tick is cheap.
    func tick() {
        blink.toggle()
        refresh()
    }

    func refresh() {
        guard let info = readPower() else {
            paintDesktop()
            return
        }
        last = info
        paintButton(info)
        rebuildStats(info)
    }

    // MARK: ink & glyphs

    func statusInk(_ info: PowerInfo) -> NSColor {
        guard !info.onAC else { return inkOK }
        return info.percent < dangerBelow ? inkCrit
             : info.percent < warnBelow  ? inkWarn : inkOK
    }

    /// charge cells — ▮/▯ texture distinguishes from disk's █/░
    func cells(_ pct: Int) -> (full: String, empty: String) {
        let f = Int((Double(pct) / 100 * 10).rounded())
        return (String(repeating: "▮", count: max(0, min(10, f))),
                String(repeating: "▯", count: max(0, 10 - f)))
    }

    func hhmm(_ mins: Int) -> String {
        guard mins > 0 else { return "—" }
        return "\(mins / 60):\(String(format: "%02d", mins % 60))"
    }

    // MARK: paint

    func paintButton(_ info: PowerInfo) {
        let col = statusInk(info)
        let c = cells(info.percent)

        let bolt: (String, NSColor) = info.charging
            ? ("⚡", inkWarn)                       // charging reads even in mono
            : (" ", col)

        let numCol: NSColor
        if !info.onAC, info.percent < dangerBelow {   // pulse on critically low
            numCol = blink ? inkCrit : inkCrit.blended(withFraction: 0.45, of: .black) ?? inkCrit
        } else { numCol = col }

        let title = NSMutableAttributedString()
        title.append(attr("[", inkFrame))
        title.append(attr(c.full, col))
        title.append(attr(c.empty, inkFrame))
        title.append(attr("] ", inkFrame))
        title.append(attr("\(info.percent)%", numCol))
        title.append(attr(bolt.0, bolt.1))
        title.append(attr("_", blink ? col : col.withAlphaComponent(0.25)))
        statusItem?.button?.attributedTitle = title
        statusItem?.button?.toolTip =
            "vitalsbar/power :: \(info.percent)% \(info.charging ? "charging" : info.onAC ? "on AC" : "on battery")"
    }

    /// no-battery desktops get a quiet plug chip instead of vanishing
    func paintDesktop() {
        let title = NSMutableAttributedString()
        title.append(attr("⏚ ac_", inkFrame))
        statusItem?.button?.attributedTitle = title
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

        let prefs = NSMenuItem(title: "> open_battery_settings",
                               action: #selector(openSettings), keyEquivalent: "b")
        prefs.target = self
        menu.addItem(prefs)
        menu.addItem(.separator())
        menu.addItem(DisplayModeToggle.shared.menuItem())
        let quit = NSMenuItem(title: "> exit_vitalsbar",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem?.menu = menu
        self.menu = menu
    }

    func rebuildStats(_ info: PowerInfo) {
        let c = cells(info.percent)
        let src = info.charging ? "AC ⚡ CHARGING" : info.onAC ? "AC (charged)" : "BATTERY"
        let timeTxt = info.minsLeft > 0
            ? (info.charging || info.onAC ? hhmm(info.minsLeft) : "\(hhmm(info.minsLeft)) left")
            : "calculating…"

        let verdict: (String, NSColor) =
            !info.onAC && info.percent < dangerBelow ? ("STATUS: LOW ███ PLUG IN", inkCrit)
            : !info.onAC && info.percent < warnBelow ? ("STATUS: DEGRADED ░Dim", inkWarn)
            : ("STATUS: NOMINAL", inkOK)

        let lines: [NSAttributedString] = [
            attr("┌─ POWER ─────────────────┐", inkFrame, phMono(11, .regular)),
            attr("│ src    \(src)", inkValue, phMono(11, .regular)),
            attr("│ cell   [\(c.full)\(c.empty)] \(info.percent)%", statusInk(info), phMono(11, .regular)),
            attr("│ time   \(timeTxt)", inkValue, phMono(11, .regular)),
            attr("│ watch  warn<\(warnBelow)%  crit<\(dangerBelow)%", inkFrame, phMono(11, .regular)),
            attr("└─ " + verdict.0, verdict.1, phMono(11, .regular)),
        ]
        for (i, a) in lines.enumerated() where i < statLines.count {
            statLines[i].attributedTitle = a
        }
    }

    // MARK: actions

    @objc func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension")!)
    }
}
