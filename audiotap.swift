// audiotap — capture macOS system audio and the microphone to two WAV files.
//
// Why this exists: meetings play the *other* participants through the speakers.
// The mic only ever hears you. To get "who said what" we need both streams
// kept separate, so this binary writes them to two files and
// kept separate, so you can merge or diarise them downstream however you like.
//
// Uses Core Audio process taps (macOS 14.2+). Costs the `kTCCServiceAudioCapture`
// permission ("System Audio Recording Only") — NOT screen recording; no frames
// are ever captured.
//
// Both streams are captured by THIS binary rather than shelling out to `sox`
// for the mic: macOS attributes a TCC permission to the *responsible process*,
// and a helper spawned from a background shell gets silently denied (it returns
// digital silence, not an error). One signed bundle launched via LaunchServices
// owns both grants, so there is exactly one thing to authorise.
//
// Both capture chains follow whatever device macOS is *currently* defaulting to,
// and rebuild themselves when that changes. This is not a nicety: on 2026-08-11
// a 43-minute meeting produced 38 minutes of digital silence on BOTH tracks
// because the user put AirPods in a minute after the recording started. The old
// build read the default output/input device once at launch and pinned to it, so
// the aggregate device sat watching a route with no audio on it and the engine's
// input node stopped delivering buffers. Nothing errored — the files were the
// right length, full of zeroes, and Whisper hallucinated the same sentence 342
// times into the transcript. Pulling the AirPods out restored BOTH tracks in the
// same instant, which is what identified the cause. Anything that binds to a
// device ID at launch and never re-reads it will lose a whole meeting silently.
//
// Usage: audiotap <system.wav> <mic.wav> [seconds]
//        (omit seconds -> record until SIGINT/SIGTERM)
// Build:  swiftc -O audiotap.swift -o audiotap

import AVFoundation
import CoreAudio
import Foundation

// MARK: - Core Audio helpers

func propertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector,
                               mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
}

/// Every log line also goes to ~/Library/Logs/audiotap/audiotap.log. The
/// daemon launches this binary through `open -a`, which throws stderr away, so
/// until 2026-09-01 the only trace of a mic-side failure was the crash report.
/// O_APPEND so overlapping recorders (rollover) interleave whole lines.
let logFile: FileHandle? = {
    let dir = NSHomeDirectory() + "/Library/Logs/audiotap"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let fd = open(dir + "/audiotap.log", O_WRONLY | O_APPEND | O_CREAT, 0o644)
    return fd < 0 ? nil : FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}()
let logStamp: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

func log(_ message: String) {
    FileHandle.standardError.write(Data("audiotap: \(message)\n".utf8))
    let line = "\(logStamp.string(from: Date())) [\(getpid())] \(message)\n"
    logFile?.write(Data(line.utf8))
}

/// installTap can throw an ObjC exception ('Failed to create tap due to format
/// mismatch', 'required condition is false: ...') that Swift cannot catch and
/// that aborts the whole recording. Routed through the ObjC shim so it surfaces
/// as a Swift error instead. Both meetings lost to this class (2026-08-11,
/// 2026-09-01) died inside this exact call.
struct TapInstallError: Error, CustomStringConvertible {
    let description: String
}

func installMicTap(_ node: AVAudioInputNode, writer: TrackWriter) throws {
    if let failure = AudioTapObjCTry({
        node.installTap(onBus: 0, bufferSize: 4096, format: nil) { buffer, when in
            writer.write(buffer, hostTime: when.isHostTimeValid ? when.hostTime : nil)
        }
    }) {
        throw TapInstallError(description: "installTap threw \(failure)")
    }
}

func die(_ message: String) -> Never {
    log(message)
    exit(1)
}

func check(_ status: OSStatus, _ what: String) {
    guard status == noErr else { die("\(what) failed (OSStatus \(status))") }
}

/// The device macOS is currently playing audio through, or nil if the read
/// failed. Every device lookup has a non-fatal variant because the same lookups
/// run again on every device switch, and a hiccup mid-meeting must never be
/// allowed to take the process down the way `die()` would at launch.
func currentDefaultDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID? {
    var address = propertyAddress(selector)
    var deviceID = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                            &address, 0, nil, &size, &deviceID)
    guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
    return deviceID
}

func defaultOutputDeviceID() -> AudioDeviceID {
    guard let deviceID = currentDefaultDevice(kAudioHardwarePropertyDefaultOutputDevice) else {
        die("read default output device failed")
    }
    return deviceID
}

func deviceString(_ deviceID: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
    var address = propertyAddress(selector)
    var size = UInt32(MemoryLayout<CFString?>.size)
    var value: CFString = "" as CFString
    let status = withUnsafeMutablePointer(to: &value) {
        AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, $0)
    }
    guard status == noErr else { return nil }
    return value as String
}

func deviceUIDOrNil(_ deviceID: AudioDeviceID) -> String? {
    deviceString(deviceID, kAudioDevicePropertyDeviceUID)
}

func deviceUID(_ deviceID: AudioDeviceID) -> String {
    guard let uid = deviceUIDOrNil(deviceID) else { die("read device UID failed") }
    return uid
}

/// Human-readable device name, for the stderr forensic trail only. The WAVs are
/// deleted after transcription, so this log is all a future investigation gets.
func deviceLabel(_ deviceID: AudioDeviceID) -> String {
    deviceString(deviceID, kAudioObjectPropertyName)
        ?? deviceUIDOrNil(deviceID)
        ?? "device \(deviceID)"
}

/// The audio format the tap will hand us (usually 48 kHz float32 stereo).
func tapFormatOrNil(_ tapObjectID: AudioObjectID) -> AVAudioFormat? {
    var address = propertyAddress(kAudioTapPropertyFormat)
    var asbd = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    guard AudioObjectGetPropertyData(tapObjectID, &address, 0, nil, &size, &asbd) == noErr else {
        return nil
    }
    return AVAudioFormat(streamDescription: &asbd)
}

/// The rate an aggregate device actually runs at, or nil if unreadable.
func nominalSampleRate(_ deviceID: AudioObjectID) -> Double? {
    var address = propertyAddress(kAudioDevicePropertyNominalSampleRate)
    var rate = Float64(0)
    var size = UInt32(MemoryLayout<Float64>.size)
    guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate) == noErr,
          rate > 0 else { return nil }
    return rate
}

/// What the IO proc really receives: the tap's layout at the aggregate's rate.
///
/// The tap's own format always says 48 kHz. The aggregate runs at its output
/// device's rate, which is 24 kHz for AirPods once a call opens their mic, and
/// hands over that many samples a second. Trusting the tap stamps 24 kHz audio
/// as 48 kHz: the other side plays at double speed and the file comes out half
/// the meeting's length. Measured with the speakers at 44.1 kHz: tap says
/// 48000, aggregate runs at 44100, about 44118 frames a second arrive.
func deliveredFormat(tap tapObjectID: AudioObjectID, aggregate deviceID: AudioObjectID) -> AVAudioFormat? {
    var address = propertyAddress(kAudioTapPropertyFormat)
    var asbd = AudioStreamBasicDescription()
    var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
    guard AudioObjectGetPropertyData(tapObjectID, &address, 0, nil, &size, &asbd) == noErr else {
        return nil
    }
    if let rate = nominalSampleRate(deviceID) { asbd.mSampleRate = rate }
    return AVAudioFormat(streamDescription: &asbd)
}

func tapFormat(_ tapObjectID: AudioObjectID) -> AVAudioFormat {
    guard let format = tapFormatOrNil(tapObjectID) else {
        die("tap returned a format AVAudioFormat cannot represent")
    }
    return format
}

// MARK: - Arguments

let args = CommandLine.arguments
guard args.count >= 3 else {
    die("usage: audiotap <system.wav> <mic.wav> [seconds]")
}
let outputURL = URL(fileURLWithPath: args[1])
let micURL = URL(fileURLWithPath: args[2])
// A malformed duration must fail loudly: silently falling back to 0 would
// disable the "stop after N seconds" safety net and record until killed.
var duration = 0.0
if args.count >= 4 {
    guard let parsed = Double(args[3]), parsed > 0 else {
        die("duration must be a positive number of seconds, got \(args[3])")
    }
    duration = parsed
}

// MARK: - Track writer

/// Owns one open WAV file and everything needed to keep appending to it after
/// the capture device underneath has changed.
///
/// The trap this exists for: an `AVAudioFile` fixes its processing format when
/// it is opened, and it can't be changed afterwards. AirPods are 24 kHz mono,
/// built-in speakers are 48 kHz stereo — so after a switch the incoming buffers
/// no longer match the file and `write(from:)` throws -50 (paramErr) on *every*
/// buffer for the rest of the meeting. Resampling into the file's original
/// format keeps one continuous, playable track instead.
final class TrackWriter {
    private let file: AVAudioFile
    private let label: String
    private let target: AVAudioFormat
    private var converter: AVAudioConverter?
    private var converterInput: AVAudioFormat?
    private var errorReported = false

    private(set) var framesWritten: AVAudioFramePosition = 0
    /// Host-clock second at which the last written audio ended.
    private var expectedNext: Double?

    var sampleRate: Double { target.sampleRate }

    init(file: AVAudioFile, label: String) {
        self.file = file
        self.label = label
        self.target = file.processingFormat
    }

    /// `hostTime`: the capture timestamp the HAL stamped on this buffer, when
    /// valid. It drives gap filling; arrival time would not do (a busy Mac
    /// delivers late buffers in a burst, and padding those would add time).
    func write(_ buffer: AVAudioPCMBuffer, hostTime: UInt64? = nil) {
        guard buffer.frameLength > 0 else { return }
        let payload = buffer.format == target ? buffer : converted(buffer)
        guard let payload else { return }
        padGap(before: payload, hostTime: hostTime)
        do {
            try file.write(from: payload)
            framesWritten += AVAudioFramePosition(payload.frameLength)
        } catch {
            // A failed write mid-meeting must not kill the recording; the
            // transcript of a partial meeting still beats no transcript at all.
            // Report once — this runs per audio buffer, so logging every failure
            // buries the real error under thousands of identical lines.
            report("\(label) write error: \(error)")
        }
    }

    /// Keep the track on the wall clock across a dead stretch. A capture chain
    /// that stops and later comes back (a mic rebuild, or a rate change after an
    /// AirPods switch) would otherwise glue the two halves together, and every
    /// word after the gap would sit early against the other track in a merge.
    /// Timestamps are exact, so 50 ms is a safe floor.
    private func padGap(before payload: AVAudioPCMBuffer, hostTime: UInt64?) {
        guard let hostTime, hostTime > 0 else { return }
        let start = AVAudioTime.seconds(forHostTime: hostTime)
        defer { expectedNext = start + Double(payload.frameLength) / target.sampleRate }
        guard let expected = expectedNext else { return }
        let gap = start - expected
        guard gap > 0.05 else { return }
        if gap > 1.0 {
            log("\(label) had no audio for \(String(format: "%.1f", gap)) s, padding with silence")
        }
        var remaining = AVAudioFrameCount(gap * target.sampleRate)
        let chunk = AVAudioFrameCount(target.sampleRate)  // one second at a time
        guard let silence = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: chunk) else { return }
        while remaining > 0 {
            silence.frameLength = min(chunk, remaining)  // fresh buffers are zero-filled
            do {
                try file.write(from: silence)
                framesWritten += AVAudioFramePosition(silence.frameLength)
            } catch {
                report("\(label) silence pad error: \(error)")
                return
            }
            remaining -= silence.frameLength
        }
    }

    private func converted(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if converter == nil || converterInput != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: target)
            converterInput = buffer.format
            errorReported = false  // a new device is a new failure mode; let it speak once
            log("\(label) format \(buffer.format.sampleRate) Hz/"
                + "\(buffer.format.channelCount) ch does not match the open file "
                + "(\(target.sampleRate) Hz/\(target.channelCount) ch), resampling")
        }
        guard let converter,
              let output = AVAudioPCMBuffer(
                  pcmFormat: target,
                  // Round up, plus slack: a rate converter emits a variable number
                  // of frames per call and silently truncates if the buffer is short.
                  frameCapacity: AVAudioFrameCount(
                      (Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate)
                          .rounded(.up)) + 1024)
        else {
            report("\(label) cannot convert \(buffer.format) to \(target)")
            return nil
        }
        var supplied = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
            if supplied {
                // One shot per call: claiming more data exists would make the
                // converter block waiting for a buffer that never comes.
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0 else {
            if let conversionError { report("\(label) conversion error: \(conversionError)") }
            return nil
        }
        return output
    }

    private func report(_ message: String) {
        guard !errorReported else { return }
        errorReported = true
        log(message)
    }
}

// MARK: - Build the tap

var currentOutputDeviceID = defaultOutputDeviceID()

// Empty exclude-list == tap every process playing audio. We deliberately tap
// globally rather than per-process: a Meet call in the browser, a Zoom window
// and a Slack huddle are three different bundle IDs, and guessing wrong means
// silently recording nothing.
func makeTapDescription() -> CATapDescription {
    let description = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
    description.uuid = UUID()
    description.name = "audiotap"
    description.isPrivate = true          // invisible to other apps
    description.muteBehavior = .unmuted   // you still hear the meeting
    return description
}

var tapDescription = makeTapDescription()
var tapID = AudioObjectID(kAudioObjectUnknown)
check(AudioHardwareCreateProcessTap(tapDescription, &tapID), "create process tap")

/// A tap can only be read through an aggregate device that owns it, and that
/// aggregate is welded to one output device UID — which is exactly why it has to
/// be thrown away and rebuilt whenever the default output moves.
func createAggregate(around outputUID: String) -> AudioObjectID? {
    let description: [String: Any] = [
        kAudioAggregateDeviceNameKey: "audiotap-aggregate",
        // A fresh UID per rebuild: reusing the old one races the just-destroyed
        // aggregate out of the HAL's registry and the create fails with -66748.
        kAudioAggregateDeviceUIDKey: UUID().uuidString,
        kAudioAggregateDeviceMainSubDeviceKey: outputUID,
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceIsStackedKey: false,
        kAudioAggregateDeviceTapAutoStartKey: true,
        kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
        kAudioAggregateDeviceTapListKey: [[
            kAudioSubTapDriftCompensationKey: true,
            kAudioSubTapUIDKey: tapDescription.uuid.uuidString,
        ]],
    ]
    var deviceID = AudioObjectID(kAudioObjectUnknown)
    let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &deviceID)
    guard status == noErr, deviceID != AudioObjectID(kAudioObjectUnknown) else {
        log("aggregate device creation failed (OSStatus \(status))")
        return nil
    }
    return deviceID
}

var aggregateID = AudioObjectID(kAudioObjectUnknown)
if let initialAggregate = createAggregate(around: deviceUID(currentOutputDeviceID)) {
    aggregateID = initialAggregate
} else {
    AudioHardwareDestroyProcessTap(tapID)
    die("create aggregate device failed")
}

func teardown() {
    if aggregateID != AudioObjectID(kAudioObjectUnknown) {
        AudioHardwareDestroyAggregateDevice(aggregateID)
        aggregateID = AudioObjectID(kAudioObjectUnknown)
    }
    if tapID != AudioObjectID(kAudioObjectUnknown) {
        AudioHardwareDestroyProcessTap(tapID)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }
}

// MARK: - Record

let format = tapFormat(tapID)
log("tap format \(format.sampleRate) Hz, \(format.channelCount) ch, "
    + "interleaved=\(format.isInterleaved) on \(deviceLabel(currentOutputDeviceID))")

// Write a plain 32-bit-float PCM WAV. The file's processing format must match
// the tap's buffer layout exactly (same sample rate, channel count AND
// interleaving) — otherwise every ExtAudioFileWrite returns -50 (paramErr).
// After a device switch the *new* tap format may not match; TrackWriter
// resamples rather than letting that -50 eat the rest of the meeting.
let fileSettings: [String: Any] = [
    AVFormatIDKey: kAudioFormatLinearPCM,
    AVSampleRateKey: format.sampleRate,
    AVNumberOfChannelsKey: format.channelCount,
    AVLinearPCMBitDepthKey: 32,
    AVLinearPCMIsFloatKey: true,
    AVLinearPCMIsBigEndianKey: false,
    AVLinearPCMIsNonInterleaved: !format.isInterleaved,
]

let audioFile: AVAudioFile
do {
    audioFile = try AVAudioFile(forWriting: outputURL,
                                settings: fileSettings,
                                commonFormat: .pcmFormatFloat32,
                                interleaved: format.isInterleaved)
} catch {
    teardown()
    die("cannot open \(outputURL.path) for writing: \(error.localizedDescription)")
}

let writeQueue = DispatchQueue(label: "audiotap.write")
let systemWriter = TrackWriter(file: audioFile, label: "system")

// Every mutation of the tap chain (rebuild, and the final teardown) runs here,
// so a device switch cannot land halfway through `stopAndExit()` and destroy an
// aggregate that the other path is still starting.
let deviceQueue = DispatchQueue(label: "audiotap.device")
var ioProcID: AudioDeviceIOProcID?
var outputSwitches = 0
var stopping = false
/// What the IO proc's raw buffers are. Read and written only on `writeQueue`,
/// so a rate change can relabel the stream without tearing the chain down.
var systemBufferFormat = format

/// Attach the write block to `aggregateID` and start it. `bufferFormat` must be
/// what the HAL *delivers* (`deliveredFormat`): misdescribing the raw buffer
/// list produces garbled or wrong-speed audio rather than an error.
func attachAndStart(bufferFormat: AVAudioFormat) -> Bool {
    writeQueue.sync { systemBufferFormat = bufferFormat }
    var proc: AudioDeviceIOProcID?
    let created = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, writeQueue) {
        _, inputData, inputTime, _, _ in
        guard let buffer = AVAudioPCMBuffer(pcmFormat: systemBufferFormat,
                                            bufferListNoCopy: inputData)
        else { return }
        let stamped = inputTime.pointee.mFlags.contains(.hostTimeValid)
        systemWriter.write(buffer, hostTime: stamped ? inputTime.pointee.mHostTime : nil)
    }
    guard created == noErr, let proc else {
        log("create IO proc failed (OSStatus \(created))")
        return false
    }
    let started = AudioDeviceStart(aggregateID, proc)
    guard started == noErr else {
        log("start aggregate device failed (OSStatus \(started))")
        AudioDeviceDestroyIOProcID(aggregateID, proc)
        return false
    }
    ioProcID = proc
    return true
}

func detachIO() {
    guard aggregateID != AudioObjectID(kAudioObjectUnknown) else { return }
    AudioDeviceStop(aggregateID, ioProcID)
    if let ioProcID { AudioDeviceDestroyIOProcID(aggregateID, ioProcID) }
    ioProcID = nil
}

// MARK: - Follow the aggregate's sample rate

var rateListenerAddress = propertyAddress(kAudioDevicePropertyNominalSampleRate)

/// AirPods drop from 48 to 24 kHz when a call opens their mic, with no change
/// of default device at all. So the aggregate's rate is watched directly and
/// the stream relabelled in place. Must run on `deviceQueue`.
func handleRateChange() {
    guard !stopping, aggregateID != AudioObjectID(kAudioObjectUnknown),
          let newFormat = deliveredFormat(tap: tapID, aggregate: aggregateID) else { return }
    let changed = writeQueue.sync { () -> Bool in
        guard newFormat.sampleRate != systemBufferFormat.sampleRate else { return false }
        systemBufferFormat = newFormat
        return true
    }
    if changed { log("system rate changed -> \(newFormat.sampleRate) Hz, relabelled in place") }
}

let rateListener: AudioObjectPropertyListenerBlock = { _, _ in handleRateChange() }

func watchAggregateRate() {
    let status = AudioObjectAddPropertyListenerBlock(aggregateID, &rateListenerAddress,
                                                     deviceQueue, rateListener)
    if status != noErr { log("could not watch the aggregate's sample rate (OSStatus \(status))") }
}

guard let initialFormat = deliveredFormat(tap: tapID, aggregate: aggregateID),
      attachAndStart(bufferFormat: initialFormat) else {
    teardown()
    die("could not start the system-audio capture chain")
}
watchAggregateRate()
if initialFormat.sampleRate != format.sampleRate {
    log("system audio delivered at \(initialFormat.sampleRate) Hz, resampling to \(format.sampleRate) Hz")
}

// MARK: - Follow the default output device

var outputRebuildFailureReported = false

/// Rebuild the whole tap chain around `outputUID`, writing into the SAME open
/// file. Returns false only after both the plain retry and the recreate-the-tap
/// retry have failed. Must run on `deviceQueue`.
func rebuildOutputChain(outputUID: String) -> Bool {
    detachIO()
    if aggregateID != AudioObjectID(kAudioObjectUnknown) {
        AudioHardwareDestroyAggregateDevice(aggregateID)
        aggregateID = AudioObjectID(kAudioObjectUnknown)
    }

    // Attempt 1 keeps the existing process tap; the tap is global (it follows
    // processes, not devices) so it normally survives its aggregate being
    // destroyed. Attempt 2 exists because it does not always: the HAL can leave
    // the tap without a published format once its owning aggregate is gone, and
    // a tap with no readable format yields silence, not an error.
    for attempt in 1...2 {
        if attempt == 2 {
            if tapID != AudioObjectID(kAudioObjectUnknown) {
                AudioHardwareDestroyProcessTap(tapID)
                tapID = AudioObjectID(kAudioObjectUnknown)
            }
            let description = makeTapDescription()
            var newTapID = AudioObjectID(kAudioObjectUnknown)
            let status = AudioHardwareCreateProcessTap(description, &newTapID)
            guard status == noErr, newTapID != AudioObjectID(kAudioObjectUnknown) else {
                log("process tap recreation failed (OSStatus \(status))")
                return false
            }
            tapDescription = description
            tapID = newTapID
        }
        guard let newAggregate = createAggregate(around: outputUID) else { continue }
        aggregateID = newAggregate
        guard let newFormat = deliveredFormat(tap: tapID, aggregate: aggregateID) else {
            log("tap has no readable format after rebuild")
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = AudioObjectID(kAudioObjectUnknown)
            continue
        }
        if attachAndStart(bufferFormat: newFormat) {
            watchAggregateRate()
            return true
        }
        AudioHardwareDestroyAggregateDevice(aggregateID)
        aggregateID = AudioObjectID(kAudioObjectUnknown)
    }
    return false
}

func handleOutputDeviceChange() {
    guard !stopping else { return }
    guard let newDeviceID = currentDefaultDevice(kAudioHardwarePropertyDefaultOutputDevice) else {
        log("default output changed but the new device could not be read")
        return
    }
    guard newDeviceID != currentOutputDeviceID else { return }
    guard let uid = deviceUIDOrNil(newDeviceID) else {
        log("default output changed to device \(newDeviceID) with no readable UID")
        return
    }
    let label = deviceLabel(newDeviceID)
    currentOutputDeviceID = newDeviceID
    outputSwitches += 1
    if rebuildOutputChain(outputUID: uid) {
        log("default output changed -> \(label) (\(uid)), aggregate rebuilt")
        outputRebuildFailureReported = false
    } else if !outputRebuildFailureReported {
        // Never abort: the meeting recorded up to this point is still worth
        // having, and the next device change gets another chance at recovery.
        outputRebuildFailureReported = true
        log("default output changed -> \(label) (\(uid)) but the aggregate could NOT be "
            + "rebuilt; system audio is dead until the next device change")
    }
}

var defaultOutputListenerAddress = propertyAddress(kAudioHardwarePropertyDefaultOutputDevice)
let defaultOutputListener: AudioObjectPropertyListenerBlock = { _, _ in handleOutputDeviceChange() }
check(AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                          &defaultOutputListenerAddress,
                                          deviceQueue,
                                          defaultOutputListener),
      "watch default output device")

// MARK: - Mic (your own voice, kept on its own track)

// `var`: a mic rebuild swaps in a brand-new engine (see `rebuildMic`). Only
// touched on `micQueue` after launch.
var engine = AVAudioEngine()
let micFormat = engine.inputNode.outputFormat(forBus: 0)
var micWriter: TrackWriter?
var micErrorReported = false

do {
    let file = try AVAudioFile(forWriting: micURL,
                               settings: micFormat.settings,
                               commonFormat: .pcmFormatFloat32,
                               interleaved: micFormat.isInterleaved)
    let writer = TrackWriter(file: file, label: "mic")
    micWriter = writer
    // `format: nil` == "whatever this node is actually producing". Passing a
    // format we read a moment ago is a live crash: measured on 2026-08-11, the
    // input device changed between the read and the install and installTap threw
    // 'Failed to create tap due to format mismatch' — an ObjC exception, which
    // Swift cannot catch, so it takes the whole recording down. Never hand this
    // call a format; let TrackWriter resample whatever turns up instead. And
    // go through the ObjC shim anyway, so the next surprise degrades to a
    // system-only recording instead of a crash report.
    try installMicTap(engine.inputNode, writer: writer)
    try engine.start()
} catch {
    // A meeting recorded from the system side only is still worth having —
    // it just loses your own half. Never abort the whole capture for this.
    log("mic unavailable: \(error)")
    micWriter = nil
}

// MARK: - Follow the default input device

// The engine's input node binds to whatever the default input device was at
// `engine.start()`. When that device goes away (AirPods in, AirPods out) the
// node simply stops delivering buffers — no error, no callback, just a track of
// zeroes — so the tap has to be torn down and reinstalled against the new device.
let micQueue = DispatchQueue(label: "audiotap.mic")
var currentInputDeviceID = currentDefaultDevice(kAudioHardwarePropertyDefaultInputDevice)
var inputSwitches = 0
var micStopped = false
var micRebuildGeneration = 0

/// Coalesce rebuild requests. One AirPods swap fires the engine's configuration
/// -change notification AND the default-input listener within milliseconds of
/// each other, and CoreAudio is still moving the node underneath us for a while
/// after both. Rebuilding on the first signal means rebuilding into a device
/// that is mid-transition; the delay lets the dust settle and the generation
/// check throws away every request but the last. Must run on `micQueue`.
func scheduleMicRebuild(reason: String) {
    micRebuildGeneration += 1
    let generation = micRebuildGeneration
    micQueue.asyncAfter(deadline: .now() + 0.4) {
        rebuildMic(reason: reason, generation: generation)
    }
}

/// Fast retries for ~5 s (a new input can report 0 Hz for a few hundred ms),
/// then one every 5 s for as long as the recording runs.
let micFastAttempts = 12

/// Must run on `micQueue`. Builds a FRESH engine every attempt and never gives
/// up while recording.
///
/// Reusing the old engine loses the mic after a device switch: `start()` on it
/// fails again and again with -10868 (kAudioUnitErr_FormatNotSupported, "Failed
/// to initialize active nodes in input chain") because its graph still carries
/// the old device's format, and a retry loop that gives up leaves the track dead
/// until the next device change. Reproduced without AirPods by switching the
/// built-in mic to 44.1 kHz mid-recording. A new engine negotiates against the
/// current device exactly like a launch does, in the launch order: tap first,
/// then start.
func rebuildMic(reason: String, generation: Int, attempt: Int = 1) {
    guard let writer = micWriter, !micStopped, !stopping else { return }
    guard generation == micRebuildGeneration else { return }  // superseded
    engine.inputNode.removeTap(onBus: 0)
    engine.stop()

    let fresh = AVAudioEngine()
    // Read only to decide "is this device ready yet" and to log it, never to
    // hand to installTap. See the launch-time install for why that is fatal.
    let newFormat = fresh.inputNode.outputFormat(forBus: 0)
    guard newFormat.sampleRate > 0, newFormat.channelCount > 0 else {
        retryMic(reason: reason, generation: generation, attempt: attempt,
                 failure: "input device reports no usable format")
        return
    }

    do {
        // Through the shim, never bare: a bare installTap that throws aborts the
        // process. A failure here is a retry, never a dead process. The system
        // track keeps recording.
        try installMicTap(fresh.inputNode, writer: writer)
        try fresh.start()
        engine = fresh
        observeEngineConfiguration()
        // Counted here, not at the trigger: one device swap fires two signals
        // and only one rebuild survives coalescing.
        inputSwitches += 1
        let label = currentInputDeviceID.map(deviceLabel) ?? "unknown device"
        log("\(reason) -> \(label), mic tap reinstalled at \(newFormat.sampleRate) Hz/"
            + "\(newFormat.channelCount) ch" + (attempt > 1 ? " (attempt \(attempt))" : ""))
        micErrorReported = false
    } catch {
        fresh.inputNode.removeTap(onBus: 0)
        fresh.stop()
        retryMic(reason: reason, generation: generation, attempt: attempt,
                 failure: "\(error)")
    }
}

@Sendable func retryMic(reason: String, generation: Int, attempt: Int, failure: String) {
    if attempt == micFastAttempts {
        reportMicFailure("\(reason): mic still failing after ~5 s (\(failure)); "
            + "retrying every 5 s, system audio continues")
    }
    let delay = attempt < micFastAttempts ? 0.4 : 5.0
    micQueue.asyncAfter(deadline: .now() + delay) {
        rebuildMic(reason: reason, generation: generation, attempt: attempt + 1)
    }
}

@Sendable func reportMicFailure(_ message: String) {
    guard !micErrorReported else { return }
    micErrorReported = true
    log(message)
}

// Registered only when the mic track actually exists; there is nothing to
// rebuild into otherwise. Held in a global because NotificationCenter does not
// retain block observers, and re-pointed at each fresh engine a rebuild makes.
var micConfigObserver: NSObjectProtocol?

@Sendable func observeEngineConfiguration() {
    if let micConfigObserver { NotificationCenter.default.removeObserver(micConfigObserver) }
    micConfigObserver = NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
    ) { _ in
        micQueue.async { scheduleMicRebuild(reason: "audio engine configuration changed") }
    }
}

if micWriter != nil { micQueue.sync { observeEngineConfiguration() } }

// Belt and braces: the configuration-change notification is the documented
// signal, but it is not guaranteed to fire for every default-input switch, and
// this failure mode costs a whole meeting when it is missed.
var defaultInputListenerAddress = propertyAddress(kAudioHardwarePropertyDefaultInputDevice)
let defaultInputListener: AudioObjectPropertyListenerBlock = { _, _ in
    guard micWriter != nil else { return }
    let newDeviceID = currentDefaultDevice(kAudioHardwarePropertyDefaultInputDevice)
    guard newDeviceID != currentInputDeviceID else { return }
    currentInputDeviceID = newDeviceID
    let label = newDeviceID.map(deviceLabel) ?? "no input device"
    scheduleMicRebuild(reason: "default input changed to \(label)")
}
check(AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                          &defaultInputListenerAddress,
                                          micQueue,
                                          defaultInputListener),
      "watch default input device")

// MARK: - Stop

func stopAndExit() -> Never {
    // Both teardowns hop onto the queue that owns the state so they cannot
    // interleave with an in-flight device rebuild.
    deviceQueue.sync {
        stopping = true
        detachIO()
        teardown()
    }
    micQueue.sync {
        micStopped = true
        if micWriter != nil {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
    }
    // The write block runs on writeQueue; draining it first means the frame
    // counts below are final rather than a snapshot of a live counter.
    let (systemFrames, micFrames) = writeQueue.sync {
        (systemWriter.framesWritten, micWriter?.framesWritten ?? 0)
    }
    let summary: [String: Any] = [
        "system_file": outputURL.path,
        "system_seconds": Double(systemFrames) / systemWriter.sampleRate,
        "mic_file": micWriter == nil ? "" : micURL.path,
        "mic_seconds": micWriter.map { Double(micFrames) / $0.sampleRate } ?? 0,
        // Surfaced so a caller can tell "quiet meeting" apart from
        // "the devices moved under us", which is invisible in the WAV itself.
        "output_switches": outputSwitches,
        "input_switches": inputSwitches,
    ]
    if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]),
       let json = String(data: data, encoding: .utf8) {
        print(json)
    }
    exit(0)
}

// launchd stops jobs with SIGTERM; Ctrl-C sends SIGINT. Both must flush the file.
for signalNumber in [SIGINT, SIGTERM] {
    signal(signalNumber, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
    source.setEventHandler { stopAndExit() }
    source.resume()
    // Keep the source alive for the process lifetime.
    _ = Unmanaged.passRetained(source as AnyObject)
}

if duration > 0 {
    DispatchQueue.main.asyncAfter(deadline: .now() + duration) { stopAndExit() }
}
dispatchMain()
