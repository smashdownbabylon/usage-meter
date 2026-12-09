#!/bin/zsh
# Renders the menu-bar panel to PNGs (docs/images) with made-up example figures.
# It compiles a copy of UsageMeter.swift with live sampling, the Keychain read and
# the network request switched off, so nothing real is read or shown.
#
#   tools/render_screenshots.sh            writes docs/images/*.png
set -euo pipefail
cd "$(dirname "$0")/.."
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
python3 - UsageMeter.swift "$WORK/App.swift" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
def once(old, new):
    global s
    assert s.count(old) == 1, old
    s = s.replace(old, new)
once("@main\nstruct UsageMeterApp", "struct UsageMeterApp")
# No timers, sampling, Keychain read or network: the values are set by hand below.
s, n = re.subn(r"\n    init\(\) \{\n.*?\n    \}\n", "\n    init() {}\n", s, flags=re.S)
assert n == 2, n
open(sys.argv[2], "w").write(s)
PY
cat > "$WORK/Render.swift" <<'SWIFT'
import SwiftUI
import AppKit

@MainActor func render(collapsed: Bool, to path: String) {
    UserDefaults.standard.set(collapsed, forKey: "macCollapsed")
    let s = Sampler()
    s.cpu = 0.23
    s.cpuHistory = (0..<60).map { (i: Int) -> Double in
        let x = Double(i)
        let wave: Double = 0.09 * sin(x / 5) + 0.06 * sin(x / 1.7)
        let bump: Double = i > 48 ? 0.08 : 0
        return 0.14 + wave + bump
    }
    s.memTotal = 32 << 30; s.memUsed = UInt64(18.4 * 1_073_741_824)
    s.diskTotal = 494 << 30; s.diskUsed = 312 << 30
    s.netIn = 1_240_000; s.netOut = 86_000
    let c = ClaudeUsage()
    c.status = nil
    let cal = Calendar.current
    let today = cal.date(bySettingHour: 23, minute: 0, second: 0, of: Date())!
    let nextWeek = cal.date(byAdding: .day, value: 4, to: cal.date(bySettingHour: 9, minute: 0, second: 0, of: Date())!)!
    c.bars = [LimitBar(id: "five_hour", label: "Session", pct: 34, resets: today),
              LimitBar(id: "seven_day", label: "Week", pct: 61, resets: nextWeek),
              LimitBar(id: "seven_day_sonnet", label: "Week · Sonnet", pct: 12, resets: nextWeek)]
    let view = ContentView(inMenu: true).environmentObject(s).environmentObject(c)
    let r = ImageRenderer(content: view)
    r.scale = 3
    guard let img = r.nsImage, let tiff = img.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:])
    else { fatalError("render failed") }
    try! png.write(to: URL(fileURLWithPath: path))
    print("wrote", path, rep.pixelsWide, "x", rep.pixelsHigh)
}

@main struct Main {
    @MainActor static func main() {
        _ = NSApplication.shared
        render(collapsed: false, to: "docs/images/panel.png")
        render(collapsed: true, to: "docs/images/panel-collapsed.png")
    }
}
SWIFT
mkdir -p docs/images
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos15.0 "$WORK/App.swift" "$WORK/Render.swift" -o "$WORK/render"
"$WORK/render"
