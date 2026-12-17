// dictation-sidecar — a live transcript panel for whatever dictation tool you use.
//
// Dictation tools (Raycast, Wispr Flow, Superwhisper, TypeWhisper, macOS Dictation) show a
// waveform while you talk and the words only at the end. This shows the words as you speak:
// one glass panel a fifth of the way down the screen, a glow line that follows your voice,
// and the live text from Apple's on-device SpeechTranscriber (macOS 26+, no network, no key).
// Display only: your dictation tool still transcribes and pastes the real text.
//
// Two ways to know when you are dictating:
//   dictation-sidecar raycast          Raycast Dictation: follows its pill, tucks the pill behind
//                                      the panel, and while Raycast is finishing swallows the
//                                      lone-Control hotkey so a new dictation can't start over it.
//   dictation-sidecar app <bundle-id>  Any other tool: shows while that app holds the microphone
//                                      (Core Audio process list, the same signal audioprocs reads).
//                                      Needs a tool that opens the mic only while you dictate.
// Options: --hotkey control|double-control|none (raycast mode; default control): how Raycast
//          Dictation starts and stops, a single press of Control or a quick double tap.
//
// Build: ./build.sh (assembles DictationSidecar.app), or ./setup.sh, which asks about your setup.
// Needs Microphone + Speech Recognition, granted to the app bundle; raycast mode also needs
// Accessibility (to move the pill and watch the hotkey). Log: ~/Library/Logs/audiotap/dictation-sidecar.log
import AVFoundation
import ApplicationServices
import Cocoa
import CoreAudio
import Speech

// Launched with `open -a`, stdout goes nowhere, so every line also lands in
// ~/Library/Logs/audiotap/dictation-sidecar.log.
let logURL: URL = {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/audiotap")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.appendingPathComponent("dictation-sidecar.log")
}()
let logHandle: FileHandle? = {
    if !FileManager.default.fileExists(atPath: logURL.path) { FileManager.default.createFile(atPath: logURL.path, contents: nil) }
    let handle = try? FileHandle(forWritingTo: logURL)
    _ = try? handle?.seekToEnd()
    return handle
}()

let logLock = NSLock()

func log(_ s: String) {
    let line = "\(Date()) \(s)"
    logLock.withLock {
        print(line); fflush(stdout)
        logHandle?.write((line + "\n").data(using: .utf8)!)
    }
}

let args = Array(CommandLine.arguments.dropFirst())
let mode = args.first ?? "raycast"
let followApp = mode == "app" ? (args.dropFirst().first ?? "") : ""
let hotkey = args.firstIndex(of: "--hotkey").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } ?? "control"
let guardHotkey = hotkey != "none"
let myPID = ProcessInfo.processInfo.processIdentifier

// MARK: - Which app holds the microphone (app mode)

func propertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                               mElement: kAudioObjectPropertyElementMain)
}

func processObjectIDs() -> [AudioObjectID] {
    var address = propertyAddress(kAudioHardwarePropertyProcessObjectList)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
    else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
    else { return [] }
    return ids
}

func appHoldsMic(_ bundleID: String) -> Bool {
    for object in processObjectIDs() {
        var address = propertyAddress(kAudioProcessPropertyIsRunningInput)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var running: UInt32 = 0
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &running) == noErr, running != 0 else { continue }
        var pidAddress = propertyAddress(kAudioProcessPropertyPID)
        var pid: Int32 = -1
        var pidSize = UInt32(MemoryLayout<Int32>.size)
        AudioObjectGetPropertyData(object, &pidAddress, 0, nil, &pidSize, &pid)
        if pid == myPID { continue } // our own transcriber also holds the mic
        var idAddress = propertyAddress(kAudioProcessPropertyBundleID)
        var idSize = UInt32(MemoryLayout<CFString?>.size)
        var id: CFString = "" as CFString
        _ = withUnsafeMutablePointer(to: &id) { AudioObjectGetPropertyData(object, &idAddress, 0, nil, &idSize, $0) }
        if (id as String).lowercased().contains(bundleID.lowercased()) { return true }
    }
    return false
}

// MARK: - The pill

struct Pill { let id: Int; let pid: pid_t; let frame: CGRect }

// MARK: - PillFilter
/// Is this Raycast window the Dictation pill? Pure, so tests/pill-filter-test.sh can check it.
/// Raycast's HUD toast (what a no-view command such as Toggle Keyboard Brightness shows) sits on
/// the same layer 101, but is 52 tall; the pill is 36. Height tells them apart, width does not:
/// a toast is as wide as its text.
func isDictationPill(layer: Int, width: CGFloat, height: CGFloat) -> Bool {
    layer == 101 && width >= 60 && width <= 400 && height >= 20 && height <= 44
}
// MARK: - end PillFilter

func findPill() -> Pill? {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    for w in list where (w[kCGWindowOwnerName as String] as? String) == "Raycast" {
        guard let b = w[kCGWindowBounds as String] as? [String: CGFloat],
              let wd = b["Width"], let ht = b["Height"],
              isDictationPill(layer: w[kCGWindowLayer as String] as? Int ?? -1, width: wd, height: ht)
        else { continue }
        return Pill(id: w[kCGWindowNumber as String] as? Int ?? 0, pid: w[kCGWindowOwnerPID as String] as? pid_t ?? 0,
                    frame: CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: wd, height: ht))
    }
    return nil
}

/// Sets the pill's top-left (AX coordinates); returns where it landed.
func move(pill: Pill, to topLeft: CGPoint) -> CGPoint? {
    let app = AXUIElementCreateApplication(pill.pid)
    var v: CFTypeRef?
    guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &v) == .success,
          let windows = v as? [AXUIElement] else { return nil }
    for w in windows {
        var s: CFTypeRef?
        AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &s)
        var size = CGSize.zero
        if let s { AXValueGetValue(s as! AXValue, .cgSize, &size) }
        guard abs(size.width - pill.frame.width) < 2, abs(size.height - pill.frame.height) < 2 else { continue }
        var p = topLeft
        AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
        var after: CFTypeRef?
        AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &after)
        var landed = CGPoint.zero
        if let after { AXValueGetValue(after as! AXValue, .cgPoint, &landed) }
        return landed
    }
    return nil
}

// MARK: - Live words + level

final class Live {
    private let engine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var task: Task<Void, Never>?
    private var finalText = ""
    var onText: (String, String) -> Void = { _, _ in }
    /// 0...1, from the mic's loudness in decibels (-55 dB silent ... -12 dB loud).
    var onLevel: (CGFloat) -> Void = { _ in }

    func start() {
        finalText = ""
        task = Task { @MainActor in
            do {
                let transcriber = SpeechTranscriber(locale: Locale(identifier: "en-US"), transcriptionOptions: [],
                                                    reportingOptions: [.volatileResults], attributeOptions: [])
                let analyzer = SpeechAnalyzer(modules: [transcriber])
                self.analyzer = analyzer
                guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { return }
                let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
                self.input = cont
                let mic = engine.inputNode.outputFormat(forBus: 0)
                let converter = AVAudioConverter(from: mic, to: format)
                let onLevel = self.onLevel
                engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: mic) { buffer, _ in
                    if let ch = buffer.floatChannelData?[0], buffer.frameLength > 0 {
                        var sum: Float = 0
                        for i in 0 ..< Int(buffer.frameLength) { sum += ch[i] * ch[i] }
                        let db = 20 * log10(max(sqrt(sum / Float(buffer.frameLength)), 1e-7))
                        onLevel(CGFloat(min(1, max(0, (db + 55) / 43))))
                    }
                    guard let converter else { return }
                    let cap = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / mic.sampleRate) + 16
                    guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap) else { return }
                    var fed = false
                    converter.convert(to: out, error: nil) { _, status in
                        if fed { status.pointee = .noDataNow; return nil }
                        fed = true; status.pointee = .haveData; return buffer
                    }
                    cont.yield(AnalyzerInput(buffer: out))
                }
                engine.prepare()
                try engine.start()
                try await analyzer.start(inputSequence: stream)
                for try await result in transcriber.results {
                    let text = String(result.text.characters)
                    if result.isFinal { finalText += text; onText(finalText, "") } else { onText(finalText, text) }
                }
            } catch {
                log("transcriber error: \(error)")
            }
        }
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        input?.finish()
        let analyzer = self.analyzer
        Task { try? await analyzer?.finalizeAndFinishThroughEndOfInput() }
        task?.cancel()
        self.analyzer = nil
    }
}

// MARK: - Panel

let textFont: NSFont = {
    let base = NSFont.systemFont(ofSize: 16, weight: .medium)
    return base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 16) } ?? base
}()
let lineHeight: CGFloat = 23
let maxVisibleLines: CGFloat = 5
let glowBlue = NSColor(calibratedRed: 0.35, green: 0.62, blue: 1.0, alpha: 1)
let glowViolet = NSColor(calibratedRed: 0.72, green: 0.45, blue: 1.0, alpha: 1)
let glowDone = NSColor(calibratedRed: 0.38, green: 0.90, blue: 0.62, alpha: 1)

final class Panel: NSObject {
    let window: NSPanel
    let glass = NSVisualEffectView()
    let scroll = NSScrollView()
    let text = NSTextView()
    let fade = CAGradientLayer()
    let glow = CAGradientLayer()
    let width: CGFloat = 560, padX: CGFloat = 22, padY: CGFloat = 16
    var followTail = true
    var level: CGFloat = 0
    var finalText = "", liveText = ""
    var finishing = false

    override init() {
        window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        window.level = NSWindow.Level(rawValue: 102) // above Raycast's pill (layer 101)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.becomesKeyOnlyIfNeeded = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.appearance = NSAppearance(named: .vibrantDark)
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 24
        glass.layer?.cornerCurve = .continuous
        glass.layer?.masksToBounds = true
        glass.layer?.borderWidth = 1
        glass.layer?.borderColor = NSColor.white.withAlphaComponent(0.09).cgColor
        glass.layer?.backgroundColor = NSColor(white: 0.05, alpha: 0.6).cgColor

        text.isEditable = false
        text.isSelectable = true
        text.drawsBackground = false
        text.textContainerInset = .zero
        text.textContainer?.lineFragmentPadding = 0
        text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        scroll.documentView = text
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.wantsLayer = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        fade.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor]
        fade.locations = [0, 0.3, 1]

        // Bottom glow line: a soft gradient bar whose width and brightness follow the voice.
        glow.startPoint = CGPoint(x: 0, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 0.5)
        glow.cornerRadius = 1.5
        glow.shadowOpacity = 1
        glow.shadowRadius = 8
        glow.shadowOffset = .zero
        setGlow(colors: [glowBlue, glowViolet])

        glass.addSubview(scroll)
        window.contentView = glass
        glass.layer?.addSublayer(glow)

        // ~60 fps smoothing of the level so the line breathes instead of jitters.
        Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.animateGlow() }
    }

    func setGlow(colors: [NSColor]) {
        glow.colors = [colors[0].withAlphaComponent(0).cgColor, colors[0].cgColor, colors[1].cgColor,
                       colors[1].withAlphaComponent(0).cgColor]
        glow.locations = [0, 0.3, 0.7, 1]
        glow.shadowColor = colors[1].cgColor
    }

    private var shown: CGFloat = 0
    func animateGlow() {
        guard window.isVisible else { return }
        let target: CGFloat
        if finishing {
            let t = CACurrentMediaTime()
            target = 0.35 + 0.25 * CGFloat(sin(t * 3.2) + 1) / 2 // slow pulse while Raycast finishes
        } else {
            target = 0.12 + 0.88 * level
        }
        shown += (target - shown) * (target > shown ? 0.45 : 0.12) // quick attack, soft release
        let w = glass.bounds.width
        let lineW = w * (0.18 + 0.64 * shown)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glow.frame = CGRect(x: (w - lineW) / 2, y: 3, width: lineW, height: 2.5)
        glow.opacity = Float(0.35 + 0.65 * shown)
        CATransaction.commit()
    }

    var textWidth: CGFloat { width - padX * 2 }

    @objc func scrolled() {
        followTail = scroll.contentView.bounds.maxY >= text.frame.height - 4
    }

    func attributed() -> NSAttributedString {
        let para = NSMutableParagraphStyle()
        para.minimumLineHeight = lineHeight
        para.maximumLineHeight = lineHeight
        func run(_ s: String, _ a: CGFloat) -> NSAttributedString {
            NSAttributedString(string: s, attributes: [.font: textFont, .paragraphStyle: para, .kern: -0.15,
                                                       .foregroundColor: NSColor.white.withAlphaComponent(a)])
        }
        if finalText.isEmpty && liveText.isEmpty { return run("Listening…", 0.42) }
        let out = NSMutableAttributedString(attributedString: run(finalText.trimmingCharacters(in: .whitespaces),
                                                                  finishing ? 0.7 : 0.95))
        if !liveText.isEmpty {
            out.append(run((finalText.isEmpty ? "" : " ") + liveText.trimmingCharacters(in: .whitespaces), 0.5))
        }
        return out
    }

    /// Top edge fixed a fifth of the way down; grows to 5 lines, then scrolls.
    func render() {
        text.textStorage?.setAttributedString(attributed())
        text.frame.size.width = textWidth
        text.layoutManager?.ensureLayout(for: text.textContainer!)
        let used = max(ceil(text.layoutManager?.usedRect(for: text.textContainer!).height ?? lineHeight), lineHeight)
        text.frame.size.height = used
        let visibleH = min(used, lineHeight * maxVisibleLines)
        let h = visibleH + padY * 2 + 4
        let vis = (NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        let top = vis.maxY - vis.height * 0.20 + 28
        let frame = NSRect(x: vis.midX - width / 2, y: top - h, width: width, height: h)
        if window.frame != frame { window.setFrame(frame, display: true) }
        glass.frame = NSRect(origin: .zero, size: frame.size)
        scroll.frame = NSRect(x: padX, y: padY + 4, width: textWidth, height: visibleH)
        if used > visibleH + 1 {
            fade.frame = scroll.bounds
            scroll.layer?.mask = fade
        } else {
            scroll.layer?.mask = nil
        }
        if followTail { text.scrollToEndOfDocument(nil) }
    }

    func update(final: String, live: String) { finalText = final; liveText = live; render() }

    func show() {
        followTail = true
        finishing = false
        finalText = ""; liveText = ""; level = 0; shown = 0
        setGlow(colors: [glowBlue, glowViolet])
        render()
        let end = window.frame
        window.setFrame(end.offsetBy(dx: 0, dy: -8), display: false)
        window.alphaValue = 0
        window.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1)
            window.animator().alphaValue = 1
            window.animator().setFrame(end, display: true)
        }
    }

    func startFinishing() { finishing = true; liveText = ""; render() }

    func done(pasted: Bool) {
        finishing = false
        if pasted { setGlow(colors: [glowDone, glowDone]); level = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + (pasted ? 0.45 : 0)) {
            NSAnimationContext.runAnimationGroup { $0.duration = 0.3; self.window.animator().alphaValue = 0 } completionHandler: {
                self.window.orderOut(nil)
            }
        }
    }

    /// Centre of the panel in AX (top-left) coordinates, to tuck the pill behind it.
    var axCentre: CGPoint {
        let full = NSScreen.screens[0].frame
        return CGPoint(x: window.frame.midX, y: full.maxY - window.frame.midY)
    }
}

// MARK: - Control key: find the stop press, then hold back presses until Raycast is done

// Raycast's Dictate hotkey here is a lone Control. During a session the pill stays on screen
// until the text is pasted (measured: clipboard changes 0.1-0.2 s after the pill goes), so
// "finishing" starts at the stop press, not when the pill disappears.

// MARK: - HotkeyGuard
/// Decides which Control presses reach Raycast while a dictation is on screen. Pure: no clock, no I/O,
/// so tests/hotkey-guard-test.sh can run it.
///
/// Raycast's lone-Control hotkey fires on the release. So the stop press passes whole, down and up,
/// and its release is what starts finishing. Only presses that begin after that are held back, and a
/// held-back press is held back whole too: Raycast must never see a down without its up, or the
/// reverse, or it thinks Control is still held.
struct HotkeyGuard {
    enum Verdict { case pass, passAndStop, swallow }
    /// Raycast set to "press Control twice": the stop is the release of the second quick tap.
    var doubleTap = false
    /// Longest gap between the two releases of a double tap.
    static let doubleTapWindow = 0.6
    private(set) var stopped = false       // the stop press happened; Raycast is finishing
    private var firstTapUp: Double?        // double tap: when the first tap of a possible stop ended
    private var sessionStart: Double?      // pill on screen since
    private var combo = false              // another key went down while Control was held (a shortcut)
    private var swallowedDown = false      // the current press is held back; so is its release

    init(doubleTap: Bool = false) { self.doubleTap = doubleTap }

    mutating func sessionBegan(at t: Double) { sessionStart = t; stopped = false; combo = false; firstTapUp = nil }
    mutating func sessionEnded() { sessionStart = nil; stopped = false; firstTapUp = nil }
    mutating func otherKeyPressed() { combo = true }
    var inSession: Bool { sessionStart != nil }

    mutating func handle(down: Bool, at now: Double) -> Verdict {
        if down {
            combo = false
            if sessionStart != nil && stopped { swallowedDown = true; return .swallow }
            swallowedDown = false
            return .pass
        }
        if swallowedDown { swallowedDown = false; return .swallow }
        guard let start = sessionStart, !stopped else { return .pass }
        // Releases in the first 0.4 s belong to the press that started the dictation.
        guard !combo, now - start > 0.4 else { firstTapUp = nil; return .pass }
        if doubleTap {
            // The stop is the second of two quick lone taps.
            if let first = firstTapUp, now - first <= HotkeyGuard.doubleTapWindow {
                stopped = true; return .passAndStop
            }
            firstTapUp = now
            return .pass
        }
        // Single press: a lone release is the stop (a tap in toggle mode, or letting go in hold-to-talk).
        stopped = true
        return .passAndStop
    }
}
// MARK: - end HotkeyGuard

/// Feeds Control (and other key) events from CGEventTaps into HotkeyGuard.
///
/// The taps run on their own thread, never the main one: a tap that can hold keys back makes
/// every Control press wait for its answer, so it must never queue behind the panel, the audio
/// engine or the speech service. Other keys go through a listen-only tap, which macOS never
/// waits for.
final class ControlWatch {
    private var rules = HotkeyGuard(doubleTap: hotkey == "double-control")
    private let lock = NSLock()
    var onStop: () -> Void = {}
    fileprivate var controlTap: CFMachPort?
    fileprivate var keyTap: CFMachPort?

    func sessionBegan() { lock.withLock { rules.sessionBegan(at: ProcessInfo.processInfo.systemUptime) } }
    func sessionEnded() { lock.withLock { rules.sessionEnded() } }

    private var idleUps: [Double] = []

    fileprivate func control(down: Bool) -> HotkeyGuard.Verdict {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            // Outside a dictation, note each quick double tap: if no "pill … tucked" follows,
            // the keys arrived and Raycast did not start.
            if !rules.inSession && !down {
                idleUps = (idleUps + [now]).filter { now - $0 <= HotkeyGuard.doubleTapWindow }
                if idleUps.count == 2 { log("double Control pressed, no dictation on screen yet") }
            }
            return rules.handle(down: down, at: now)
        }
    }
    fileprivate func otherKey() { lock.withLock { rules.otherKeyPressed() } }

    func install() {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            let me = Unmanaged.passUnretained(self).toOpaque()
            controlTap = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                eventsOfInterest: CGEventMask(1 << CGEventType.flagsChanged.rawValue),
                callback: { _, type, event, info in
                    let watch = Unmanaged<ControlWatch>.fromOpaque(info!).takeUnretainedValue()
                    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                        log("control tap was switched off by macOS (\(type == .tapDisabledByTimeout ? "too slow" : "user input")); back on")
                        if let t = watch.controlTap { CGEvent.tapEnable(tap: t, enable: true) }
                        return Unmanaged.passUnretained(event)
                    }
                    let key = event.getIntegerValueField(.keyboardEventKeycode)
                    guard key == 59 || key == 62 else { return Unmanaged.passUnretained(event) }
                    let down = event.flags.contains(.maskControl)
                    switch watch.control(down: down) {
                    case .pass:
                        return Unmanaged.passUnretained(event)
                    case .passAndStop:
                        DispatchQueue.main.async { watch.onStop() }
                        return Unmanaged.passUnretained(event)
                    case .swallow:
                        log("held back Control \(down ? "down" : "up") while Raycast was finishing")
                        return nil
                    }
                }, userInfo: me)
            // Never hold back other keys: Raycast reads Cmd+Return and Cmd+Esc after these taps
            // (tested 2026-12-12), so holding them back would take them from Raycast too.
            keyTap = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly,
                eventsOfInterest: CGEventMask(1 << CGEventType.keyDown.rawValue),
                callback: { _, type, event, info in
                    let watch = Unmanaged<ControlWatch>.fromOpaque(info!).takeUnretainedValue()
                    if type == .keyDown { watch.otherKey() }
                    else if let t = watch.keyTap { CGEvent.tapEnable(tap: t, enable: true) }
                    return Unmanaged.passUnretained(event)
                }, userInfo: me)
            for tap in [controlTap, keyTap].compactMap({ $0 }) {
                CFRunLoopAddSource(CFRunLoopGetCurrent(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            ready.signal()
            CFRunLoopRun()
        }
        thread.name = "control-watch"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        log(controlTap != nil ? "control watch on (own thread)" : "control watch unavailable (needs Accessibility)")
    }
}

/// Logs when the main thread (panel, audio, speech) stops answering for over a second, so a
/// freeze report can be matched to this app or ruled out.
func watchMainThread() {
    let queue = DispatchQueue(label: "main-watchdog", qos: .utility)
    var lastBeat = ProcessInfo.processInfo.systemUptime
    var reported = false
    let beatLock = NSLock()
    Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
        beatLock.withLock { lastBeat = ProcessInfo.processInfo.systemUptime }
    }
    func check() {
        let gap = ProcessInfo.processInfo.systemUptime - beatLock.withLock { lastBeat }
        if gap > 1.0 && !reported { reported = true; log(String(format: "main thread stalled %.1fs", gap)) }
        if gap <= 1.0 && reported { reported = false; log("main thread answering again") }
        queue.asyncAfter(deadline: .now() + 0.5, execute: check)
    }
    queue.async(execute: check)
}

// MARK: - Wiring

final class Sidecar: NSObject, NSApplicationDelegate {
    let panel = Panel()
    let live = Live()
    var current: Int?
    var hiddenSpot: CGPoint?
    var stoppedAt: Date?
    var clipboardAtStop = 0
    var clipboardAtStart = 0
    var pillGone = false
    let afterPillTimeout: TimeInterval = 1.5
    var pillGoneAt: Date?
    let control = ControlWatch()

    func applicationDidFinishLaunching(_ note: Notification) {
        log("dictation-sidecar running, mode=\(mode)\(followApp.isEmpty ? "" : " " + followApp), accessibility trusted=\(AXIsProcessTrusted())")
        live.onText = { [weak self] f, l in DispatchQueue.main.async { self?.panel.update(final: f, live: l) } }
        live.onLevel = { [weak self] l in DispatchQueue.main.async { self?.panel.level = l } }
        control.onStop = { [weak self] in
            guard let self else { return }
            log("stop press: Raycast is finishing")
            self.stoppedAt = Date()
            self.live.stop()
            self.panel.startFinishing()
        }
        watchMainThread()
        if mode == "raycast" { waitForAccessibility() }
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in self?.tick() }
    }

    /// Raycast mode needs Accessibility. Asking once puts this app in the Accessibility list
    /// (switched off), so the user only flips the switch; the grant is picked up without a restart.
    func waitForAccessibility() {
        let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        if AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary) { accessibilityReady(); return }
        log("waiting for Accessibility: System Settings > Privacy & Security > Accessibility > DictationSidecar")
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] timer in
            guard AXIsProcessTrusted() else { return }
            timer.invalidate()
            log("Accessibility granted")
            self?.accessibilityReady()
        }
    }

    func accessibilityReady() {
        if guardHotkey { control.install() }
        if let pill = findPill(), pill.id == current { tuck(pill) }
    }

    func tuck(_ pill: Pill) {
        let c = panel.axCentre
        hiddenSpot = move(pill: pill, to: CGPoint(x: c.x - pill.frame.width / 2, y: c.y - pill.frame.height / 2))
    }

    func finish(pasted: Bool) {
        let secs = stoppedAt.map { Date().timeIntervalSince($0) } ?? 0
        log(pasted ? String(format: "raycast copied the result %.1fs after stop", secs)
                   : String(format: "no paste %.1fs after stop (cancelled); closing", secs))
        stoppedAt = nil
        pillGone = false
        control.sessionEnded()
        panel.done(pasted: pasted)
    }

    var appSession = false

    /// App mode: the session is "that app holds the mic". The paste usually lands on release,
    /// so finishing waits briefly for a clipboard change.
    func tickApp() {
        let holds = appHoldsMic(followApp)
        if holds && !appSession {
            if stoppedAt != nil { finish(pasted: false) }
            appSession = true
            clipboardAtStart = NSPasteboard.general.changeCount
            panel.show()
            live.start()
            log("\(followApp) took the mic")
        } else if !holds && appSession {
            appSession = false
            stoppedAt = Date()
            clipboardAtStop = clipboardAtStart
            pillGone = true
            live.stop()
            panel.startFinishing()
            log("\(followApp) released the mic")
        } else if let t = stoppedAt {
            if NSPasteboard.general.changeCount != clipboardAtStop { finish(pasted: true) }
            else if Date().timeIntervalSince(t) > 3 { finish(pasted: false) }
        }
    }

    func tick() {
        if mode == "app" { tickApp(); return }
        let pill = findPill()
        if let pill, pill.id != current {
            if stoppedAt != nil { finish(pasted: false) }
            current = pill.id
            control.sessionBegan()
            clipboardAtStart = NSPasteboard.general.changeCount
            pillGone = false
            panel.show()
            tuck(pill)
            log("pill \(pill.id) \(Int(pill.frame.width))x\(Int(pill.frame.height)) "
                + (hiddenSpot == nil ? "seen; cannot move it without Accessibility" : "tucked"))
            live.start()
        } else if let pill, pill.id == current, let spot = hiddenSpot,
                  abs(pill.frame.origin.x - spot.x) > 2 || abs(pill.frame.origin.y - spot.y) > 2 {
            tuck(pill) // Raycast put it back
        } else if pill == nil, current != nil {
            // The pill leaves when Raycast is done; the clipboard confirms the copy.
            log("pill \(current!) gone")
            current = nil
            hiddenSpot = nil
            if stoppedAt == nil { stoppedAt = Date(); live.stop(); panel.startFinishing() }
            clipboardAtStop = clipboardAtStart
            pillGone = true
            pillGoneAt = Date()
        } else if stoppedAt != nil, pillGone, let gone = pillGoneAt {
            // Raycast copies 0.1-0.2 s after the pill goes. No copy by then means a cancel:
            // end at once, so the guard never holds Control back after it.
            if NSPasteboard.general.changeCount != clipboardAtStop { finish(pasted: true) }
            else if Date().timeIntervalSince(gone) > afterPillTimeout { finish(pasted: false) }
        } else if let t = stoppedAt, Date().timeIntervalSince(t) > 60 {
            finish(pasted: false) // never stuck swallowing Control
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = Sidecar()
app.delegate = delegate
app.run()
