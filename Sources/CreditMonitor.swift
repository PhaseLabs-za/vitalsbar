// CreditMonitor.swift — LLM API credit vitals module
// Third organ: menu-bar credit meter + box-drawn balance sheet.
// Polls each configured provider's credit endpoint on a slow cadence
// (config default 300 s) via URLSession — the shared 1 Hz clock only
// drives blink/pulse cosmetics. Balance data: OpenRouter today
// (GET /api/v1/credits); the config schema admits more providers later.
// Keys live in a 600-perm JSON, never in the binary or repo.

import AppKit

// MARK: - config

struct CreditProviderConfig: Codable {
    let name: String
    let apiKey: String
}

struct CreditsConfig: Codable {
    var pollSeconds: Int?
    var warnBelowUSD: Double?
    var dangerBelowUSD: Double?
    var providers: [CreditProviderConfig]
}

let creditsConfigPath =
    NSHomeDirectory() + "/Library/Application Support/VitalsBar/credits.json"

func loadCreditsConfig() -> CreditsConfig? {
    guard let data = FileManager.default.contents(atPath: creditsConfigPath),
          let cfg = try? JSONDecoder().decode(CreditsConfig.self, from: data),
          !cfg.providers.isEmpty else { return nil }
    return cfg
}

// MARK: - provider balance fetch

struct ProviderBalance {
    let name: String
    let total: Double      // lifetime credits granted, USD
    let used: Double       // lifetime spend, USD
    var remaining: Double { max(total - used, 0) }
}

enum BalanceResult {
    case ok(ProviderBalance)
    case failed(String)    // reason text for the status sheet
}

/// OpenRouter: GET /api/v1/credits → {"data":{"total_credits":X,"total_usage":Y}}
func fetchOpenRouter(key: String, done: @escaping (BalanceResult) -> Void) {
    var req = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/credits")!)
    req.timeoutInterval = 15
    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    URLSession.shared.dataTask(with: req) { data, resp, err in
        let httpOk = (resp as? HTTPURLResponse)?.statusCode == 200
        guard err == nil, httpOk,
              let data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let d = obj["data"] as? [String: Any],
              let total = d["total_credits"] as? Double,
              let usage = d["total_usage"] as? Double else {
            let why = err?.localizedDescription
                ?? "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0) " +
                   (data.flatMap { String(data: $0, encoding: .utf8) }?
                    .prefix(60).description ?? "— check api key")
            done(.failed(why)); return
        }
        done(.ok(ProviderBalance(name: "openrouter", total: total, used: usage)))
    }.resume()
}

// MARK: - panel

final class CreditPanel: NSObject {
    private(set) var statusItem: NSStatusItem?
    private(set) var menu: NSMenu?
    var blink = false

    var cfg: CreditsConfig?
    var balances: [String: ProviderBalance] = [:]   // provider → last good read
    var errors:  [String: String] = [:]             // provider → last failure
    var history: [Double] = []                      // remaining-USD ring, poll-sampled
    var lastStamp: Date? = nil
    var pollTimer: Timer?

    var statLines: [NSMenuItem] = []

    var warnBelow:  Double { cfg?.warnBelowUSD  ?? 10 }
    var dangerBelow: Double { cfg?.dangerBelowUSD ?? 3 }

    // MARK: lifecycle

    func install(compact: Bool = false) {
        guard VitalsSettingsStore.enabled("credits") else { return }
        if !compact {
            let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem = si
        }
        cfg = loadCreditsConfig()
        buildMenu()
        paint(configured: cfg != nil)          // first frame before any network
        poll()                                 // immediate first read
        pollTimer = Timer.scheduledTimer(withTimeInterval: Double(cfg?.pollSeconds ?? 300),
                                         repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    /// Cosmetics only — driven by the shared 1 Hz clock.
    func tick() {
        blink.toggle()
        if let b = aggregated() { paint(balance: b) }
    }

    /// Cheap refresh of the button without network (wake, config reload).
    func repaintFromCache() {
        cfg = loadCreditsConfig()              // picks up edits without relaunch
        paint(configured: cfg != nil)
    }

    // MARK: polling

    func poll() {
        guard let cfg else { paint(configured: false); rebuildStats(); return }
        for p in cfg.providers {
            switch p.name.lowercased() {
            case "openrouter":
                fetchOpenRouter(key: p.apiKey) { [weak self] result in
                    DispatchQueue.main.async { self?.absorb(result) }
                }
            default:
                absorb(.failed("unknown provider '\(p.name)'"))
            }
        }
    }

    /// ALL state mutation lands on main (timer, task callbacks, menu clicks agree).
    func absorb(_ result: BalanceResult) {
        switch result {
        case .ok(let b):
            balances[b.name] = b
            errors.removeValue(forKey: b.name)
            history.append(b.remaining)
            if history.count > 60 { history.removeFirst(history.count - 60) }
            lastStamp = Date()
            paint(balance: b)
        case .failed(let why):
            // keep last good balance on screen; flag staleness in the sheet
            errors["_last"] = why
        }
        rebuildStats()
    }

    func aggregated() -> ProviderBalance? {
        balances.values.sorted { $0.name < $1.name }.first
    }

    // MARK: paint

    func statusInk(_ remaining: Double) -> NSColor {
        remaining < dangerBelow ? inkCrit : remaining < warnBelow ? inkWarn : inkOK
    }

    func paint(configured: Bool) {
        let title = NSMutableAttributedString()
        title.append(attr("❖", inkFrame))
        title.append(attr(configured ? " setup…_" : " no cfg_",
                          inkFrame, phMono(11)))
        statusItem?.button?.attributedTitle = title
        statusItem?.button?.toolTip =
            "vitalsbar/credits :: configure \(creditsConfigPath)"
    }

    func paint(balance: ProviderBalance) {
        let rem = balance.remaining
        let col = statusInk(rem)
        let frac = balance.total > 0 ? rem / balance.total : 0
        let title = NSMutableAttributedString()
        title.append(attr("❖ ", inkFrame))
        // below-danger pulse: number alternates bright/deep — motion cue
        // layered on the color cue, never instead of it (matches disk)
        let numCol: NSColor
        if rem < dangerBelow {
            numCol = blink ? inkCrit : inkCrit.blended(withFraction: 0.45, of: .black) ?? inkCrit
        } else { numCol = col }
        title.append(attr(String(format: "$%.2f", rem), numCol))
        title.append(attr(" ▏", inkFrame))
        title.append(attr(gauge10(frac), inkGraph))
        title.append(attr("", col))            // anchor
        title.append(attr("_", blink ? col : col.withAlphaComponent(0.25)))
        statusItem?.button?.attributedTitle = title
        statusItem?.button?.toolTip =
            "vitalsbar/credits :: $\(String(format: "%.2f", rem)) left of " +
            "$\(String(format: "%.2f", balance.total)) :: used $\(String(format: "%.2f", balance.used))"
    }

    /// unicode block gauge, 10 cells (same texture as disk's)
    func gauge10(_ frac: Double) -> String {
        let f = Int((max(0, min(1, frac)) * 10).rounded())
        return String(repeating: "█", count: f) + String(repeating: "░", count: 10 - f)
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

        let refresh = NSMenuItem(title: "> refresh_now", action: #selector(pollNow), keyEquivalent: "r")
        refresh.target = self
        let openCfg = NSMenuItem(title: "> open_credits.json", action: #selector(openConfig), keyEquivalent: "o")
        openCfg.target = self
        menu.addItem(refresh); menu.addItem(openCfg)
        menu.addItem(.separator())

        menu.addItem(DisplayModeToggle.shared.menuItem())
        let quit = NSMenuItem(title: "> exit_vitalsbar",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem?.menu = menu
        self.menu = menu
    }

    func rebuildStats() {
        let cfgPresent = cfg != nil
        var lines: [NSAttributedString] = [
            attr("┌─ CREDITS ───────────────┐", inkFrame, phMono(11, .regular)),
        ]

        if !cfgPresent {
            lines.append(attr("│ no credits.json", inkWarn, phMono(11, .regular)))
            lines.append(attr("│ path:", inkFrame, phMono(11, .regular)))
            lines.append(attr("│   …/Application Support/", inkFrame, phMono(11, .regular)))
            lines.append(attr("│   VitalsBar/credits.json", inkFrame, phMono(11, .regular)))
            lines.append(attr("│ {\"providers\":[{\"name\":", inkFrame, phMono(11, .regular)))
            lines.append(attr("│  \"openrouter\",\"apiKey\":\"…\"}]}", inkFrame, phMono(11, .regular)))
            lines.append(attr("└─ STATUS: AWAITING CONFIG", inkWarn, phMono(11, .regular)))
        } else {
            let names = Set(balances.keys).union(Set(errors.keys)).union(cfg!.providers.map(\.name)).sorted()
            for name in names.prefix(4) {
                if let b = balances[name] {
                    let ink = statusInk(b.remaining)
                    lines.append(attr(String(format: "│ %@  $%.2f / $%.2f  (used $%.2f)",
                                             name as NSString, b.remaining, b.total, b.used),
                                      ink, phMono(11, .regular)))
                } else {
                    let why = errors[name] ?? "waiting…"
                    lines.append(attr("│ \(name)  ⌀ \(why.prefix(28))",
                                      inkWarn, phMono(11, .regular)))
                }
            }
            while lines.count < 8 {
                lines.append(attr("│", inkFrame, phMono(11, .regular)))
            }
            if let h = history.min(), h > 0 {
                lines[6] = attr("│ trend ▾\(sparkBlock(history, cells: 16))",
                                inkGraph, phMono(11, .regular))
            }
            let agg = aggregated()
            let rem = agg?.remaining ?? 0
            let verdict: (String, NSColor) =
                rem < dangerBelow ? ("STATUS: LOW ███ TOP UP SOON", inkCrit)
                : rem < warnBelow ? ("STATUS: DEGRADING ░ watch", inkWarn)
                : ("STATUS: NOMINAL", inkOK)
            lines[7] = attr("└─ " + verdict.0, verdict.1, phMono(11, .regular))
        }

        for (i, _) in statLines.enumerated() where i < lines.count {
            statLines[i].attributedTitle = lines[i]
        }
    }

    // MARK: actions

    @objc func pollNow() { poll() }

    @objc func openConfig() {
        let ws = NSWorkspace.shared
        let dir = (creditsConfigPath as NSString).deletingLastPathComponent
        if FileManager.default.fileExists(atPath: creditsConfigPath) {
            ws.open(URL(fileURLWithPath: creditsConfigPath))
        } else if FileManager.default.fileExists(atPath: dir) {
            ws.selectFile(nil, inFileViewerRootedAtPath: dir)
        }
    }
}
