// UsageLedger.swift — credit burn ledger + runway estimate for the credits organ
//
// The balance reading alone answers "how much is left"; this answers the
// question the number actually gets asked: how long until it is gone. Every
// successful poll appends a sample to a tiny on-disk ledger, and the
// consumption rate is measured over two trailing windows (short 6 h, long
// 24 h) against a monotonically non-decreasing spend counter, so a top-up
// never reads as negative burn.
//
// Rules held here:
//  • The spend signal is monotonic. A provider-reported lifetime `used`
//    counter is used when there is one; where a provider reports none the
//    counter is grown from remaining-balance drops instead, and the two are
//    max()-combined. A top-up raises the balance but never the counter.
//  • A rate needs evidence: >= 3 samples AND >= 20 min of span inside a
//    window, else the estimate reports LEARNING rather than a fabricated
//    number. Zero observed spend over a well-covered long window is IDLE.
//  • The ledger stores numbers only (no keys) at mode 600, and prunes to a
//    72 h retention — 24 h of rate window plus slack. Counters outlive their
//    samples so a restart or a prune never rewrites history downward.
//  • Main-thread only: `record` is called from the panel's main-queue
//    absorb, never from a URLSession callback thread.

import Foundation

let usageLedgerPath =
    NSHomeDirectory() + "/Library/Application Support/VitalsBar/usage-ledger.json"

struct UsageSample: Codable {
    let t: Double            // epoch seconds
    let p: String            // provider
    let rem: Double          // remaining USD at sample time
    let spend: Double        // monotonic consumption counter at sample time
}

struct LedgerEnvelope: Codable {
    var version: Int = 1
    var spend: [String: Double] = [:]        // provider → lifetime counter
    var samples: [UsageSample] = []
}

/// How far the rate can be trusted. Drives wording only — the ink is decided
/// by balance and runway together, and always backed by glyph + verdict text.
enum UsageConfidence: String {
    case learning   // not enough samples yet
    case idle       // evidence exists, nothing is being spent
    case coarse     // only the 24 h window could be measured
    case firm       // the 6 h window could be measured
}

struct UsageEstimate {
    let provider: String
    let burnPerHour: Double?
    let runwayHours: Double?
    let exhaustAt: Date?
    let spentTodayUSD: Double
    let topUps: Int
    let samples: Int
    let confidence: UsageConfidence

    static func learning(_ provider: String, samples: Int) -> UsageEstimate {
        UsageEstimate(provider: provider, burnPerHour: nil, runwayHours: nil,
                      exhaustAt: nil, spentTodayUSD: 0, topUps: 0,
                      samples: samples, confidence: .learning)
    }
}

// MARK: - display helpers (shared with the compact bar)

/// 11.4h / 3d / >14d — never more than a few glyphs, never a decimal day
func runwayText(_ hours: Double) -> String {
    if hours >= 14 * 24 { return ">14d" }
    if hours >= 48 { return String(format: "%.0fd", hours / 24) }
    if hours >= 1 { return String(format: "%.1fh", hours) }
    return String(format: "%.0fm", max(hours * 60, 1))
}

func exhaustText(_ date: Date) -> String {
    let f = DateFormatter()
    f.dateFormat = "EEE HH:mm"
    return f.string(from: date)
}

/// menu-bar width is scarce: same tiers, one significant digit less than the
/// sheet's `runwayText` (the exact figure stays in the sheet and tooltip)
func barRunwayText(_ hours: Double) -> String {
    if hours >= 14 * 24 { return ">14d" }
    if hours >= 48 { return String(format: "%.0fd", hours / 24) }
    if hours >= 10 { return String(format: "%.0fh", hours) }
    if hours >= 1 { return String(format: "%.1fh", hours) }
    return String(format: "%.0fm", max(hours * 60, 1))
}

// MARK: - ledger

final class CreditUsageLedger {
    private let path: String
    private let retentionHours: Double
    private var env: LedgerEnvelope

    init(path: String = usageLedgerPath, retentionHours: Double = 72) {
        self.path = path
        self.retentionHours = retentionHours
        self.env = CreditUsageLedger.load(path) ?? LedgerEnvelope()
        self.env.samples.sort { $0.t < $1.t }      // a hand-edited file stays usable
        prune(now: Date().timeIntervalSince1970)
    }

    // MARK: persistence

    private static func load(_ path: String) -> LedgerEnvelope? {
        guard let data = FileManager.default.contents(atPath: path),
              let env = try? JSONDecoder().decode(LedgerEnvelope.self, from: data)
        else { return nil }
        return env
    }

    private func save() {
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir,
                                                withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(env) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: path)
    }

    /// drop samples outside retention, and cap per provider (newest kept)
    private func prune(now: Double) {
        let cutoff = now - retentionHours * 3600
        env.samples = env.samples.filter { $0.t >= cutoff }
        guard env.samples.count > 4000 else { return }
        var kept: [UsageSample] = []
        kept.reserveCapacity(4000)
        for p in Set(env.samples.map(\.p)) {
            kept.append(contentsOf: env.samples.filter { $0.p == p }.suffix(2000))
        }
        env.samples = kept.sorted { $0.t < $1.t }
    }

    // MARK: recording

    /// Record one balance reading and return the fresh estimate.
    /// `reportedSpend` is the provider's own lifetime `used` figure (0 when
    /// the provider reports none) — it can only ever raise the counter.
    @discardableResult
    func record(provider: String, remaining: Double, reportedSpend: Double,
                shortWindowHours: Double = 6,
                now: Date = Date()) -> UsageEstimate {
        let t = now.timeIntervalSince1970
        let prev = env.samples.last { $0.p == provider }
        let prevCounter = env.spend[provider] ?? 0
        let dropped = prev.map { max($0.rem - remaining, 0) } ?? 0
        let counter = max(prevCounter + dropped, reportedSpend)

        env.spend[provider] = counter
        // insert in time order, not append order: a backfilled history or a
        // backward clock step must not leave the windows reading inside-out
        let sample = UsageSample(t: t, p: provider, rem: remaining, spend: counter)
        let at = env.samples.firstIndex { $0.t > t } ?? env.samples.count
        env.samples.insert(sample, at: at)
        prune(now: t)
        save()
        return estimate(provider: provider, remaining: remaining,
                        now: now, shortWindowHours: shortWindowHours)
    }

    /// Forgetting a provider starts its evidence over; the balance itself
    /// comes from the next poll, not from here.
    func reset(provider: String) {
        env.samples.removeAll { $0.p == provider }
        env.spend.removeValue(forKey: provider)
        save()
    }

    // MARK: estimation

    func estimate(provider: String, remaining: Double, now: Date = Date(),
                  shortWindowHours: Double = 6,
                  longWindowHours: Double = 24) -> UsageEstimate {
        let t = now.timeIntervalSince1970
        let mine = env.samples.filter { $0.p == provider }

        // a configured short window wider than the long one must not invert
        let shortW = max(shortWindowHours, 0.5)
        let longW = max(longWindowHours, shortW)
        let short = window(mine, within: shortW, now: t)
        let long = window(mine, within: longW, now: t)

        // both windows narrowing: 6 h leads, 24 h steadies. A lone short
        // window is still firm evidence; a lone long one is coarse.
        let burn: Double?
        var confidence: UsageConfidence
        switch (short.rate, long.rate) {
        case let (s?, l?):
            burn = s * 0.65 + l * 0.35
            confidence = .firm
        case let (s?, nil):
            burn = s
            confidence = .firm
        case let (nil, l?):
            burn = l
            confidence = .coarse
        case (nil, nil):
            burn = nil
            let grounded = long.count >= 3 && long.spanHours >= 0.33
            confidence = grounded ? .idle : .learning
        }

        var runway: Double?
        var exhaust: Date?
        // a measured-but-negligible rate is idle, not a 40 000-hour runway
        let confidentBurn = burn.flatMap { $0 >= 0.005 ? $0 : nil }
        if burn != nil, confidentBurn == nil { confidence = .idle }
        if let rate = confidentBurn, remaining > 0 {
            runway = remaining / rate
            exhaust = Date(timeIntervalSince1970: t + runway! * 3600)
        }

        return UsageEstimate(
            provider: provider,
            burnPerHour: burn,
            runwayHours: runway,
            exhaustAt: exhaust,
            spentTodayUSD: spent(since: localMidnight(now), samples: mine),
            topUps: topUps(samples: mine, within: longW, now: t),
            samples: long.count,
            confidence: confidence)
    }

    private struct Window { let rate: Double?; let spanHours: Double; let count: Int }

    private func window(_ s: [UsageSample], within hours: Double, now: Double) -> Window {
        let w = s.filter { $0.t >= now - hours * 3600 }
        guard let first = w.first, let last = w.last, w.count >= 3 else {
            return Window(rate: nil, spanHours: 0, count: w.count)
        }
        let span = (last.t - first.t) / 3600
        guard span >= 0.33 else { return Window(rate: nil, spanHours: span, count: w.count) }
        return Window(rate: max(last.spend - first.spend, 0) / span,
                      spanHours: span, count: w.count)
    }

    private func spent(since: Double, samples: [UsageSample]) -> Double {
        let w = samples.filter { $0.t >= since }
        guard let first = w.first, let last = w.last, w.count >= 2 else { return 0 }
        return max(last.spend - first.spend, 0)
    }

    /// a rise in the remaining balance is a top-up, not negative burn
    private func topUps(samples: [UsageSample], within hours: Double, now: Double) -> Int {
        let w = samples.filter { $0.t >= now - hours * 3600 }
        guard w.count >= 2 else { return 0 }
        var n = 0
        for i in 1..<w.count where w[i].rem - w[i - 1].rem > 0.005 { n += 1 }
        return n
    }

    private func localMidnight(_ now: Date) -> Double {
        Calendar.current.startOfDay(for: now).timeIntervalSince1970
    }

    // MARK: export

    func copyJSON() -> String {
        let f = { (v: Double?) -> String in
            guard let v else { return "null" }
            return String(format: "%.4f", v)
        }
        let rows = env.spend.keys.sorted().map { p -> String in
            let e = estimate(provider: p, remaining: 0)   // runway filtered below
            return "{\"provider\":\"\(p)\",\"burn_per_hour\":\(f(e.burnPerHour))," +
                   "\"top_ups\":\(e.topUps),\"samples\":\(e.samples)," +
                   "\"confidence\":\"\(e.confidence.rawValue)\"," +
                   "\"spent_today_usd\":\(f(e.spentTodayUSD))}"
        }
        return "{\"window_hours\":6,\"providers\":[\(rows.joined(separator: ","))]}"
    }
}
