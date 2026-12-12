#!/usr/bin/env bash
# Tests the Control guard in dictation-sidecar.swift: which Control presses reach Raycast.
# Compiles the HotkeyGuard struct (between its MARK lines) together with the cases below.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
sed -n '/^\/\/ MARK: - HotkeyGuard$/,/^\/\/ MARK: - end HotkeyGuard$/p' "${1:-dictation-sidecar.swift}" >"$tmp/guard.swift"
[[ -s "$tmp/guard.swift" ]] || { echo "FAIL: no HotkeyGuard section in dictation-sidecar.swift"; exit 1; }
cat >"$tmp/main.swift" <<'SWIFT'
import Foundation
var failures = 0
func expect(_ got: HotkeyGuard.Verdict, _ want: HotkeyGuard.Verdict, _ what: String) {
    if got == want { print("ok    \(what)") } else { print("FAIL  \(what): got \(got), want \(want)"); failures += 1 }
}

// 2026-12-12 bug: the stop press's release was swallowed, so Raycast never saw it,
// kept recording, and every later Control press was swallowed too.
var g = HotkeyGuard()
g.sessionBegan(at: 0)
expect(g.handle(down: true, at: 5.0), .pass, "stop press: down reaches Raycast")
expect(g.handle(down: false, at: 5.1), .passAndStop, "stop press: release reaches Raycast and starts finishing")
expect(g.handle(down: true, at: 6.0), .swallow, "press while finishing: down held back")
expect(g.handle(down: false, at: 6.1), .swallow, "press while finishing: its release held back too")
g.sessionEnded()
expect(g.handle(down: true, at: 9.0), .pass, "after the paste: a new press starts a new dictation")
expect(g.handle(down: false, at: 9.1), .pass, "after the paste: its release passes")

// The press that started the dictation is not a stop.
g = HotkeyGuard()
g.sessionBegan(at: 0)
expect(g.handle(down: false, at: 0.1), .pass, "start press released just after the pill appeared")

// Hold-to-talk: the down came before the pill; letting go is the stop.
g = HotkeyGuard()
g.sessionBegan(at: 0)
expect(g.handle(down: false, at: 4.0), .passAndStop, "hold-to-talk release starts finishing")

// Control used in a shortcut (Ctrl+A) while dictating is not a stop.
g = HotkeyGuard()
g.sessionBegan(at: 0)
expect(g.handle(down: true, at: 3.0), .pass, "shortcut: Control down")
g.otherKeyPressed()
expect(g.handle(down: false, at: 3.2), .pass, "shortcut: Control up is not a stop")
expect(g.handle(down: true, at: 5.0), .pass, "real stop after a shortcut: down")
expect(g.handle(down: false, at: 5.1), .passAndStop, "real stop after a shortcut: release")

// A press held back while finishing whose release comes after the paste stays held back,
// so Raycast never sees a release without its press.
g = HotkeyGuard()
g.sessionBegan(at: 0)
_ = g.handle(down: true, at: 5.0); _ = g.handle(down: false, at: 5.1)
expect(g.handle(down: true, at: 6.0), .swallow, "press during finishing")
g.sessionEnded()
expect(g.handle(down: false, at: 6.5), .swallow, "its release after the paste")

// No dictation on screen: never touch Control.
g = HotkeyGuard()
expect(g.handle(down: true, at: 1), .pass, "no session: down")
expect(g.handle(down: false, at: 1.1), .pass, "no session: up")

// Double-tap hotkey (Raycast set to press Control twice). 2026-12-12 bug: the first tap of the
// stop counted as the stop, so the second tap was held back and Raycast kept recording.
var d = HotkeyGuard(doubleTap: true)
d.sessionBegan(at: 0)
expect(d.handle(down: true, at: 5.0), .pass, "double: first tap down")
expect(d.handle(down: false, at: 5.1), .pass, "double: first tap up is not yet the stop")
expect(d.handle(down: true, at: 5.25), .pass, "double: second tap down reaches Raycast")
expect(d.handle(down: false, at: 5.35), .passAndStop, "double: second tap up is the stop")
expect(d.handle(down: true, at: 6.0), .swallow, "double: a press while finishing is held back")
expect(d.handle(down: false, at: 6.1), .swallow, "double: and its release")

// Two single taps far apart are not a double tap.
d = HotkeyGuard(doubleTap: true)
d.sessionBegan(at: 0)
_ = d.handle(down: true, at: 5.0)
expect(d.handle(down: false, at: 5.1), .pass, "double: lone tap")
_ = d.handle(down: true, at: 8.0)
expect(d.handle(down: false, at: 8.1), .pass, "double: another lone tap 3 s later is not a stop")
_ = d.handle(down: true, at: 8.3)
expect(d.handle(down: false, at: 8.4), .passAndStop, "double: its quick second tap is")

// The double tap that started the dictation is not a stop, even if its second tap ends after the pill.
d = HotkeyGuard(doubleTap: true)
d.sessionBegan(at: 0)
expect(d.handle(down: false, at: 0.1), .pass, "double: start tap released just after the pill")
expect(d.handle(down: true, at: 0.6), .pass, "double: next tap down")
expect(d.handle(down: false, at: 0.7), .pass, "double: one tap after the start is not a stop")

if failures > 0 { print("\(failures) failed"); exit(1) }
print("all passed")
SWIFT
swiftc "$tmp/guard.swift" "$tmp/main.swift" -o "$tmp/test" 2>&1 | grep -v warning || true
"$tmp/test"
