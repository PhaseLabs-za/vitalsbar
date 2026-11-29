// main.swift — VitalsBar bootstrap
// One process, one menu-bar presence, five vitals organs (+ optional single-
// item compact mode):
//   [ disk gauge ]  ▼rates ▲ sparkline_   ❖credits   ▮battery   ▥memory
// A single 1 Hz clock drives every panel so cursors and sparklines stay in
// phase (and one fewer wake-up per second). settings.json {"compact":true}
// collapses all five into one item — see CompactBar.swift.

import AppKit

final class VitalsBootstrap: NSObject, NSApplicationDelegate {
    let disk = DiskPanel()
    let net  = NetPanel()
    let credit = CreditPanel()
    let battery = BatteryPanel()
    let memory = MemoryPanel()
    let cost = CostPanel()
    let compact = CompactBar()
    var clock: Timer?

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let settings = VitalsSettingsStore.load()

        disk.install(compact: settings.compact)
        net.install(compact: settings.compact)
        credit.install(compact: settings.compact)
        battery.install(compact: settings.compact)
        memory.install(compact: settings.compact)
        cost.install(compact: settings.compact)   // self-gates: dormant if no active provider
        if settings.compact {
            compact.install(disk: disk, net: net, credit: credit,
                            battery: battery, memory: memory, cost: cost)
        }

        clock = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            // Blink OWNERSHIP — each tick() toggles its own blink exactly once
            // (double-toggling here cancels the animation; learned the hard way).
            // net.refresh() is the one organ whose blink the bootstrap drives.
            self.net.blink.toggle()
            self.disk.tick()
            self.net.refresh()
            self.credit.tick()
            self.battery.tick()      // tick == blink + refresh (IOPS read is cheap)
            self.memory.tick()       // tick == blink + refresh (mach trap, no I/O)
            self.cost.tick()         // dormant-aware: no-ops when inactive
            if settings.compact { self.compact.tick() }   // compose fragments last
        }

        // discard the sleep-gap spike on wake so net rates don't flash;
        // credit cache repaint is free, next poll catches true balance;
        // power/mem re-read happens on the next clock beat anyway.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.net.lastStamp = Date()
            self.disk.refresh()
            self.credit.repaintFromCache()
        }
    }
}

let app = NSApplication.shared
let delegate = VitalsBootstrap()
app.delegate = delegate
app.run()
