// audioprocs — list every process currently using audio input/output, as JSON.
//
// This is how meeting detection works without any permission at all: Core Audio
// will tell you which bundle IDs hold the mic. When Zoom/Meet/Slack starts
// listening, a meeting started. Granola does the same thing (its
// `macos_mic_apps_with_devices.node` native module).
//
// Deliberately NOT screen capture and NOT a tap — reading this property list
// costs zero TCC permissions, so the detector can poll every few seconds
// forever without any privacy prompt.
//
// Usage: audioprocs                              -> one JSON array, then exit (today's contract)
//        audioprocs --watch [--heartbeat <secs>]  -> newline-delimited JSON, forever
//
// --watch never exits on its own. It emits an immediate snapshot line (the
// same array shape as the one-shot mode), then one line per change to "which
// processes are running input", then a distinct {"heartbeat": <unix seconds>}
// line every --heartbeat seconds (default 10) so a parent process can tell
// "nothing changed" apart from "the child died". It listens on the system
// object's process list AND re-registers a per-process listener on every
// process object each time that list changes, because an app that opens the
// mic for the first time after the watcher started must still be seen — the
// normal case, not an edge case.
//
// Build: swiftc -O audioprocs.swift -o audioprocs

import CoreAudio
import Foundation

func propertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector,
                               mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
}

func processObjectIDs() -> [AudioObjectID] {
    var address = propertyAddress(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                         &address, 0, nil, &size) == noErr else { return [] }
    let count = Int(size) / MemoryLayout<AudioObjectID>.size
    var ids = [AudioObjectID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                     &address, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

func stringProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var address = propertyAddress(selector)
    var size = UInt32(MemoryLayout<CFString?>.size)
    var value: CFString = "" as CFString
    guard withUnsafeMutablePointer(to: &value, {
        AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0)
    }) == noErr else { return nil }
    let string = value as String
    return string.isEmpty ? nil : string
}

func boolProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Bool {
    var address = propertyAddress(selector)
    var size = UInt32(MemoryLayout<UInt32>.size)
    var value: UInt32 = 0
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return false }
    return value != 0
}

func int32Property(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> Int32 {
    var address = propertyAddress(selector)
    var size = UInt32(MemoryLayout<Int32>.size)
    var value: Int32 = -1
    guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return -1 }
    return value
}

/// The current snapshot, same shape both modes use: only processes actually
/// moving audio, sorted keys for a stable diff-able output.
func currentSnapshot() -> [[String: Any]] {
    var processes: [[String: Any]] = []
    for object in processObjectIDs() {
        let usingInput = boolProperty(object, kAudioProcessPropertyIsRunningInput)
        let usingOutput = boolProperty(object, kAudioProcessPropertyIsRunningOutput)
        // Only report processes actually moving audio — the full list is ~36
        // mostly idle system daemons and the detector does not care about them.
        guard usingInput || usingOutput else { continue }
        processes.append([
            "bundle_id": stringProperty(object, kAudioProcessPropertyBundleID) ?? "",
            "pid": Int(int32Property(object, kAudioProcessPropertyPID)),
            "using_input": usingInput,
            "using_output": usingOutput,
        ])
    }
    return processes
}

func writeJSONLine(_ object: Any) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
        return
    }
    FileHandle.standardOutput.write(data)
    FileHandle.standardOutput.write(Data("\n".utf8))
}

// MARK: - Argument parsing

let args = CommandLine.arguments
let watchMode = args.contains("--watch")
var heartbeatSeconds: Double = 10
if let flagIndex = args.firstIndex(of: "--heartbeat"), args.count > flagIndex + 1,
   let parsed = Double(args[flagIndex + 1]), parsed > 0 {
    heartbeatSeconds = parsed
}

// MARK: - One-shot mode (today's exact behaviour, byte-identical)

guard watchMode else {
    writeJSONLine(currentSnapshot())
    exit(0)
}

// MARK: - Watch mode

// Line-buffer stdout so every emitted line reaches the parent immediately,
// even though stdout is a pipe (fully buffered by default in that case).
setvbuf(stdout, nil, _IOLBF, 0)

let watchQueue = DispatchQueue(label: "audiotap.procs.watch")

/// The last snapshot emitted, compared to decide whether a per-process
/// property change actually altered anything worth a line.
var lastSnapshotJSON: String = ""

func snapshotJSONString(_ snapshot: [[String: Any]]) -> String {
    guard let data = try? JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys]),
          let string = String(data: data, encoding: .utf8) else { return "" }
    return string
}

/// Emit the current snapshot as a new NDJSON line, but only when it actually
/// differs from the last one emitted — a property listener can fire without
/// the reported state changing (e.g. two signals for one real event).
func emitIfChanged() {
    let snapshot = currentSnapshot()
    let json = snapshotJSONString(snapshot)
    guard json != lastSnapshotJSON else { return }
    lastSnapshotJSON = json
    writeJSONLine(snapshot)
}

/// Currently-registered per-process listeners, so they can be removed before
/// re-registering against a fresh process list. Keyed by object ID.
var perProcessListeners: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]

func removeAllPerProcessListeners() {
    for (object, block) in perProcessListeners {
        var address = propertyAddress(kAudioProcessPropertyIsRunningInput)
        AudioObjectRemovePropertyListenerBlock(object, &address, watchQueue, block)
    }
    perProcessListeners.removeAll()
}

/// Re-registers one `kAudioProcessPropertyIsRunningInput` listener per current
/// process object. Called at startup and every time the process list itself
/// changes, so a meeting app that launches later is never missed — a listener
/// only on the list would see the new process object appear but never learn
/// when it starts using the mic.
func registerPerProcessListeners() {
    removeAllPerProcessListeners()
    for object in processObjectIDs() {
        var address = propertyAddress(kAudioProcessPropertyIsRunningInput)
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            watchQueue.async { emitIfChanged() }
        }
        guard AudioObjectAddPropertyListenerBlock(object, &address, watchQueue, block) == noErr else {
            continue  // process may have exited between the list read and this call
        }
        perProcessListeners[object] = block
    }
}

// Snapshot + listeners must be built on watchQueue so a listener firing mid-setup
// cannot interleave with the initial registration.
watchQueue.sync {
    lastSnapshotJSON = snapshotJSONString(currentSnapshot())
    writeJSONLine(currentSnapshot())
    registerPerProcessListeners()
}

var processListAddress = propertyAddress(kAudioHardwarePropertyProcessObjectList)
let processListListener: AudioObjectPropertyListenerBlock = { _, _ in
    watchQueue.async {
        registerPerProcessListeners()
        emitIfChanged()
    }
}
_ = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                        &processListAddress,
                                        watchQueue,
                                        processListListener)

// Heartbeat: the entire difference between "nothing is happening" and "the
// child is dead" from the parent's point of view. Its own line shape
// ({"heartbeat": ...}, never an array) so no consumer can mistake it for
// "the mic is now free".
let heartbeatTimer = DispatchSource.makeTimerSource(queue: watchQueue)
heartbeatTimer.schedule(deadline: .now() + heartbeatSeconds, repeating: heartbeatSeconds)
heartbeatTimer.setEventHandler {
    writeJSONLine(["heartbeat": Int(Date().timeIntervalSince1970)])
}
heartbeatTimer.resume()

// launchd stops jobs with SIGTERM; Ctrl-C sends SIGINT. Both must exit cleanly
// rather than let the default handler kill the process mid-write. Default
// SIGPIPE handling is left alone on purpose: if the parent closes the read end
// of the pipe, the next write kills this process automatically, so a daemon
// restart can never leave an orphaned watcher behind.
for signalNumber in [SIGINT, SIGTERM] {
    signal(signalNumber, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
    source.setEventHandler { exit(0) }
    source.resume()
    _ = Unmanaged.passRetained(source as AnyObject)
}

// Also exit when stdin closes — the parent died without a chance to signal us
// (e.g. it crashed rather than terminating cleanly).
let stdinSource = DispatchSource.makeReadSource(fileDescriptor: FileHandle.standardInput.fileDescriptor,
                                                queue: .main)
stdinSource.setEventHandler {
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
    defer { buffer.deallocate() }
    let bytesRead = read(FileHandle.standardInput.fileDescriptor, buffer, 1)
    if bytesRead <= 0 { exit(0) }
}
stdinSource.resume()

dispatchMain()
