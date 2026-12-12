#!/usr/bin/env bash
# setup.sh: asks about your Mac and how you dictate, then builds and sets up only what fits.
#
#   ./setup.sh            ask, build, set up
#   ./setup.sh --dry-run  ask and print the plan; change nothing
#   ./setup.sh --restart  restart the panel with the settings you picked (after granting Accessibility)
#
# Safe to re-run: it replaces its own login item and restarts the panel.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"
HERE="$(pwd)"

DRY=0
[[ "${1:-}" == "--dry-run" ]] && DRY=1

SIDECAR_ID="dev.audiotap.dictation-sidecar"
AGENT="$HOME/Library/LaunchAgents/$SIDECAR_ID.plist"
LOG="$HOME/Library/Logs/audiotap/dictation-sidecar.log"

if [[ "${1:-}" == "--restart" ]]; then
  osascript -e "tell application id \"$SIDECAR_ID\" to quit" >/dev/null 2>&1 || true
  sleep 1
  if [[ -f "$AGENT" ]]; then
    launchctl kickstart "gui/$(id -u)/$SIDECAR_ID"
    sleep 2
    tail -2 "$LOG"
  else
    echo "No login item found; run ./setup.sh to set the panel up."
  fi
  exit 0
fi

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
say() { printf '%s\n' "$*"; }
ask() { # ask "question" [default]  -> REPLY
  local a
  if [[ -n "${2:-}" ]]; then printf '%s [%s] ' "$1" "$2"; else printf '%s ' "$1"; fi
  IFS= read -r a || a=""
  REPLY="${a:-${2:-}}"
}
yes_no() { ask "$1 (y/n)" "$2"; [[ "$REPLY" =~ ^[Yy] ]]; }
run() { if (( DRY )); then say "  (dry run) would run: $*"; else "$@"; fi; }
pause() { (( DRY )) && return 0; ask "$1 Press Enter when done."; }

bundle_id_of() { /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null || true; }
find_app() { # find_app "Name" -> path or nothing
  local dir
  for dir in /Applications "$HOME/Applications" /Applications/Utilities; do
    [[ -d "$dir/$1.app" ]] && { say "$dir/$1.app"; return 0; }
  done
  return 0
}

# ---------------------------------------------------------------------------
bold "audiotap setup"
say "A few questions about your Mac and how you work, then it builds only what fits."
(( DRY )) && say "(dry run: nothing is built, installed or started)"
say

# 1. The Mac -----------------------------------------------------------------
os="$(sw_vers -productVersion)"
major="${os%%.*}"
minor="$(cut -d. -f2 <<<"$os")"
minor="${minor:-0}"
can_record=0
{ (( major > 14 )) || { (( major == 14 )) && (( minor >= 2 )); }; } && can_record=1
can_sidecar=0
(( major >= 26 )) && can_sidecar=1

bold "1. Your Mac"
say "  macOS $os on $(uname -m)"
say "  meeting recording (macOS 14.2+):      $( ((can_record)) && echo yes || echo 'no, needs macOS 14.2 or newer')"
say "  live dictation panel (macOS 26+):     $( ((can_sidecar)) && echo yes || echo 'no, needs macOS 26 or newer')"
if ! xcode-select -p >/dev/null 2>&1; then
  say
  say "  The Xcode command line tools are missing; they compile the Swift tools here."
  if yes_no "  Install them now? A macOS dialog opens." "y"; then
    run xcode-select --install || true
    say "  Run ./setup.sh again once that install finishes."
  fi
  exit 1
fi
say "  Xcode command line tools:             yes"
say
if (( !can_record )); then
  say "Nothing here runs on macOS $os. Update macOS and run this again."
  exit 1
fi

# 2. What do you want --------------------------------------------------------
bold "2. What do you want?"
say "  1) See my words live while I dictate (a panel that shows the text as I speak)"
say "  2) Record meetings: system audio and my mic, as two WAV files"
say "  3) Both"
want_sidecar=0; want_record=0
while :; do
  ask "  Pick 1, 2 or 3:" "$( ((can_sidecar)) && echo 1 || echo 2)"
  case "$REPLY" in
    1) want_sidecar=1 ;;
    2) want_record=1 ;;
    3) want_sidecar=1; want_record=1 ;;
    *) say "  Type 1, 2 or 3."; continue ;;
  esac
  break
done
if (( want_sidecar && !can_sidecar )); then
  say "  The live panel needs macOS 26 (Apple's on-device SpeechTranscriber). Skipping it."
  want_sidecar=0
  (( want_record )) || exit 1
fi
say

# 3. Dictation tool ----------------------------------------------------------
sidecar_args=()
needs_accessibility=0
tool_name=""; tool_id=""
if (( want_sidecar )); then
  bold "3. Which dictation tool do you use?"
  say "  The panel only shows your words; your tool still types the real text."
  names=(); paths=()
  for n in "Raycast" "Wispr Flow" "Superwhisper" "TypeWhisper" "MacWhisper" "VoiceInk"; do
    p="$(find_app "$n")"
    [[ -n "$p" ]] && { names+=("$n"); paths+=("$p"); }
  done
  if (( ${#names[@]} )); then say "  Found on this Mac:"; else say "  None of the usual tools are installed."; fi
  i=1
  for n in ${names[@]+"${names[@]}"}; do say "  $i) $n"; i=$((i + 1)); done
  other=$i; builtin_dictation=$((i + 1))
  say "  $other) Another app"
  say "  $builtin_dictation) macOS's own Dictation (press Fn or the mic key)"
  while :; do
    ask "  Pick a number:" "1"
    [[ "$REPLY" =~ ^[0-9]+$ ]] && (( REPLY >= 1 && REPLY <= builtin_dictation )) && break
    say "  Type a number from the list."
  done
  pick="$REPLY"

  if (( pick == builtin_dictation )); then
    say "  macOS Dictation runs inside the system, not as one app the panel can follow,"
    say "  so it is not supported yet. Skipping the panel."
    want_sidecar=0
  else
    if (( pick == other )); then
      ask "  The app's name, as it shows in /Applications (e.g. Superwhisper):"
      p="$(find_app "$REPLY")"
      if [[ -z "$p" ]]; then
        say "  Could not find \"$REPLY.app\". Skipping the panel; run this again with the exact name."
        want_sidecar=0
      else
        tool_name="$REPLY"; tool_id="$(bundle_id_of "$p")"
      fi
    else
      tool_name="${names[$((pick - 1))]}"; tool_id="$(bundle_id_of "${paths[$((pick - 1))]}")"
    fi
  fi

  if (( want_sidecar )) && [[ "$tool_name" == "Raycast" ]]; then
    say
    say "  Raycast mode: the panel follows Raycast's dictation pill and tucks the pill behind it."
    say "  Which key starts Raycast Dictation?"
    say "  1) A single press of Control"
    say "  2) Control pressed twice quickly"
    say "  3) Something else"
    ask "  Pick 1, 2 or 3:" "1"
    case "$REPLY" in
      1) sidecar_args=(raycast --hotkey control) ;;
      2) sidecar_args=(raycast --hotkey double-control) ;;
      *) sidecar_args=(raycast --hotkey none) ;;
    esac
    if [[ "${sidecar_args[2]}" != "none" ]]; then
      say "  Your stop press reaches Raycast as usual. After it, Control presses are held back"
      say "  until the text is pasted, so a new dictation can't start over the one finishing."
    fi
    needs_accessibility=1
  elif (( want_sidecar )); then
    if [[ -z "$tool_id" ]]; then
      say "  Could not read $tool_name's bundle id. Skipping the panel."
      want_sidecar=0
    else
      sidecar_args=(app "$tool_id")
      say
      say "  The panel shows while $tool_name ($tool_id) holds the microphone."
      say "  That works if $tool_name opens the mic only while you dictate. If the panel"
      say "  stays up all the time, $tool_name keeps the mic open: look in its settings"
      say "  for an option that keeps the microphone warm or always on, and turn it off."
    fi
  fi
  say
fi

if (( !want_sidecar && !want_record )); then
  say "Nothing to set up. Run ./setup.sh again to pick something else."
  exit 0
fi

# 4. Start at login ----------------------------------------------------------
at_login=0
if (( want_sidecar )); then
  bold "4. Start the panel when you log in?"
  yes_no "  Start it at login" "y" && at_login=1
  say
fi

# Plan -----------------------------------------------------------------------
bold "Plan"
(( want_sidecar )) && say "  - build DictationSidecar.app and run it as: dictation-sidecar ${sidecar_args[*]}"
(( want_sidecar && at_login )) && say "  - add a login item: $AGENT"
(( want_record )) && say "  - build AudioTap.app (recording) and audioprocs (who holds the mic)"
say
if (( DRY )); then say "Dry run: stopping here."; exit 0; fi
yes_no "Go ahead?" "y" || { say "Nothing changed."; exit 0; }
say

# Build ----------------------------------------------------------------------
bold "Building"
build_log="$(mktemp)"
if ! ./build.sh >"$build_log" 2>&1; then
  tail -30 "$build_log"
  say "Build failed. Full output: $build_log"
  exit 1
fi
sed -n '/^built:/,/DictationSidecar.app$/p' "$build_log"
say

# Recording check ------------------------------------------------------------
if (( want_record )); then
  bold "Meeting recording"
  say "  It records two files: everything your Mac plays, and your mic. A bare binary"
  say "  gets silence instead of an error, so always start it with open -a:"
  say "    open -a \"$HERE/AudioTap.app\" --args system.wav mic.wav 600"
  say "  It needs two permissions: System Audio Recording Only, and Microphone."
  if yes_no "  Record a 5-second test now? Play some audio and say something; macOS asks for both permissions." "y"; then
    tmp="$(mktemp -d)"
    open -W -a "$HERE/AudioTap.app" --args "$tmp/system.wav" "$tmp/mic.wav" 5 || true
    for f in system mic; do
      peak="$(/usr/bin/python3 - "$tmp/$f.wav" <<'PY' 2>/dev/null || echo "?"
import array, sys
data = open(sys.argv[1], "rb").read()
at = data.find(b"data")
samples = array.array("f", data[at + 8:][: (len(data) - at - 8) // 4 * 4])
print(round(max((abs(s) for s in samples), default=0.0), 4))
PY
)"
      if [[ "$peak" == "?" ]]; then say "  $f: no file (check the permissions, then run this again)"
      elif [[ "$peak" == "0.0" ]]; then say "  $f: SILENT. See \"When it goes silent\" in README.md"
      else say "  $f: sound recorded (peak $peak)"; fi
    done
    say "  Listen: afplay $tmp/system.wav ; afplay $tmp/mic.wav"
  fi
  say
fi

# Panel ----------------------------------------------------------------------
if (( want_sidecar )); then
  bold "Live dictation panel"
  # Stop a copy that is already running, so the new build and settings take over.
  launchctl bootout "gui/$(id -u)/$SIDECAR_ID" 2>/dev/null || true
  osascript -e "tell application id \"$SIDECAR_ID\" to quit" >/dev/null 2>&1 || true
  for pid in $(pgrep -f "DictationSidecar.app/Contents/MacOS/dictation-sidecar" || true); do kill "$pid" 2>/dev/null || true; done

  if (( needs_accessibility )); then
    say "  Raycast mode needs Accessibility, to move Raycast's pill and watch the hotkey."
    if ! security find-identity -p codesigning 2>/dev/null | grep -q '"audiotap local signing"'; then
      say "  macOS ties that permission to the app's signature, and a plain build gets a new one"
      say "  every time, so each rebuild would lose it. A local signing certificate in your login"
      say "  keychain keeps the signature the same. It signs only what you build here."
      if yes_no "  Make one now?" "y"; then
        cert_dir="$(mktemp -d)"
        printf '%s\n' '[req]' 'distinguished_name=dn' 'prompt=no' '[dn]' 'CN=audiotap local signing' \
          '[ext]' 'basicConstraints=critical,CA:false' 'keyUsage=critical,digitalSignature' \
          'extendedKeyUsage=critical,codeSigning' >"$cert_dir/cfg"
        /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$cert_dir/cfg" -extensions ext \
          -keyout "$cert_dir/key.pem" -out "$cert_dir/cert.pem" 2>/dev/null
        /usr/bin/openssl pkcs12 -export -inkey "$cert_dir/key.pem" -in "$cert_dir/cert.pem" \
          -out "$cert_dir/id.p12" -passout pass:audiotap-import
        security import "$cert_dir/id.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
          -P audiotap-import -T /usr/bin/codesign >/dev/null
        rm -rf "$cert_dir"
        ./build.sh >/dev/null 2>&1
        # The signature just changed, so an entry from an earlier build no longer matches.
        # Clear it so this build can ask afresh. Only now: with a stable signature a grant stays.
        tccutil reset Accessibility "$SIDECAR_ID" >/dev/null 2>&1 || true
        say "  Made it, and re-signed DictationSidecar.app with it."
      fi
    fi
  fi

  log_lines="$(wc -l <"$LOG" 2>/dev/null || echo 0)"
  if (( at_login )); then
    mkdir -p "$(dirname "$AGENT")"
    {
      echo '<?xml version="1.0" encoding="UTF-8"?>'
      echo '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">'
      echo '<plist version="1.0"><dict>'
      echo "  <key>Label</key><string>$SIDECAR_ID</string>"
      echo '  <key>ProgramArguments</key><array>'
      echo '    <string>/usr/bin/open</string><string>-g</string><string>-a</string>'
      echo "    <string>$HERE/DictationSidecar.app</string><string>--args</string>"
      for a in "${sidecar_args[@]}"; do echo "    <string>$a</string>"; done
      echo '  </array>'
      echo '  <key>RunAtLoad</key><true/>'
      echo '</dict></plist>'
    } >"$AGENT"
    plutil -lint "$AGENT" >/dev/null
    launchctl bootstrap "gui/$(id -u)" "$AGENT"
  else
    open -g -a "$HERE/DictationSidecar.app" --args "${sidecar_args[@]}"
  fi

  started=""
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    started="$(tail -n +"$((log_lines + 1))" "$LOG" 2>/dev/null | grep -m1 "dictation-sidecar running" || true)"
    [[ -n "$started" ]] && break
    sleep 0.5
  done
  if [[ -z "$started" ]]; then
    say "  It did not start. Look at $LOG"
  else
    say "  Running."
    if (( needs_accessibility )) && [[ "$started" == *"trusted=false"* ]]; then
      say "  macOS now asks to give DictationSidecar Accessibility: choose Open System Settings"
      say "  and switch DictationSidecar on. The panel picks it up by itself, no restart."
      say "  If DictationSidecar is already listed and on, it is from an older build: run"
      say "    tccutil reset Accessibility $SIDECAR_ID && ./setup.sh --restart"
      say "  and switch it on once more."
    fi
  fi
  say "  On your first dictation macOS asks for Microphone and Speech Recognition: allow both."
  say "  The live text is English (en-US); your tool's own transcript is not affected."
  if [[ "${sidecar_args[0]}" == "app" ]]; then
    say
    say "  Check: start a dictation in $tool_name, keep talking, and press Enter here."
    pause " "
    if ./audioprocs | grep -q "\"$tool_id\""; then
      say "  $tool_name holds the mic while you dictate: the panel will follow it."
    else
      say "  $tool_name did not show up as holding the mic. Run ./audioprocs while you"
      say "  dictate to see which app does, then run: ./setup.sh and pick \"Another app\"."
    fi
  fi
  say
fi

bold "Done"
(( want_sidecar )) && say "  Panel log:       $LOG"
(( want_sidecar && at_login )) && say "  Stop it:         launchctl bootout gui/\$(id -u)/$SIDECAR_ID"
(( want_record )) && say "  Recording log:   ~/Library/Logs/audiotap/audiotap.log"
say "  Change anything: run ./setup.sh again."
