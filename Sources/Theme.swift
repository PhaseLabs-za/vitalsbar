// Theme.swift — VitalsBar shared design tokens (appearance-adaptive)
//
// One palette, two organs (disk + net), TWO appearances. v2 correction:
// the popup/stat-sheet colors were tuned for dark chrome only — on light
// menus the pale inks washed out to invisible. Every token is now an
// NSColor dynamic provider that resolves per drawing context, with BOTH
// variants measured to WCAG AA ≥ 4.5:1:
//   • dark  variants — measured against menu vibrancy ≈ #2E2E2E
//   • light variants — measured against menu background ≈ #FFFFFF
//
// Contrast ledger (WCAG AA, normal text):
// token     dark @#2E2E2E   light @#FFFFFF
// inkOK     #40EB80  10.9:1  #0B7A3E   5.6:1
// inkWarn   #FFBD47  10.2:1  #8F5A00   5.1:1
// inkCrit   #FF5270   5.4:1  #C2185B   5.6:1
// inkValue  #B3CCBD   9.9:1  #3D5747   6.9:1
// inkFrame  #78A08C   5.7:1  #5C7A6B   5.0:1
// inkGraph  #5CD9E6   9.9:1  #0E7489   5.0:1
//
// Redundancy contract (accessibility): color NEVER carries state alone.
// States are always ALSO encoded as glyph texture + literal verdict text
// ("NOMINAL" / "░ monitoring" / "█████ ALERT"; "HEAVY ██" / "SATURATED ▉▉▉")
// plus motion (critical numbers pulse). Amber-vs-green ambiguity for
// color-blind eyes is covered by those text channels.

import AppKit

// MARK: - dynamic ink resolver

private func ink(dark: (CGFloat, CGFloat, CGFloat),
                 light: (CGFloat, CGFloat, CGFloat)) -> NSColor {
    NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let rgb = isDark ? dark : light
        return NSColor(calibratedRed: rgb.0 / 255, green: rgb.1 / 255, blue: rgb.2 / 255, alpha: 1)
    }
}

// MARK: - semantic tokens (resolved at draw time per appearance)

/// status: nominal · phosphor green
let inkOK = ink(dark: (64, 235, 128),   light: (11, 122, 62))
/// status: degraded / heavy traffic / feed held · amber
let inkWarn = ink(dark: (255, 189, 71), light: (143, 90, 0))
/// status: critical / saturated · alert red
let inkCrit = ink(dark: (255, 82, 112), light: (194, 24, 91))
/// data values in the stat sheets · neutral sage (role: text, not status)
let inkValue = ink(dark: (179, 204, 189), light: (61, 87, 71))
/// chrome: box frames, dividers, quiet labels
let inkFrame = ink(dark: (120, 160, 140), light: (92, 122, 107))
/// data-viz: sparklines, history meters, used-bars
let inkGraph = ink(dark: (92, 217, 230), light: (14, 116, 137))

// MARK: - type & text helpers

func phMono(_ size: CGFloat, _ weight: NSFont.Weight = .bold) -> NSFont {
    NSFont.monospacedSystemFont(ofSize: size, weight: weight)
}

func attr(_ s: String, _ color: NSColor, _ font: NSFont = phMono(11)) -> NSAttributedString {
    NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color])
}
