#!/usr/bin/env bash
# Tests which Raycast windows dictation-sidecar.swift takes for the dictation pill.
# Compiles the PillFilter section (between its MARK lines) together with the cases below.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
{ echo "import CoreGraphics"; sed -n '/^\/\/ MARK: - PillFilter$/,/^\/\/ MARK: - end PillFilter$/p' "${1:-dictation-sidecar.swift}"; } >"$tmp/filter.swift"
grep -q isDictationPill "$tmp/filter.swift" || { echo "FAIL: no PillFilter section in dictation-sidecar.swift"; exit 1; }
cat >"$tmp/main.swift" <<'SWIFT'
import Foundation
var failures = 0
func expect(_ got: Bool, _ want: Bool, _ what: String) {
    if got == want { print("ok    \(what)") } else { print("FAIL  \(what): got \(got), want \(want)"); failures += 1 }
}

// The dictation pill: every one of the 34 seen in the log on 2026-12-12 was 120x36 at layer 101.
expect(isDictationPill(layer: 101, width: 120, height: 36), true, "Raycast Dictation pill 120x36")

// 2026-12-13 bug: Raycast's HUD toast (a no-view command such as Toggle Keyboard Brightness)
// is also a layer-101 window, 52 tall. It was taken for the pill: the panel opened, the mic
// went on and the HUD was moved behind the panel. Sizes from the log: 232x52, 267x52, 280x52.
expect(isDictationPill(layer: 101, width: 232, height: 52), false, "HUD toast 232x52")
expect(isDictationPill(layer: 101, width: 267, height: 52), false, "HUD toast 267x52")
expect(isDictationPill(layer: 101, width: 280, height: 52), false, "HUD toast 280x52")
expect(isDictationPill(layer: 101, width: 120, height: 52), false, "a short HUD toast, as narrow as the pill")

// Other Raycast windows.
expect(isDictationPill(layer: 8, width: 750, height: 475), false, "Raycast main window")
expect(isDictationPill(layer: 8, width: 120, height: 36), false, "pill-sized window on another layer")

if failures > 0 { print("\(failures) failed"); exit(1) }
print("all passed")
SWIFT
swiftc "$tmp/filter.swift" "$tmp/main.swift" -o "$tmp/test" 2>&1 | grep -v warning || true
"$tmp/test"
