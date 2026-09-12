#!/usr/bin/env bash
# Build both tools and (re)sign the app bundle.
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

echo
echo "built:"
echo "  $(pwd)/audioprocs"
echo "  $(pwd)/AudioTap.app"
codesign -dv AudioTap.app 2>&1 | grep -E "Identifier|Signature"
