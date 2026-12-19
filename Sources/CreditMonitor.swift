// CreditMonitor.swift — LLM API credit vitals module
// Third organ: menu-bar credit meter + box-drawn balance sheet.
// Polls each configured provider's credit endpoint on a slow cadence
// (config default 300 s) via URLSession — the shared 1 Hz clock only
// drives blink/pulse cosmetics. Balance data: OpenRouter (GET /api/v1/credits),
// Ollama Cloud (GET /api/balance: included + purchased credits); the config
// schema admits more providers later.
// Keys live in a 600-perm JSON, never in the binary or repo.
//
// Balance answers "how much is left", not "how long": every good poll also
// feeds UsageLedger, which measures the spend rate over trailing windows and
// projects a runway (bar: `▸11.4h`, sheet: burn/ETA/confidence, verdict
// EXHAUSTING/BURNING/STEADY/IDLE). Runway escalates ink on its own, so a big
// balance burning fast still reads red, and a top-up never reads as refunded
// usage. Nothing here writes except the ledger's numbers.

import AppKit

// MARK: - config

struct CreditProviderConfig: Codable {
    let name: String
    let apiKey: String
    var warnBelowUSD: Double?       // per-provider override of the global pair
    var dangerBelowUSD: Double?
    var burnWindowHours: Double?    // per-provider short rate window
    var runwayWarnHours: Double?    // per-provider runway lines
    var runwayDangerHours: Double?
}

struct CreditsConfig: Codable {
    var pollSeconds: Int?
    var warnBelowUSD: Double?
    var dangerBelowUSD: Double?
    var burnWindowHours: Double?    // short rate window, default 6 h
    var runwayWarnHours: Double?    // hours-left lines (72 h / 12 h)
    var runwayDangerHours: Double?
    var trackUsage: Bool?           // default on; false = balance only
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

/// Ollama Cloud: GET /api/balance →
/// {"included":{"balance_usd":X,"allowance_usd":Y},"purchased":{"balance_usd":Z}}
func fetchOllama(key: String, done: @escaping (BalanceResult) -> Void) {
    var req = URLRequest(url: URL(string: "https://ollama.com/api/balance")!)
    req.timeoutInterval = 15
    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    URLSession.shared.dataTask(with: req) { data, resp, err in
        let httpOk = (resp as? HTTPURLResponse)?.statusCode == 200
        guard err == nil, httpOk, let data, let b = parseOllamaBalance(data) else {
            let why = err?.localizedDescription
                ?? "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0) " +
                   (data.flatMap { String(data: $0, encoding: .utf8) }?
                    .prefix(60).description ?? "— check api key")
            done(.failed(why)); return
        }
        done(.ok(b))
    }.resume()
}

/// Pure parse, kept separate so the shape is testable without a network.
/// remaining = included left + purchased left; legacy accounts may omit
/// allowance (the split "used/total" then reads 0-used of the remaining).
func parseOllamaBalance(_ data: Data) -> ProviderBalance? {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let included = obj["included"] as? [String: Any],
          let left = included["balance_usd"] as? Double else { return nil }
    let allowance = included["allowance_usd"] as? Double ?? left
    let purchased = (obj["purchased"] as? [String: Any])?["balance_usd"] as? Double ?? 0
    return ProviderBalance(name: "ollama",
                           total: allowance + purchased,
                           used: max(allowance - left, 0))
}

// MARK: - panel

final class CreditPanel: NSObject {
    private(set) var statusItem: NSStatusItem?
    private(set) var menu: NSMenu?
    var blink = false

    var cfg: CreditsConfig?
    var balances: [String: ProviderBalance] = [:]   // provider → last good read
    var errors:  [String: String] = [:]             // provider → last failure
    var history: [String: [Double]] = [:]           // provider → remaining-USD ring
    var estimates: [String: UsageEstimate] = [:]    // provider → burn/runway
    var lastStamp: Date? = nil
    var pollTimer: Timer?

    /// burn evidence, on disk, 600 — numbers only
    let ledger = CreditUsageLedger()

    var statLines: [NSMenuItem] = []

    var warnBelow:  Double { cfg?.warnBelowUSD  ?? 10 }
    var dangerBelow: Double { cfg?.dangerBelowUSD ?? 3 }
    var trackUsage: Bool { cfg?.trackUsage ?? true }

    /// provider row's own limits, else the global pair, else the defaults —
    /// a $60/month ollama allowance and a $5 openrouter top-up need
    /// different danger lines, and different "how long have I got" lines
    func limits(_ provider: String) -> (warn: Double, danger: Double,
                                        dryWarn: Double, dryDanger: Double) {
        let p = cfg?.providers.first { $0.name.lowercased() == provider.lowercased() }
        return (p?.warnBelowUSD ?? warnBelow,
                p?.dangerBelowUSD ?? dangerBelow,
                p?.runwayWarnHours ?? cfg?.runwayWarnHours ?? 72,
                p?.runwayDangerHours ?? cfg?.runwayDangerHours ?? 12)
    }

    func burnWindow(_ provider: String) -> Double {
        let p = cfg?.providers.first { $0.name.lowercased() == provider.lowercased() }
        return max(p?.burnWindowHours ?? cfg?.burnWindowHours ?? 6, 0.5)
    }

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
            case "ollama":
                fetchOllama(key: p.apiKey) { [weak self] result in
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
            // per-provider ring: one shared ring interleaves two balances
            var ring = history[b.name] ?? []
            ring.append(b.remaining)
            if ring.count > 60 { ring.removeFirst(ring.count - 60) }
            history[b.name] = ring
            lastStamp = Date()
            if trackUsage {
                estimates[b.name] = ledger.record(provider: b.name,
                                                  remaining: b.remaining,
                                                  reportedSpend: b.used,
                                                  shortWindowHours: burnWindow(b.name))
            }
            paint(balance: b)
        case .failed(let why):
            // keep last good balance on screen; flag staleness in the sheet
            errors["_last"] = why
        }
        rebuildStats()
    }

    /// The bar item speaks for the provider closest to trouble: lowest
    /// runway, then lowest balance share. Alphabetical order would let a
    /// comfortable provider hide a bleeding one.
    func aggregated() -> ProviderBalance? {
        balances.values.min { urgency($0) < urgency($1) }
    }

    func ranked() -> [ProviderBalance] {
        balances.values.sorted { urgency($0) < urgency($1) }
    }

    func urgency(_ b: ProviderBalance) -> Double {
        if let r = estimates[b.name]?.runwayHours { return max(r, 0) / 24 }
        return 999 + (b.total > 0 ? b.remaining / b.total : 1) * 10
    }

    /// runway tier for ink/verdict — nil when there is no trustworthy rate
    func dryTier(_ name: String) -> (text: String, ink: NSColor)? {
        guard let est = estimates[name],
              let hours = est.runwayHours,
              est.confidence != .learning else { return nil }
        let l = limits(name)
        if hours < l.dryDanger { return ("EXHAUSTING ███ DRY IN \(runwayText(hours))", inkCrit) }
        if hours < l.dryWarn { return ("BURNING ░ DRY IN \(runwayText(hours))", inkWarn) }
        return ("STEADY ▸ \(runwayText(hours))", inkOK)
    }

    // MARK: paint

    func statusInk(_ b: ProviderBalance) -> NSColor {
        let l = limits(b.name)
        if b.remaining < l.danger { return inkCrit }
        if let dry = dryTier(b.name) { return dry.ink }   // burn can escalate a fat balance
        return b.remaining < l.warn ? inkWarn : inkOK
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
        let col = statusInk(balance)
        let l = limits(balance.name)
        let frac = balance.total > 0 ? rem / balance.total : 0
        let est = estimates[balance.name]
        let title = NSMutableAttributedString()
        title.append(attr("❖", inkFrame))
        // two providers on one bar item need naming, or the number is a riddle
        if balances.count > 1 {
            title.append(attr(String(balance.name.prefix(2)), inkFrame))
        }
        title.append(attr(" ", inkFrame))
        // critical pulse: number alternates bright/deep — motion cue layered
        // on the color cue, never instead of it (matches disk)
        let numCol: NSColor
        if col === inkCrit || rem < l.danger {
            numCol = blink ? inkCrit : inkCrit.blended(withFraction: 0.45, of: .black) ?? inkCrit
        } else { numCol = col }
        title.append(attr(String(format: "$%.2f", rem), numCol))
        // runway is the answer to "how long", but menu-bar estate is scarce:
        // it appears only once the burn is actually a warning, and the sheet
        // always carries it
        if let tier = dryTier(balance.name), let hours = est?.runwayHours,
           tier.ink !== inkOK {
            title.append(attr(" ▸", inkFrame))
            title.append(attr(barRunwayText(hours), tier.ink))
        }
        title.append(attr(" ▏", inkFrame))
        title.append(attr(gauge10(frac), inkGraph))
        title.append(attr("", col))            // anchor
        title.append(attr("_", blink ? col : col.withAlphaComponent(0.25)))
        statusItem?.button?.attributedTitle = title

        var tip = "vitalsbar/credits :: \(balance.name) " +
                  "$\(String(format: "%.2f", rem)) left of " +
                  "$\(String(format: "%.2f", balance.total)) :: used $\(String(format: "%.2f", balance.used))"
        if let est, let hours = est.runwayHours, let burn = est.burnPerHour {
            tip += String(format: " :: burn $%.2f/hr :: dry in %@", burn, runwayText(hours))
            if let eta = est.exhaustAt { tip += " (~\(exhaustText(eta)))" }
        } else if est?.confidence == .learning {
            tip += " :: burn learning (\(est?.samples ?? 0)/3 polls)"
        } else if est?.confidence == .idle {
            tip += " :: idle, no spend in 24h"
        }
        statusItem?.button?.toolTip = tip
    }

    /// unicode block gauge, 10 cells (same texture as disk's)
    func gauge10(_ frac: Double) -> String {
        let f = Int((max(0, min(1, frac)) * 10).rounded())
        return String(repeating: "█", count: f) + String(repeating: "░", count: 10 - f)
    }

    // MARK: menu

    func buildMenu() {
        let menu = NSMenu()
        for _ in 0..<12 {
            let it = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            it.isEnabled = false               // stat lines are display-only
            menu.addItem(it); statLines.append(it)
        }
        menu.addItem(.separator())

        let refresh = NSMenuItem(title: "> refresh_now", action: #selector(pollNow), keyEquivalent: "r")
        refresh.target = self
        let openCfg = NSMenuItem(title: "> open_credits.json", action: #selector(openConfig), keyEquivalent: "o")
        openCfg.target = self
        let copyUsage = NSMenuItem(title: "> copy_usage_json", action: #selector(copyUsageJSON), keyEquivalent: "u")
        copyUsage.target = self
        let resetUsage = NSMenuItem(title: "> reset_usage_ledger", action: #selector(resetUsage), keyEquivalent: "")
        resetUsage.target = self
        menu.addItem(refresh); menu.addItem(openCfg)
        menu.addItem(copyUsage); menu.addItem(resetUsage)
        menu.addItem(.separator())

        menu.addItem(DisplayModeToggle.shared.menuItem())
        let quit = NSMenuItem(title: "> exit_vitalsbar",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem?.menu = menu
        self.menu = menu
    }

    // MARK: sheet
    //
    // 12 fixed slots, one row per provider plus a three-line usage block.
    // Indexes are written only after padding — the old cost sheet crashed by
    // writing past a short array, so every write below is padding-safe.

    func rebuildStats() {
        var lines: [NSAttributedString] = [
            attr("┌─ CREDITS ───────────────┐", inkFrame, phMono(11, .regular)),
        ]

        if cfg == nil {
            lines.append(contentsOf: [
                attr("│ no credits.json", inkWarn, phMono(11, .regular)),
                attr("│ path:", inkFrame, phMono(11, .regular)),
                attr("│   …/Application Support/", inkFrame, phMono(11, .regular)),
                attr("│   VitalsBar/credits.json", inkFrame, phMono(11, .regular)),
                attr("│ {\"providers\":[{\"name\":", inkFrame, phMono(11, .regular)),
                attr("│  \"openrouter\",\"apiKey\":\"…\"}]}", inkFrame, phMono(11, .regular)),
                attr("│", inkFrame, phMono(11, .regular)),
            ])
            pad(&lines)
            lines[11] = attr("└─ STATUS: AWAITING CONFIG", inkWarn, phMono(11, .regular))
            paintRows(lines)
            return
        }

        let names = ranked().map(\.name)
            + Set(balances.keys)
                .union(Set(errors.keys).subtracting(["_last"]))
                .union(cfg!.providers.map(\.name))
                .subtracting(balances.keys).sorted()
        for name in names.prefix(2) {
            guard let b = balances[name] else {
                let why = errors[name] ?? errors["_last"] ?? "waiting…"
                lines.append(attr("│ \(name)  ⌀ \(why.prefix(26))",
                                  inkWarn, phMono(11, .regular)))
                lines.append(usageLine(est: .learning(name, samples: 0)))
                lines.append(attr("│", inkFrame, phMono(11, .regular)))
                continue
            }
            lines.append(attr(String(format: "│ %@  $%.2f / $%.2f  (used $%.2f)",
                                     name as NSString, b.remaining, b.total, b.used),
                              statusInk(b), phMono(11, .regular)))
            lines.append(usageLine(est: estimates[name]))
            lines.append(etaLine(est: estimates[name], provider: name))
        }
        pad(&lines)

        if let name = aggregated()?.name,
           let series = history[name], let low = series.min(), low > 0 {
            lines[9] = attr("│ trend ▾\(sparkBlock(series, cells: 16))",
                            inkGraph, phMono(11, .regular))
        }
        lines[11] = attr("└─ " + verdict().text, verdict().ink, phMono(11, .regular))
        paintRows(lines)
    }

    func pad(_ lines: inout [NSAttributedString]) {
        while lines.count < 12 {
            lines.append(attr("│", inkFrame, phMono(11, .regular)))
        }
    }

    func paintRows(_ lines: [NSAttributedString]) {
        for (i, _) in statLines.enumerated() where i < lines.count {
            statLines[i].attributedTitle = lines[i]
        }
    }

    /// `│   burn $1.42/hr · spent today $6.10 · conf FIRM 42s`
    func usageLine(est: UsageEstimate?) -> NSAttributedString {
        guard trackUsage else {
            return attr("│   burn — tracking off", inkFrame, phMono(11, .regular))
        }
        guard let est else {
            return attr("│   burn — no samples yet", inkFrame, phMono(11, .regular))
        }
        switch est.confidence {
        case .learning:
            return attr("│   burn — learning \(est.samples)/3 polls",
                        inkFrame, phMono(11, .regular))
        case .idle:
            return attr("│   burn — idle, no spend in 24h",
                        inkWarn, phMono(11, .regular))
        case .coarse, .firm:
            let burn = est.burnPerHour ?? 0
            let conf = est.confidence == .firm ? "FIRM" : "COARSE"
            let why = est.confidence == .coarse ? " (24h window only)" : ""
            var s = String(format: "│   burn $%.2f/hr · today $%.2f · conf %@ %d smp%@",
                           burn, est.spentTodayUSD, conf, est.samples, why)
            if est.topUps > 0 { s += " · \(est.topUps)↑ top-up" }
            return attr(s, burn > 0 ? inkValue : inkFrame, phMono(11, .regular))
        }
    }

    /// `│   dry ~Mon 02:06 · 26.6h left · win 6h`
    func etaLine(est: UsageEstimate?, provider: String) -> NSAttributedString {
        if est?.confidence == .idle {
            return attr("│   dry — n/a, nothing being spent",
                        inkFrame, phMono(11, .regular))
        }
        guard let est, let hours = est.runwayHours, let eta = est.exhaustAt,
              let tier = dryTier(provider) else {
            return attr("│   dry — no trustworthy rate yet",
                        inkFrame, phMono(11, .regular))
        }
        return attr("│   dry ~\(exhaustText(eta)) · \(runwayText(hours)) left · win \(Int(burnWindow(provider)))h",
                    tier.ink, phMono(11, .regular))
    }

    func verdict() -> (text: String, ink: NSColor) {
        let agg = aggregated()
        let name = agg?.name ?? ""
        let rem = agg?.remaining ?? 0
        let l = limits(name)
        if let tier = dryTier(name) { return (tier.text, tier.ink) }
        if trackUsage, (estimates[name]?.confidence ?? .learning) == .learning {
            return ("STATUS: LEARNING ░ \(estimates[name]?.samples ?? 0)/3 polls", inkFrame)
        }
        if trackUsage, estimates[name]?.confidence == .idle, rem >= l.danger {
            return ("STATUS: IDLE ▸ no decay", inkOK)
        }
        return rem < l.danger ? ("STATUS: LOW ███ TOP UP SOON", inkCrit)
             : rem < l.warn  ? ("STATUS: DEGRADING ░ watch", inkWarn)
             : ("STATUS: NOMINAL", inkOK)
    }

    // MARK: actions

    @objc func pollNow() { poll() }

    @objc func copyUsageJSON() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ledger.copyJSON(), forType: .string)
    }

    /// drop the burn history; the next poll re-seeds a fresh baseline, so the
    /// bar goes back to LEARNING rather than keeping a stale rate
    @objc func resetUsage() {
        for name in balances.keys { ledger.reset(provider: name) }
        estimates.removeAll()
        cfg = loadCreditsConfig()
        if let agg = aggregated() { paint(balance: agg) }
        poll()                                  // seed a fresh baseline at once
        rebuildStats()
    }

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
