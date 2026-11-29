# VitalsBar

**VitalsBar** is a native macOS menu-bar instrument that renders your machine's
five essential signs — disk, network, LLM credit balance, battery, and memory
pressure — as live phosphor gauges in the style of a vintage terminal. It is
one small binary written in pure Swift/AppKit: no frameworks, no Electron, no
subprocess scraping — every number is read straight from the kernel
(route-table sysctls, mach traps, IOKit blobs) once per second on a single
shared clock.

Where most system monitors open a window, VitalsBar lives in the
menu bar: a one-glance gauge per organ, a detailed teletype-style status
sheet in each menu, thresholds that escalate green → amber → red with the
value never encoded by color alone (glyphs, text verdicts and pulsing motion
carry every state), and a one-click disk sweeper that reclaims cache space
without ever opening Finder. A companion "starter" icon watches over the
whole suite with a 5-second heartbeat and can revive it — or flip all five
gauges into a single compact item — from a menu that never dies.

Built for people who keep a terminal open and like their machine to speak
the same language: monospaced, box-drawn, and honest about what it knows.

```
 ┌ disk ────────────────────────┐  ┌ net ────────────────────────┐  ┌ credits ────────┐
 │ [█████░░░░░] 213.4G_         │  │ ▼ 512K/s ▲ 128K/s ▏▁▃▅█_    │  │ ❖ $38.25 ▏███_  │
 │  status sheet + sweeper      │  │  sparklines + session rx/tx │  │  balance sheet  │
 └──────────────────────────────┘  └─────────────────────────────┘  └─────────────────┘
 ┌ power ───────────────────────┐  ┌ memory ────────────────────────┐
 │ [▮▮▮▮▮▮▯▯▯▯] 75% charging_   │  │ ▥ [█████░░░░] 8.6G ▏Δ5.4G_     │
 │  IOKit charge + time-remain  │  │  host_statistics64 + swap      │
 └──────────────────────────────┘  └────────────────────────────────┘

 compact mode — all five organs in a single item, ▏-separated,
 the trailing cursor inked by the worst organ's status:

 [██░]213.4G ▏ ▼512K/s ▲128K/s ▏ ❖$16 ▏ ▮75%⚡ ▏ ▥████░8.6G_
```

## Origin

Consolidated from two former standalone menu-bar apps:

| Legacy app | Kept as | Notes |
|---|---|---|
| **DiskPeek** | `Sources/DiskMonitor.swift` | Disk gauge + cleansweep.sh purge flow |
| **NetPulse** | `Sources/NetMonitor.swift` | Kernel-counter throughput monitor |

Legacy sources are archived under `legacy/`.

---

## User guide

### Install

```bash
./build.sh                                   # builds both apps + loads agents
# or from scratch on a new machine:
./build.sh && ditto build/VitalsBar.app /Applications/ \
  && launchctl load ~/Library/LaunchAgents/local.raven.vitalsbar.plist
```

`build.sh` compiles both binaries with `swiftc -O`, ad-hoc codesigns them,
deploys runtime support files, and loads the two LaunchAgents. Requirements:
macOS 12+, Xcode command-line tools (`xcode-select --install`) or full Xcode.

Note for builders: `build.sh` passes an explicit Swift target
(`-target arm64-apple-macos12.0`). Without it, recent toolchains stamp the
*build host's* OS version into the Mach-O (`minos`), which LaunchServices
enforces over `Info.plist`'s `LSMinimumSystemVersion` — producing binaries
that bounce with "You can't use this version of the application with this
version of macOS" on anything older than the build machine. Intel hosts:
swap the arch in the target (`x86_64-apple-macos12.0`).

### The five organs

Each organ is a menu-bar item: a live gauge in the bar, a detailed sheet in
its menu. All items share one 1 Hz clock; cursor `_` blinks in phase.

| Organ | Bar shows | Menu sheet shows |
|---|---|---|
| **Disk** `[█████░░░░░]213.4G_` | free-space gauge | used/total, % free, purgeable, verdict; **SWEEP TARGETS** submenu → one-click cache purges (via `cleansweep.sh`), full sweep, cleanup log |
| **Net** `▼512K/s ▲128K/s ▏▁▃▅█_` | down/up rates + 60 s sparkline | rates, peaks, session totals Σ, per-interface boot counters, status (NOMINAL / HEAVY ██ / SATURATED ▉▉▉), `> copy_rates_json` |
| **Credits** `❖ $16.11 ▏████░░░░_` | LLM API credit balance | per-provider balance/used, trend sparkline, verdict; `> refresh_now` ⌘R, `> open_credits.json` ⌘O |
| **Power** `[▮▮▮▮▮▮▯▯▯▯]75%⚡_` | charge gauge + bolt | source (AC/battery/charging), time remaining, thresholds, `> open_battery_settings` ⌘B |
| **Memory** `▥ [█████░░░░]8.6G ▏Δ5.4G_` | used gauge + swap | installed physical, used, available, swap, verdict (NOMINAL / STRAINED ░ / PRESSURE ███), `> open_activity_monitor` ⌘M |
| **Cost** `Σ$47.21_` | month-to-date cloud spend | per-provider MTD (Railway, AWS), projection to period end, verdict; `> refresh_now` ⌘R, `> open_costs.json` ⌘O |

### Color & redundancy

Ink is semantic — green `inkOK`, amber `inkWarn`, red `inkCrit` — with every
threshold judged per-organ (disk < 25 GB / < 10 GB; credits < $10 / < $3;
battery < 25% / < 10%; memory by swap growth ≥ 4 GB / ≥ 8 GB; cost > $150 /
> $300 MTD). Color never carries state alone: every verdict also has glyph
texture (█░ ▮▯), literal text ("NOMINAL" / "HEAVY ██" / "LOW ███ TOP UP
SOON"), and motion — critical values pulse bright/deep on the shared clock.

### Cost monitoring (Railway + AWS)

The **Cost organ** shows month-to-date spend aggregated across enabled
providers (bar: `Σ$47.21_`; sheet breaks it down and projects the cycle-end
total from your daily burn rate). Configure secrets in
`~/Library/Application Support/VitalsBar/costs.json` (mode 600, template
deployed by `build.sh`):

```json
{
  "pollSeconds": 900,
  "warnOverMTDUSD": 150,
  "dangerOverMTDUSD": 300,
  "railway": { "apiToken": "…account (rlwy_acct_) or workspace (rlwy_wksp_) token from Account → API Tokens…",
               "workspaceId": "optional — set to skip auto-discovery" },
  "aws": { "region": "us-east-1",
           "accessKeyId": "…IAM key with ce:GetCostAndUsage…",
           "secretAccessKey": "…" }
}
```

- **Railway**: GraphQL, token-type aware — account tokens (`rlwy_acct_…`)
  read `me → workspaces → customer → currentUsage`; workspace tokens
  (`rlwy_wksp_…`) can't touch the account-scoped `me` root, so the app
  discovers the workspace id from `projects` and reads
  `workspace(workspaceId:) → customer → currentUsage` instead. Unknown token
  prefixes try the account path and fall back to discovery. The sheet labels
  the cycle with the provider's real `billingPeriod` (Railway bills on
  anniversary dates, not calendar months — verified live).
- **AWS**: Cost Explorer `GetCostAndUsage` (UnblendedCost, monthly), signed
  in-process with SigV4/CryptoKit — no boto, no subprocess. IAM policy needs
  only `ce:GetCostAndUsage`.

Each provider activates independently via the widget toggles (below); a
provider with no toggle and no credentials stays invisible.

### Widget activation toggles

Seven widgets — disk, net, credits, power, memory, cost: railway, cost: aws —
each has an on/off switch in the starter menu:
**⏻ → `> widgets ▸`**, rows marked `◉` (on) / `○` (off). Clicking flips the
flag and restarts the main app so it re-applies at launch (the same
bounce-to-apply contract as the display toggle). Disabled organs drop their
menu-bar item and compact fragment entirely; dormant cost providers stop
polling. State persists in `settings.json`'s `"widgets"` object — absent keys
default to on.

### Display modes: expanded ↔ compact

Five items eat menu-bar estate. Flip to **compact mode** — one item, all five
organs as fragments separated by `▏`, trailing `_` cursor inked by the *worst*
organ's status:

- **Anywhere:** every organ menu and the compact root menu carry
  `> compact_organs (relaunch)` / `> expand_organs (relaunch)` at the bottom (⌘X)
- **Starter menu:** the `⏻` power-button icon has
  `> compact_organs (restarts vb)` under the start/restart items — this works
  even when the main app is stopped

Flipping rewrites `settings.json` and relaunches; the LaunchAgent brings the
app back in the new mode within ~1 s. Force a mode by editing:

```jsonc
// ~/Library/Application Support/VitalsBar/settings.json
{ "compact": true }
```

### The starter (⏻ icon)

`Starter.app` is a companion menu-bar icon whose entire job is keeping
VitalsBar alive and revivable:

- `●` green dot = main app running, `○` amber = stopped (tooltip says REVIVE)
- `> start_vitalsbar` ⌘S / `> restart_vitalsbar` ⌘R
- Its 5 s watchdog heartbeats the main app even if the main LaunchAgent is
  unloaded; its own agent means the icon itself never dies
- Triple safety net: main-agent KeepAlive (kills/quits healed < 4 s),
  starter-agent KeepAlive, watchdog heartbeat

### Credits setup

Configure an API key (OpenRouter supported today — more providers slot into
the same switch):

```bash
$EDITOR "~/Library/Application Support/VitalsBar/credits.json"
```

```json
{
  "pollSeconds": 300,
  "warnBelowUSD": 10,
  "dangerBelowUSD": 3,
  "providers": [{ "name": "openrouter", "apiKey": "sk-or-v1-…" }]
}
```

Then `> refresh_now` from the credits menu. Failed polls keep the last good
balance and surface the error inline in the sheet.

### Disk sweeper

The disk organ's **SWEEP TARGETS** submenu is powered by
`support/cleansweep.sh` (deployed to
`~/Library/Application Support/VitalsBar/` on build). Opening it scans the
usual suspects — Xcode DerivedData, Gradle/npm/pip/cargo caches, simulator
runtimes, project `node_modules`/`build`/`dist` strata — and lists each zone
with its size; click one to purge it in Terminal, or `> run_full_sweep.sh`
for the interactive cleaner. Every deletion is logged to
`~/Library/Logs/diskpeek/cleanup.log` (legacy path kept so history carries
over).

### Files & logs

| Path | Purpose |
|---|---|
| `~/Library/Application Support/VitalsBar/settings.json` | display mode (`compact`) |
| `~/Library/Application Support/VitalsBar/credits.json` | provider API keys (mode 600) |
| `~/Library/Application Support/VitalsBar/cleansweep.sh` | sweeper engine |
| `~/Library/Logs/diskpeek/cleanup.log` | purge history |
| `~/Library/LaunchAgents/local.raven.vitalsbar(.starter).plist` | the two agents |

### Quitting / uninstalling

Either organ's `> exit_vitalsbar` (⌘Q) — the LaunchAgent or the starter's
watchdog will promptly revive it; to actually retire the suite:

```bash
launchctl unload ~/Library/LaunchAgents/local.raven.vitalsbar.plist
launchctl unload ~/Library/LaunchAgents/local.raven.vitalsbar.starter.plist
# then remove /Applications/VitalsBar.app, /Applications/Starter.app,
# the two plists, and ~/Library/Application Support/VitalsBar/ if desired
```

---

## Architecture notes

```
VitalsBar/
├── Sources/
│   ├── Theme.swift          ← the ONLY place colors are defined (semantic tokens)
│   ├── VitalsSettings.swift ← settings store shared by app + starter binaries
│   ├── DiskMonitor.swift    ← disk vitals (was DiskPeek)
│   ├── NetMonitor.swift     ← network vitals (was NetPulse)
│   ├── CreditMonitor.swift  ← LLM API credit balance (OpenRouter today)
│   ├── BatteryMonitor.swift ← power vitals (IOKit power sources, IOPSKeys.h)
│   ├── MemoryMonitor.swift  ← memory pressure (host_statistics64 + swap)
│   ├── CostMonitor.swift    ← cloud MTD spend (Railway GraphQL + AWS CE/SigV4)
│   ├── CompactBar.swift     ← single-item mode + shared display-mode toggle
│   ├── starter.swift        ← companion resurrection icon + widget toggles (built as Starter.app)
│   └── main.swift           ← single NSApplication, five panels, one 1 Hz clock
├── support/
│   ├── cleansweep.sh        ← sweep script (deployed to Application Support)
│   ├── credits.example.json ← credits config template
│   └── costs.example.json   ← cost config template (Railway/AWS keys)
├── build.sh                 ← swiftc → build/{VitalsBar,Starter}.app + agents
├── legacy/                  ← original per-app sources, kept for reference
└── README.md
```

Design rules the codebase holds itself to:

- **One clock.** Every panel ticks from the single 1 Hz Timer; blink
  ownership is per-panel (`tick()` toggles its own blink exactly once —
  double-toggling freezes the animation; this bug has bitten twice).
- **Theme tokens only.** No module hardcodes a color; both light/dark
  variants of every token are WCAG-AA verified (ledger in `Theme.swift`).
- **Kernel/API over subprocess.** `sysctl(NET_RT_IFLIST2)` route-table walks,
  `host_statistics64` mach traps, `IOPSCopyPowerSourcesInfo` blobs — no
  `pmset`/`vm_stat` scraping.
- **Probe wire shapes first.** Parse only what a live probe showed
  (OpenRouter's `total_usage`, `vm_kernel_page_size` = 16384 on Apple Silicon,
  minute-valued IOPS time fields). Field-name assumptions have caused two
  real bugs; don't trust memory, trust the probe.

## Color system

Single source of truth: `Sources/Theme.swift`. All values verified ≥ 4.5:1
(WCAG AA) against dark menu-bar vibrancy (#2E2E2E) *and* light menus
(#FFFFFF) — full ledger in the file header.
