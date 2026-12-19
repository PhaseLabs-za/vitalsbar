// CostMonitor.swift — cloud cost vitals module (sixth organ family)
// Month-to-date spend per cloud provider, aggregated in one bar item:
//   Σ$47.21_
// Providers (each gated by its own settings.widgets id):
//   • railway — GraphQL backboard: me{workspaces{customer{currentUsage
//     billingPeriod{start end}}}}. Shape verified by live introspection
//     2026-11-29 (Customer.currentUsage: Float = MTD spend USD).
//   • aws — Cost Explorer GetCostAndUsage (UnblendedCost, MONTHLY),
//     SigV4-signed in-process with CryptoKit; no boto/subprocess. CE lives
//     at ce.us-east-1.amazonaws.com (global endpoint semantics).
// Secrets live in costs.json (mode 600, example deployed by build.sh).
// Thresholds judge MTD; sheet shows projection to end of month so the
// number answers "will this hurt?"

import AppKit
import CryptoKit

// MARK: - config

struct RailwayCostConfig: Codable { let apiToken: String; let workspaceId: String? }

struct AWSCostConfig: Codable {
    let accessKeyId: String
    let secretAccessKey: String
}

struct CostsConfig: Codable {
    var pollSeconds: Int?
    var warnOverMTDUSD: Double?
    var dangerOverMTDUSD: Double?
    var railway: RailwayCostConfig?
    var aws: AWSCostConfig?
}

let costsConfigPath =
    NSHomeDirectory() + "/Library/Application Support/VitalsBar/costs.json"

func loadCostsConfig() -> CostsConfig? {
    guard let data = FileManager.default.contents(atPath: costsConfigPath),
          let cfg = try? JSONDecoder().decode(CostsConfig.self, from: data) else { return nil }
    return cfg
}

// MARK: - readings

struct CostReading {
    let provider: String
    let mtdUSD: Double
    let periodStart: String?            // display-ready, provider-shaped
    let extra: String?                  // e.g. last-month figure
}

enum CostResult {
    case ok(CostReading)
    case failed(String)
}

// MARK: - SigV4 (AWS Cost Explorer)

enum SigV4 {
    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
    static func hmac(_ key: Data, _ msg: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(msg.utf8), using: SymmetricKey(data: key)))
    }
    static func sha256Hex(_ s: String) -> String {
        hex(Data(SHA256.hash(data: Data(s.utf8))))
    }

    /// Signs and executes a JSON POST against a sigv4 service.
    static func post(service: String, host: String, region: String,
                     target: String, body: String,
                     accessKey: String, secretKey: String,
                     done: @escaping (Result<(Data, HTTPURLResponse?), Error>) -> Void) {
        let url = URL(string: "https://\(host)/")!
        var req = URLRequest(url: url)
        req.httpMethod = "POST"

        let amzDate = { () -> String in
            let f = DateFormatter()
            f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
            f.timeZone = TimeZone(identifier: "UTC")
            return f.string(from: Date())
        }()
        let dateStamp = String(amzDate.prefix(8))
        let payloadHash = sha256Hex(body)

        req.addValue("application/x-amz-json-1.1", forHTTPHeaderField: "Content-Type")
        req.addValue(host, forHTTPHeaderField: "Host")
        req.addValue(amzDate, forHTTPHeaderField: "X-Amz-Date")
        req.addValue(target, forHTTPHeaderField: "X-Amz-Target")

        let canonicalHeaders =
            "content-type:application/x-amz-json-1.1\nhost:\(host)\nx-amz-date:\(amzDate)\nx-amz-target:\(target)\n"
        let signedHeaders = "content-type;host;x-amz-date;x-amz-target"
        let canonicalRequest = "POST\n/\n\n\(canonicalHeaders)\n\(signedHeaders)\n\(payloadHash)"

        let scope = "\(dateStamp)/\(region)/\(service)/aws4_request"
        let stringToSign = "AWS4-HMAC-SHA256\n\(amzDate)\n\(scope)\n\(sha256Hex(canonicalRequest))"

        var kDate = Data("AWS4\(secretKey)".utf8)
        for salt in [dateStamp, region, service, "aws4_request"] {
            kDate = hmac(kDate, salt)
        }
        let signature = hex(hmac(kDate, stringToSign))

        req.addValue("AWS4-HMAC-SHA256 Credential=\(accessKey)/\(scope), " +
                     "SignedHeaders=\(signedHeaders), Signature=\(signature)",
                     forHTTPHeaderField: "Authorization")
        req.httpBody = Data(body.utf8)
        req.timeoutInterval = 20

        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err { done(.failure(err)); return }
            done(.success((data ?? Data(), resp as? HTTPURLResponse)))
        }.resume()
    }
}

// MARK: - AWS Cost Explorer

func monthBounds(now: Date = Date()) -> (monthStart: String, nextMonthStart: String, prevMonthStart: String) {
    let cal = Calendar.current
    let s = cal.date(from: cal.dateComponents([.year, .month], from: now))!
    let nxt = cal.date(byAdding: .month, value: 1, to: s)!
    let prv = cal.date(byAdding: .month, value: -1, to: s)!
    let df = { (d: Date) -> String in
        // local time: Cost Explorer dates are calendar dates, and the user's
        // "this month" is a local-calendar month (UTC formatting shifted the
        // window a day early in UTC+ timezones)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        return f.string(from: d)
    }
    return (df(s), df(nxt), df(prv))
}

func fetchAWS(_ cfg: AWSCostConfig, done: @escaping (CostResult) -> Void) {
    let b = monthBounds()
    // one call spans prev+current month; MONTHLY granularity yields 2 rows
    let body = """
    {"TimePeriod":{"Start":"\(b.prevMonthStart)","End":"\(b.nextMonthStart)"},
     "Granularity":"MONTHLY","Metrics":["UnblendedCost"]}
    """.replacingOccurrences(of: "\n", with: "")

    SigV4.post(service: "ce", host: "ce.us-east-1.amazonaws.com", region: "us-east-1",
               target: "AWSInsightsIndexService.GetCostAndUsage", body: body,
               accessKey: cfg.accessKeyId, secretKey: cfg.secretAccessKey) { r in
        switch r {
        case .failure(let e):
            done(.failed(e.localizedDescription))
        case .success(let (data, resp)):
            guard (resp?.statusCode) == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let periods = obj["ResultsByTime"] as? [[String: Any]] else {
                let why = "HTTP \((resp?.statusCode ?? 0)) " +
                    (String(data: data, encoding: .utf8)?.prefix(60).description ?? "ce error")
                done(.failed(why)); return
            }
            let amounts: [Double] = periods.compactMap { p in
                let tot = p["Total"] as? [String: Any],
                    u = tot?["UnblendedCost"] as? [String: Any],
                    a = u?["Amount"] as? String
                return a.flatMap(Double.init)
            }
            guard amounts.count >= 2 else {
                done(.failed("ce: unexpected shape")); return
            }
            let lastMonth = amounts[0], mtd = amounts[1]
            done(.ok(CostReading(provider: "aws", mtdUSD: mtd,
                                 periodStart: b.monthStart,
                                 extra: String(format: "oct…%.2f", lastMonth).replacingOccurrences(of: "oct…", with: ""))))
        }
    }
}

// MARK: - Railway
//
// Token-type reality (verified live 2026-11-29): WORKSPACE tokens
// (rlwy_wksp_…) are rejected on the account-scoped `me` root with
// "Not Authorized" — but CAN read `projects` (self-discovery of
// workspaceId) and `workspace(workspaceId:)`. So the fetch is two-stage:
//   1) explicit cfg.workspaceId if provided, else discover via projects
//   2) workspace { customer { currentUsage billingPeriod } }
// ACCOUNT tokens work via the old me{workspaces{…}} path; we prefer the
// two-stage shape since it works for both token types (me is skipped —
// workspace root requires an id for workspace tokens and behaves
// identically for account tokens given an id).

enum CostError: Error { case msg(String) }

func railwayDiscoverWorkspaceId(_ token: String, done: @escaping (Result<String, CostError>) -> Void) {
    let query = "query { projects(first: 10) { edges { node { id workspaceId } } } }"
    var req = URLRequest(url: URL(string: "https://backboard.railway.app/graphql/v2")!)
    req.httpMethod = "POST"
    req.timeoutInterval = 20
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    req.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query])

    URLSession.shared.dataTask(with: req) { data, resp, err in
        guard err == nil, let data else { done(.failure(.msg(err?.localizedDescription ?? "empty"))); return }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let errs = obj?["errors"] as? [[String: Any]],
           let m = errs.first?["message"] as? String { done(.failure(.msg(m))); return }
        guard let d = obj?["data"] as? [String: Any],
              let conn = d["projects"] as? [String: Any],
              let edges = conn["edges"] as? [[String: Any]],
              let first = edges.first?["node"] as? [String: Any],
              let wsid = first["workspaceId"] as? String else {
            done(.failure(.msg("railway: no projects to discover workspace"))); return
        }
        done(.success(wsid))
    }.resume()
}

func railwayFetchCost(_ token: String, workspaceId: String, done: @escaping (CostResult) -> Void) {
    let query = """
    query { workspace(workspaceId: "\(workspaceId)") {
      id name
      customer { currentUsage billingPeriod { start end } creditBalance }
    } }
    """.replacingOccurrences(of: "\n", with: " ")

    var req = URLRequest(url: URL(string: "https://backboard.railway.app/graphql/v2")!)
    req.httpMethod = "POST"
    req.timeoutInterval = 20
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    req.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query])

    URLSession.shared.dataTask(with: req) { data, resp, err in
        guard err == nil else { done(.failed(err!.localizedDescription)); return }
        guard let data else { done(.failed("empty response")); return }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let errs = obj?["errors"] as? [[String: Any]],
           let first = (errs.first?["message"] as? String) {
            done(.failed(first)); return
        }
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let d = obj?["data"] as? [String: Any],
              let ws = d["workspace"] as? [String: Any],
              let customer = ws["customer"] as? [String: Any],
              let usage = customer["currentUsage"] as? Double else {
            done(.failed("railway: HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0) parse")); return
        }
        // anniversary billing cycles are real (verified: 24th→24th) — read
        // the period, never assume calendar months
        var period: String?
        if let bp = customer["billingPeriod"] as? [String: Any] {
            period = (bp["start"] as? String)?.prefix(10).description
        }
        done(.ok(CostReading(provider: "railway", mtdUSD: usage, periodStart: period, extra: nil)))
    }.resume()
}

func fetchRailway(_ cfg: RailwayCostConfig, done: @escaping (CostResult) -> Void) {
    let finish: (String) -> Void = { wsid in
        railwayFetchCost(cfg.apiToken, workspaceId: wsid, done: done)
    }
    if let wsid = cfg.workspaceId, !wsid.isEmpty {
        finish(wsid); return
    }
    // Token prefixes (observed live): rlwy_acct_ = account token → `me` root
    // works and lists all workspaces. rlwy_wksp_ = workspace token → `me` is
    // forbidden, but projects-self-discovery + workspace(workspaceId:) works.
    // Unknown prefix: try the account path first, fall back to discovery.
    let isWorkspaceToken = cfg.apiToken.hasPrefix("rlwy_wksp_")
    let isAccountToken = cfg.apiToken.hasPrefix("rlwy_acct_")

    if isWorkspaceToken {
        railwayDiscoverWorkspaceId(cfg.apiToken) { r in
            switch r {
            case .success(let id): finish(id)
            case .failure(let e):
                if case .msg(let m) = e { done(.failed("railway: \(m)")) }
            }
        }
        return
    }

    // account (or unknown) token: me{workspaces} carries everything in one hop
    railwayMePath(cfg.apiToken) { meResult in
        switch meResult {
        case .success(let reading): done(.ok(reading))
        case .failure(let why) where isAccountToken:
            if case .msg(let m) = why { done(.failed("railway: \(m)")) }
        case .failure:
            // unknown prefix: me failed — fall back to the workspace flow
            railwayDiscoverWorkspaceId(cfg.apiToken) { r in
                switch r {
                case .success(let id): finish(id)
                case .failure(let e):
                    if case .msg(let m) = e { done(.failed("railway: \(m)")) }
                }
            }
        }
    }
}

/// one-hop account-token path: me → first workspace → customer
func railwayMePath(_ token: String, done: @escaping (Result<CostReading, CostError>) -> Void) {
    let query = "query { me { workspaces { id name customer { currentUsage billingPeriod { start end } } } } }"
    var req = URLRequest(url: URL(string: "https://backboard.railway.app/graphql/v2")!)
    req.httpMethod = "POST"
    req.timeoutInterval = 20
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    req.httpBody = try? JSONSerialization.data(withJSONObject: ["query": query])

    URLSession.shared.dataTask(with: req) { data, resp, err in
        guard err == nil, let data else {
            done(.failure(.msg(err?.localizedDescription ?? "empty"))); return
        }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let errs = obj?["errors"] as? [[String: Any]],
           let m = errs.first?["message"] as? String { done(.failure(.msg(m))); return }
        guard let d = obj?["data"] as? [String: Any],
              let me = d["me"] as? [String: Any],
              let wsList = me["workspaces"] as? [[String: Any]],
              let ws = wsList.first,
              let customer = ws["customer"] as? [String: Any],
              let usage = customer["currentUsage"] as? Double else {
            done(.failure(.msg("railway: me-path parse (no workspaces?)"))); return
        }
        var period: String?
        if let bp = customer["billingPeriod"] as? [String: Any] {
            period = (bp["start"] as? String)?.prefix(10).description
        }
        done(.success(CostReading(provider: "railway", mtdUSD: usage,
                                  periodStart: period, extra: nil)))
    }.resume()
}

// MARK: - panel

final class CostPanel: NSObject {
    private(set) var statusItem: NSStatusItem?
    private(set) var menu: NSMenu?
    var blink = false
    private(set) var dormant = true            // no active providers / disabled

    var cfg: CostsConfig?
    var readings: [String: CostReading] = [:]  // provider → last good read
    var errors: [String: String] = [:]
    var pollTimer: Timer?

    var statLines: [NSMenuItem] = []

    var warnOver:  Double { cfg?.warnOverMTDUSD  ?? 150 }
    var dangerOver: Double { cfg?.dangerOverMTDUSD ?? 300 }

    // MARK: gating

    var activeProviders: [String] {
        var out: [String] = []
        if VitalsSettingsStore.enabled("cost_railway"), cfg?.railway != nil { out.append("railway") }
        if VitalsSettingsStore.enabled("cost_aws"), cfg?.aws != nil { out.append("aws") }
        return out
    }

    // MARK: lifecycle

    func install(compact: Bool) {
        cfg = loadCostsConfig()
        let active = activeProviders
        dormant = active.isEmpty
        guard !dormant else { return }

        if !compact {
            let si = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            statusItem = si
        }
        buildMenu()
        paintWaiting()
        poll()
        pollTimer = Timer.scheduledTimer(withTimeInterval: Double(cfg?.pollSeconds ?? 900),
                                         repeats: true) { [weak self] _ in
            self?.poll()
        }
    }
    func tick() {                                    // 1 Hz cosmetics only
        guard !dormant, let agg = aggregated() else { return }
        paint(reading: agg)
    }

    // MARK: polling

    func poll() {
        for p in activeProviders {
            switch (p, cfg?.railway, cfg?.aws) {
            case ("railway", .some(let rc), _):
                fetchRailway(rc) { [weak self] result in
                    DispatchQueue.main.async { self?.absorb(result) }
                }
            case ("aws", _, .some(let ac)):
                fetchAWS(ac) { [weak self] result in
                    DispatchQueue.main.async { self?.absorb(result) }
                }
            default: break
            }
        }
    }

    func absorb(_ r: CostResult) {
        switch r {
        case .ok(let reading):
            readings[reading.provider] = reading
            errors.removeValue(forKey: reading.provider)
        case .failed(let why):
            errors["_last"] = why                 // keep last good on the bar
        }
        rebuildStats()
        if let agg = aggregated() { paint(reading: agg) }
    }

    func aggregated() -> CostReading? {
        let rs = activeProviders.compactMap { readings[$0] }
        guard !rs.isEmpty else { return nil }
        return CostReading(provider: "Σ",
                           mtdUSD: rs.reduce(0) { $0 + $1.mtdUSD },
                           periodStart: nil, extra: nil)
    }

    // MARK: ink & projection

    func ink(_ mtd: Double) -> NSColor {
        mtd >= dangerOver ? inkCrit : mtd >= warnOver ? inkWarn : inkOK
    }

    func projectedUSD(_ mtd: Double) -> Double {
        let cal = Calendar.current
        let now = Date()
        let day = cal.component(.day, from: now)
        let days = cal.range(of: .day, in: .month, for: now)?.count ?? 30
        return mtd / Double(max(day, 1)) * Double(days)
    }

    // MARK: paint

    func paintWaiting() {
        let t = NSMutableAttributedString()
        t.append(attr("Σ setup_", inkFrame))
        statusItem?.button?.attributedTitle = t
        statusItem?.button?.toolTip = "vitalsbar/cost :: configure \(costsConfigPath)"
    }

    func paint(reading: CostReading) {
        let col = ink(reading.mtdUSD)
        let numCol: NSColor
        if reading.mtdUSD >= dangerOver {          // pulse past the danger line
            numCol = blink ? inkCrit : inkCrit.blended(withFraction: 0.45, of: .black) ?? inkCrit
        } else { numCol = col }

        let t = NSMutableAttributedString()
        t.append(attr("Σ$", inkFrame))
        t.append(attr(String(format: "%.2f", reading.mtdUSD), numCol))
        t.append(attr("_", blink ? col : col.withAlphaComponent(0.25)))
        statusItem?.button?.attributedTitle = t
        statusItem?.button?.toolTip = String(
            format: "vitalsbar/cost :: MTD $%.2f :: projected $%.2f this cycle",
            reading.mtdUSD, projectedUSD(reading.mtdUSD))
    }

    // MARK: menu

    func buildMenu() {
        let menu = NSMenu()
        for _ in 0..<7 {
            let it = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            it.isEnabled = false
            menu.addItem(it); statLines.append(it)
        }
        menu.addItem(.separator())
        let refresh = NSMenuItem(title: "> refresh_now", action: #selector(pollNow), keyEquivalent: "r")
        refresh.target = self
        let openCfg = NSMenuItem(title: "> open_costs.json", action: #selector(openConfig), keyEquivalent: "o")
        openCfg.target = self
        [refresh, openCfg].forEach(menu.addItem)
        menu.addItem(DisplayModeToggle.shared.menuItem())
        let quit = NSMenuItem(title: "> exit_vitalsbar",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
        statusItem?.menu = menu
        self.menu = menu
    }

    func rebuildStats() {
        var lines: [NSAttributedString] = [
            attr("┌─ COST ──────────────────┐", inkFrame, phMono(11, .regular)),
        ]
        if activeProviders.isEmpty {
            lines.append(attr("│ no providers enabled/config", inkWarn, phMono(11, .regular)))
            lines.append(attr("│ path: …/VitalsBar/costs.json", inkFrame, phMono(11, .regular)))
            lines.append(attr("│ {\"railway\":{\"apiToken\":\"…\"},", inkFrame, phMono(11, .regular)))
            lines.append(attr("│  \"aws\":{\"accessKeyId\":\"…\",", inkFrame, phMono(11, .regular)))
            lines.append(attr("│         \"secretAccessKey\":\"…\"}}", inkFrame, phMono(11, .regular)))
            lines.append(attr("│", inkFrame, phMono(11, .regular)))
            lines.append(attr("└─ STATUS: AWAITING CONFIG", inkWarn, phMono(11, .regular)))
        } else {
            for p in activeProviders.prefix(2) {
                if let r = readings[p] {
                    lines.append(attr(String(format: "│ %@   $%.2f%@",
                                             p as NSString, r.mtdUSD,
                                             r.periodStart.map { "  (\($0))" } ?? ""),
                                      ink(r.mtdUSD), phMono(11, .regular)))
                } else {
                    let why = errors[p] ?? errors["_last"] ?? "waiting…"
                    lines.append(attr("│ \(p)  ⌀ \(why.prefix(30))",
                                      inkWarn, phMono(11, .regular)))
                }
            }
            // deterministic: exactly 7 rows (statLines.count) — index writes
            // below REQUIRE count 6 beforehand; the old pad-to-5-then-[5]
            // was an out-of-bounds crash on every failed poll
            while lines.count < 6 {
                lines.append(attr("│", inkFrame, phMono(11, .regular)))
            }
            if let agg = aggregated() {
                let proj = projectedUSD(agg.mtdUSD)
                lines[5] = attr(String(format: "│ MTD $%.2f · proj $%.2f by period end",
                                       agg.mtdUSD, proj),
                                ink(max(agg.mtdUSD, proj)), phMono(11, .regular))
            } else {
                lines[5] = attr("│ waiting for first good read…",
                                inkFrame, phMono(11, .regular))
            }
            let mtd = aggregated()?.mtdUSD ?? 0
            let verdict: (String, NSColor) =
                mtd >= dangerOver ? ("STATUS: BURN ███ OVER BUDGET", inkCrit)
                : mtd >= warnOver ? ("STATUS: ELEVATED ░ watch spend", inkWarn)
                : ("STATUS: WITHIN RANGE", inkOK)
            lines.append(attr("└─ " + verdict.0, verdict.1, phMono(11, .regular)))
        }
        assert(lines.count == statLines.count,
               "cost sheet rows (\(lines.count)) != menu slots (\(statLines.count))")
        for (i, a) in lines.enumerated() where i < statLines.count {
            statLines[i].attributedTitle = a
        }
    }

    // MARK: actions

    @objc func pollNow() { poll() }

    @objc func openConfig() {
        let ws = NSWorkspace.shared
        let dir = (costsConfigPath as NSString).deletingLastPathComponent
        if FileManager.default.fileExists(atPath: costsConfigPath) {
            ws.open(URL(fileURLWithPath: costsConfigPath))
        } else {
            ws.selectFile(nil, inFileViewerRootedAtPath: dir)
        }
    }
}
