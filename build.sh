#!/usr/bin/env bash
# Build the tools and (re)sign the app bundles.
#
# The bundle is not cosmetic. macOS grants `kTCCServiceAudioCapture` and
# microphone access to a *code-signed bundle identity*, and only when the
# process is launched through LaunchServices (`open -a`). A bare binary run from
# a shell is silently handed digital silence instead of audio — no error, no
# prompt, just zeroes.
#
# NOTE: an ad-hoc signature's identity includes the code hash, so a rebuild can
# invalidate an existing TCC grant. If recordings suddenly go silent after a
# rebuild, re-approve the bundle (see README, "When it goes silent").
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

echo "building audioprocs (who is using audio, no permissions needed)…"
swiftc -O audioprocs.swift -o audioprocs

echo "building audiotap (system + mic capture)…"
# objc_try.m is an Objective-C exception shim: AVFoundation throws NSExceptions
# that Swift cannot catch, and an uncaught one takes the whole capture with it.
clang -fobjc-arc -O2 -c objc_try.m -o objc_try.o
swiftc -O audiotap.swift objc_try.o -import-objc-header objc_try.h -o audiotap
rm -f objc_try.o

echo "assembling AudioTap.app…"
mkdir -p AudioTap.app/Contents/MacOS
cp audiotap AudioTap.app/Contents/MacOS/audiotap

codesign --force --sign - --identifier dev.audiotap.audiotap AudioTap.app

if [[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 26 ]]; then
  echo "testing the dictation-sidecar Control guard…"
  tests/hotkey-guard-test.sh >/dev/null || { tests/hotkey-guard-test.sh | grep FAIL; exit 1; }
  echo "testing which Raycast windows count as the dictation pill…"
  tests/pill-filter-test.sh >/dev/null || { tests/pill-filter-test.sh | grep FAIL; exit 1; }
  echo "building dictation-sidecar (live transcript panel, macOS 26+)…"
  swiftc -O dictation-sidecar.swift -o dictation-sidecar
  mkdir -p DictationSidecar.app/Contents/MacOS
  cp dictation-sidecar DictationSidecar.app/Contents/MacOS/dictation-sidecar
  # Ad-hoc signatures change with every build, and macOS then drops the Accessibility grant.
  # A local self-signed identity named "audiotap local signing" (./setup.sh offers to make one)
  # keeps the signature stable, so the grant survives rebuilds.
  sign_id="$(security find-identity -p codesigning 2>/dev/null | awk -F'"' '/"audiotap local signing"/{split($1, a, " "); print a[2]; exit}')"
  codesign --force --sign "${sign_id:--}" --identifier dev.audiotap.dictation-sidecar DictationSidecar.app
else
  echo "skipping dictation-sidecar: needs macOS 26+ (Apple's SpeechTranscriber)"
fi

echo
echo "built:"
echo "  $(pwd)/audioprocs"
echo "  $(pwd)/AudioTap.app"
[[ -d DictationSidecar.app/Contents/MacOS ]] && echo "  $(pwd)/DictationSidecar.app"
codesign -dv AudioTap.app 2>&1 | grep -E "Identifier|Signature"
