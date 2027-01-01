// HapticBass · turns the trackpad's haptic motor into a (tiny) subwoofer for whatever your Mac is playing.
//
// Build:  swiftc -O HapticBass.swift -o HapticBass      (macOS 13 or later)
// Run:    ./HapticBass     ↑↓ pick a setting · ←→ change it · space pause · r reset · q quit
//
// How: like HapticSpeaker, but it only listens to the bass (20–200 Hz by default). Strength follows how much bass
// there is, so kicks and drops thump and everything else stays quiet. The motor can't make real sub-bass, so notes
// below "Bass fold" are lifted by whole octaves. Keep that low: lifting a lot changes the pitch, and then it stops sounding like bass.
// The motor is driven through MultitouchSupport, a private framework, the way nospeaker by Cody Collier does
// it (MIT License). It may change with any macOS update, and the motor is never driven past its normal maximum.

import Accelerate
import CoreAudio
import CoreMedia
import Darwin
import Foundation
import ScreenCaptureKit

let sampleRate = 16000.0

// MARK: - Settings: each one is a fixed list of values and an index into it, so it can never hold a bad value

enum Setting: Int, CaseIterable {
    case sync, volume, burst, window, tones, detail, lowCut, highCut, bassFold, glide, squash
}

struct Knob {
    let name: String
    let hint: String
    let values: [Double]
    let start: Double
    let show: (Double) -> String
}

let percent: (Double) -> String = { "\(Int(($0 * 100).rounded()))%" }
let knobs: [Knob] = [
    Knob(name: "Vol sync", hint: "follow speaker volume", values: [0, 1], start: 1, show: { $0 == 0 ? "off" : "on" }),
    Knob(name: "Volume", hint: "motor strength", values: (0...40).map { Double($0) / 20 }, start: 1, show: percent),
    Knob(name: "Burst", hint: "time per update", values: [2, 3, 4, 5, 8, 10, 15, 20, 30, 50], start: 2, show: { "\(Int($0)) ms" }),
    Knob(name: "Window", hint: "audio per update", values: [32, 64, 128, 256], start: 128, show: { "\(Int($0)) ms" }),
    Knob(name: "Tones", hint: "notes at once", values: (1...8).map(Double.init), start: 4, show: { "\(Int($0))" }),
    Knob(name: "Detail", hint: "quietest note kept", values: [0.5, 0.3, 0.2, 0.15, 0.1, 0.05], start: 0.15, show: { "≥\(Int(($0 * 100).rounded()))%" }),
    Knob(name: "Low cut", hint: "ignore rumble below", values: [10, 15, 20, 25, 30, 40, 50], start: 30, show: { "\(Int($0)) Hz" }),
    Knob(name: "High cut", hint: "bass ends here", values: [80, 100, 120, 150, 200, 250, 300, 400], start: 300, show: { "\(Int($0)) Hz" }),
    Knob(name: "Bass fold", hint: "lift sub-bass up", values: [0, 30, 40, 50, 60, 70, 80, 100, 120], start: 40, show: { $0 == 0 ? "off" : "<\(Int($0)) Hz" }),
    Knob(name: "Glide", hint: "ease volume changes", values: (0...9).map { Double($0) / 10 }, start: 0.3, show: percent),
    Knob(name: "Squash", hint: "lift quiet bass", values: (0...9).map { Double($0) / 10 }, start: 0.2, show: percent),
]

struct Config {
    var index = knobs.map { k in k.values.firstIndex { abs($0 - k.start) < 1e-9 }! }
    var paused = false
    subscript(_ s: Setting) -> Double { knobs[s.rawValue].values[index[s.rawValue]] }
    mutating func step(_ s: Setting, by delta: Int) {
        index[s.rawValue] = min(knobs[s.rawValue].values.count - 1, max(0, index[s.rawValue] + delta))
    }
}

// MARK: - State shared by the capture, player and screen threads (only touched under `lock`)

let maxWindow = 4096                        // 256 ms, the longest window
let lock = NSLock()
var config = Config()
var ring = [Float](repeating: 0, count: maxWindow)
var lastAudio = -1.0
var meterLevel = 0.0
var meterSpeaker = -1.0       // the speaker volume being followed, or -1 when Sync is off
var meterTones: [(hz: Double, amp: Double)] = []
var quit = false

func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

let clockStart = mach_absolute_time()
let ticksPerSecond: Double = { var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb); return 1e9 * Double(tb.denom) / Double(tb.numer) }()
func now() -> Double { Double(mach_absolute_time() - clockStart) / ticksPerSecond }

func fail(_ message: String) -> Never {
    FileHandle.standardError.write("\nHapticBass: \(message)\n\n".data(using: .utf8)!)
    exit(1)
}

// MARK: - Motor (MultitouchSupport, looked up at run time)

let framework = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW)
func sym<T>(_ name: String, _: T.Type) -> T? { framework.flatMap { dlsym($0, name) }.map { unsafeBitCast($0, to: T.self) } }

let createList = sym("MTDeviceCreateList", (@convention(c) () -> Unmanaged<CFArray>?).self)
let getID = sym("MTDeviceGetDeviceID", (@convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt64>) -> Int32).self)
let isBuiltIn = sym("MTDeviceIsBuiltIn", (@convention(c) (UnsafeMutableRawPointer) -> Bool).self)
let actuatorCreate = sym("MTActuatorCreateFromDeviceID", (@convention(c) (UInt64) -> Unmanaged<CFTypeRef>?).self)
let actuatorOpen = sym("MTActuatorOpen", (@convention(c) (CFTypeRef) -> Int32).self)
let actuatorClose = sym("MTActuatorClose", (@convention(c) (CFTypeRef) -> Int32).self)
let actuationCreate = sym("MTActuationCreateFromDictionary", (@convention(c) (CFDictionary, Int32) -> UnsafeMutableRawPointer?).self)
let actuate = sym("MTActuationActuate", (@convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer, UInt32, Float, Float) -> Int32).self)

final class Motor {
    let actuator: CFTypeRef
    let builtIn: Bool

    /// Opens the built-in trackpad's motor, or an external Magic Trackpad's if there's no built-in one.
    init() {
        guard let createList, let getID, let actuatorCreate, let actuatorOpen, actuationCreate != nil, actuate != nil else {
            fail("this version of macOS doesn't have the trackpad functions it needs.")
        }
        guard let list = createList()?.takeRetainedValue() else { fail("no trackpad was found.") }
        var devices: [(id: UInt64, builtIn: Bool)] = []
        for i in 0..<CFArrayGetCount(list) {
            guard let raw = CFArrayGetValueAtIndex(list, i) else { continue }
            let device = UnsafeMutableRawPointer(mutating: raw)
            var id: UInt64 = 0
            if getID(device, &id) == 0 { devices.append((id, isBuiltIn?(device) ?? false)) }
        }
        for d in devices.sorted(by: { $0.builtIn && !$1.builtIn }) {
            if let ref = actuatorCreate(d.id)?.takeRetainedValue(), actuatorOpen(ref) == 0 {
                actuator = ref; builtIn = d.builtIn; return
            }
        }
        fail("no trackpad with a haptic motor (Force Touch) was found.")
    }

    /// Plays `tones` together for about `ms` at `level` (0…1). Each tone stops at the end of its last whole cycle.
    /// Returns how long (ms) the burst lasts: a whole number of cycles of the loudest tone, so the next burst can start
    /// exactly when this one ends (no gaps or overlaps, which would pulse the motor at the burst rate).
    @discardableResult
    func play(_ tones: [(hz: Double, amp: Double)], ms: Double, level: Double) -> Double {
        guard let lead = tones.max(by: { $0.amp < $1.amp }), level > 0 else { return ms }
        let span = max(1, (ms * lead.hz / 1000).rounded(.up)) * 1000 / lead.hz
        let sum = max(tones.reduce(0) { $0 + $1.amp }, 1e-9)
        let shape: [String: Any] = [
            "BaseWaveform": ["Type": "Gaussian", "Amplitude": 0.0, "DurationMS": span],
            "Tones": tones.map { t -> [String: Any] in
                let length = max(1, (span * t.hz / 1000).rounded()) * 1000 / t.hz
                return ["Type": "Sine", "Amplitude": t.amp / sum, "DurationMS": length, "DelayMS": 0.0, "FrequencykHz": t.hz / 1000]
            },
        ]
        guard let actuation = actuationCreate!(shape as CFDictionary, 0) else { return span }
        _ = actuate!(actuation, Unmanaged.passUnretained(actuator as AnyObject).toOpaque(), 0, Float(min(1, level)), 0)
        Unmanaged<AnyObject>.fromOpaque(actuation).release()
        return span
    }

    func close() { _ = actuatorClose?(actuator) }
}

// MARK: - Analysis: the strongest frequencies in the latest audio

/// One FFT and window per window length, made up front and never changed.
struct Analyzer {
    let size: Int
    let fft: vDSP.FFT<DSPSplitComplex>
    let hann: [Float]
    init(ms: Double) {
        size = Int(sampleRate * ms / 1000)
        fft = vDSP.FFT(log2n: vDSP_Length(log2(Double(size))), radix: .radix2, ofType: DSPSplitComplex.self)!
        hann = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
    }

    func peaks(_ x: [Float], count: Int, detail: Double, low: Double, high: Double, fold: Double) -> (tones: [(hz: Double, amp: Double)], band: Double) {
        let half = size / 2, binHz = sampleRate / Double(size)
        var re = [Float](repeating: 0, count: half), im = re, mag = re
        vDSP.multiply(x, hann).withUnsafeBytes { input in
            re.withUnsafeMutableBufferPointer { rp in
                im.withUnsafeMutableBufferPointer { ip in
                    var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    vDSP_ctoz(input.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half))
                    fft.forward(input: split, output: &split)
                    vDSP_zvabs(&split, 1, &mag, 1, vDSP_Length(half))
                }
            }
        }
        let first = max(1, Int((low / binHz).rounded(.up))), last = min(half - 2, Int(high / binHz))
        guard first <= last else { return ([], 0) }
        let band = sqrt((first...last).reduce(0.0) { $0 + Double(mag[$1]) * Double(mag[$1]) }) / (Double(size) / 4) / 1.73   // ≈ rms of the bass
        let found = (first...last)
            .filter { mag[$0] > mag[$0 - 1] && mag[$0] >= mag[$0 + 1] }
            .sorted { mag[$0] > mag[$1] }
            .prefix(count)
        let loudest = Double(found.first.map { mag[$0] } ?? 0)
        let tones = found.filter { Double(mag[$0]) >= loudest * detail }.map { k in
            let a = Double(mag[k - 1]), b = Double(mag[k]), c = Double(mag[k + 1]), d = a - 2 * b + c
            var hz = (Double(k) + (d < 0 ? 0.5 * (a - c) / d : 0)) * binHz     // parabolic fit between bins
            while hz < fold { hz *= 2 }                                         // bass up by octaves
            return (hz, b)
        }
        return (tones, band)
    }
}
let analyzers = knobs[Setting.window.rawValue].values.map(Analyzer.init)

// MARK: - Speaker volume (CoreAudio): the output device's own volume, 0 when muted. 1 if it has no volume control.

func speakerVolume() -> Double {
    var device = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                             mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return 1 }
    var muted: UInt32 = 0
    size = UInt32(MemoryLayout<UInt32>.size)
    address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput,
                                         mElement: kAudioObjectPropertyElementMain)
    if AudioObjectGetPropertyData(device, &address, 0, nil, &size, &muted) == noErr, muted != 0 { return 0 }
    var volume: Float32 = 1
    size = UInt32(MemoryLayout<Float32>.size)
    address = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                         mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &volume) == noErr else { return 1 }
    return Double(min(1, max(0, volume)))
}

// MARK: - Capture (ScreenCaptureKit, audio only)

/// Starts an asynchronous call and waits for its reply, keeping the main run loop turning meanwhile (the reply
/// can be delivered on the main thread, so blocking it would deadlock). Returns false after `seconds`.
func waitFor(_ seconds: Double, _ call: (@escaping () -> Void) -> Void) -> Bool {
    let replied = NSLock(), deadline = Date(timeIntervalSinceNow: seconds)
    var done = false
    call { replied.lock(); done = true; replied.unlock() }
    while Date() < deadline {
        replied.lock(); let finished = done; replied.unlock()
        if finished { return true }
        RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
    }
    return false
}

final class Capture: NSObject, SCStreamOutput, SCStreamDelegate {
    var stream: SCStream?

    func start() {
        var content: SCShareableContent?, problem: Error?
        let answered = waitFor(10) { reply in
            SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content = $0; problem = $1; reply() }
        }
        if !answered { fail("macOS didn't answer when it asked to hear your Mac's audio. Try again.") }
        guard let display = content?.displays.first else {
            fail("""
            macOS didn't allow it to hear your Mac's audio\(problem.map { " (\($0.localizedDescription))" } ?? "").
            Turn on your terminal app in System Settings → Privacy & Security → Screen & System Audio Recording,
            then quit and reopen the terminal.
            """)
        }
        let settings = SCStreamConfiguration()
        settings.capturesAudio = true
        settings.excludesCurrentProcessAudio = true
        settings.sampleRate = Int(sampleRate)
        settings.channelCount = 1
        settings.width = 2; settings.height = 2
        settings.minimumFrameInterval = CMTime(value: 1, timescale: 1)
        let stream = SCStream(filter: SCContentFilter(display: display, excludingApplications: [], exceptingWindows: []),
                              configuration: settings, delegate: self)
        do { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: DispatchQueue(label: "capture")) }
        catch { fail("couldn't set up audio capture (\(error.localizedDescription)).") }
        let started = waitFor(10) { reply in stream.startCapture { problem = $0; reply() } }
        if !started { fail("audio capture didn't start in time. Try again.") }
        if let problem { fail("audio capture didn't start (\(problem.localizedDescription)).") }
        self.stream = stream
    }

    func stop() {
        guard let stream else { return }
        _ = waitFor(1) { reply in stream.stopCapture { _ in reply() } }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, buffer.isValid else { return }
        var list = AudioBufferList(), block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            buffer, bufferListSizeNeededOut: nil, bufferListOut: &list, bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &block) == noErr,
              let data = list.mBuffers.mData else { return }
        let samples = UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self),
                                          count: Int(list.mBuffers.mDataByteSize) / MemoryLayout<Float>.size)
        locked {
            ring.removeFirst(min(samples.count, maxWindow))
            ring.append(contentsOf: samples.suffix(maxWindow))
            lastAudio = now()
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { locked { quit = true } }
}

// MARK: - Player: one burst of tones at a time, on its own thread

func runPlayer(_ motor: Motor) {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0)
    var peak = 0.01, level = 0.0, next = now(), speaker = 1.0, speakerAt = -1.0
    while true {
        let (c, latest, hearing, done) = locked { (config, ring, now() - lastAudio < 0.25, quit) }
        if done { break }
        let burst = c[.burst] / 1000
        if c[.sync] > 0 && now() - speakerAt > 0.1 { speaker = speakerVolume(); speakerAt = now() }     // asked ten times a second
        // Gentle curve plus a built-in lift, so "Boost 100%" already hits hard: 25% speaker → 75%, 44% → 100%.
        let follow = c[.sync] > 0 ? 1.5 * speaker.squareRoot() : 1
        let analyzer = analyzers[c.index[Setting.window.rawValue]]
        let window = Array(latest.suffix(analyzer.size))
        let (found, rms) = analyzer.peaks(window, count: Int(c[.tones]), detail: c[.detail], low: c[.lowCut], high: c[.highCut], fold: c[.bassFold])
        peak = max(rms, peak * exp(-burst / 4), 0.01)       // jumps to loud parts, relaxes over ~4 s
        let rel = rms / peak
        let target = hearing && rms > 0.003 && rel > 0.1 ? min(1, pow(rel, 1 - c[.squash])) : 0
        let smooth = pow(c[.glide], max(burst, 0.002) / 0.02)      // glide is "per 20 ms", so bursts of any length feel alike
        level = c.paused ? 0 : level + (target - level) * (1 - smooth)
        let tones = level > 0.02 ? found : []
        let played = motor.play(tones, ms: c[.burst], level: level * c[.volume] * follow) / 1000
        locked { meterLevel = min(1, level * c[.volume] * follow); meterSpeaker = c[.sync] > 0 ? speaker : -1; meterTones = tones }
        next = max(next + max(burst, played), now())                     // never try to catch up on missed bursts
        while now() < next - 0.0015 { usleep(300) }
        while now() < next {}
    }
}

// MARK: - Screen: every line is cut to the window's width, and only as many lines as fit are drawn

var savedTerminal = termios()
func enterScreen() {
    tcgetattr(STDIN_FILENO, &savedTerminal)
    var raw = savedTerminal
    raw.c_lflag &= ~tcflag_t(ICANON | ECHO)
    tcsetattr(STDIN_FILENO, TCSANOW, &raw)
    print("\u{1B}[?1049h\u{1B}[?25l\u{1B}[?7l", terminator: "")    // own screen, no cursor, no wrapping
}
func leaveScreen() {
    print("\u{1B}[?7h\u{1B}[?25h\u{1B}[?1049l", terminator: "")
    fflush(stdout)
    tcsetattr(STDIN_FILENO, TCSANOW, &savedTerminal)
}

func terminalSize() -> (w: Int, h: Int) {
    var ws = winsize()
    guard ioctl(STDOUT_FILENO, TIOCGWINSZ, &ws) == 0, ws.ws_col > 0, ws.ws_row > 0 else { return (80, 24) }
    return (Int(ws.ws_col), Int(ws.ws_row))
}

/// A bar in eighths of a cell, so 8 cells show 64 distinct steps.
func bar(_ fraction: Double, _ width: Int) -> String {
    let eighths = Int((max(0, min(1, fraction)) * Double(width * 8)).rounded())
    let partial = ["", "▏", "▎", "▍", "▌", "▋", "▊", "▉"][eighths % 8]
    let drawn = String(repeating: "█", count: eighths / 8) + partial
    return drawn + String(repeating: "·", count: width - drawn.count)
}
func pad(_ s: String, _ width: Int) -> String { s.count >= width ? s : s + String(repeating: " ", count: width - s.count) }

func draw(selected: Int, builtIn: Bool, size: (w: Int, h: Int)) {
    let (c, level, tones, hearing, speaker) = locked { (config, meterLevel, meterTones, now() - lastAudio < 0.25, meterSpeaker) }
    var lines: [(text: String, inverse: Bool, hint: String)] = []
    lines.append((" HapticBass  " + (c.paused ? "paused" : hearing ? "live" : "silent"), false, ""))
    lines.append((" " + (builtIn ? "built-in trackpad" : "Magic Trackpad"), false, ""))
    lines.append(("", false, ""))
    for s in Setting.allCases {
        let k = knobs[s.rawValue], i = c.index[s.rawValue]
        // With Sync on, the speaker volume sets the strength and "Volume" only adds or trims on top of it.
        let synced = s == .volume && c[.sync] > 0
        let name = synced ? "Boost" : k.name, hint = synced ? "on top of speaker volume" : k.hint
        let mark = s.rawValue == selected ? "▸" : " "
        let text = " \(mark) \(pad(name, 9)) \(bar(Double(i) / Double(k.values.count - 1), 8)) \(pad(k.show(k.values[i]), 7))"
        lines.append((text, s.rawValue == selected, hint))
    }
    lines.append(("", false, ""))
    if speaker >= 0 { lines.append(("   Speaker   \(bar(speaker, 8)) \(percent(speaker))", false, "")) }
    lines.append(("   Level     \(bar(level, 8))", false, ""))
    let loudest = tones.map(\.amp).max() ?? 1
    for t in tones.sorted(by: { $0.hz < $1.hz }) {
        lines.append(("   \(pad(String(Int(t.hz.rounded())), 5)) Hz  \(bar(t.amp / loudest, 8))", false, ""))
    }
    lines.append(("", false, ""))
    lines.append((" ↑↓ pick  ←→ set", false, ""))
    lines.append((" space pause", false, ""))
    lines.append((" r reset  q quit", false, ""))

    var out = "\u{1B}[H"
    for (n, line) in lines.prefix(size.h).enumerated() {
        let text = String(line.text.prefix(size.w))
        let fits = !line.hint.isEmpty && text.count + 2 + line.hint.count <= size.w     // whole hint, or none
        let hint = fits ? "  \u{1B}[2m\(line.hint)\u{1B}[0m" : ""
        out += (line.inverse ? "\u{1B}[7m\(text)\u{1B}[0m" : text) + hint + "\u{1B}[K"
        if n < min(lines.count, size.h) - 1 { out += "\r\n" }
    }
    out += "\u{1B}[J"
    print(out, terminator: "")
    fflush(stdout)
}

// MARK: - Keys

/// Bytes read but not yet understood: an arrow key can arrive split across two reads.
var pending: [UInt8] = []

/// Waits up to `timeout` ms for keys and applies them. Returns false when it's time to quit.
func handleKeys(_ selected: inout Int, timeout: Int32) -> Bool {
    var fd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    guard poll(&fd, 1, timeout) > 0 else { pending.removeAll(); return true }   // a lone esc that never finished
    var buf = [UInt8](repeating: 0, count: 64)
    let n = read(STDIN_FILENO, &buf, buf.count)
    guard n > 0 else { return false }
    pending += buf[0..<n]
    let esc: UInt8 = 0x1B, bracket = UInt8(ascii: "[")
    while let key = pending.first {
        if key == esc {
            if pending.count < 3 { break }                                    // wait for the rest
            guard pending[1] == bracket else { pending.removeFirst(); continue }
            let s = Setting.allCases.count
            switch pending[2] {
            case UInt8(ascii: "A"): selected = (selected + s - 1) % s
            case UInt8(ascii: "B"): selected = (selected + 1) % s
            case UInt8(ascii: "C"): locked { config.step(Setting(rawValue: selected)!, by: 1) }
            case UInt8(ascii: "D"): locked { config.step(Setting(rawValue: selected)!, by: -1) }
            default: break
            }
            pending.removeFirst(3)
            continue
        }
        pending.removeFirst()
        switch key {
        case UInt8(ascii: "q"), UInt8(ascii: "Q"): return false
        case UInt8(ascii: " "): locked { config.paused.toggle() }
        case UInt8(ascii: "r"), UInt8(ascii: "R"): locked { config = Config() }
        default: break
        }
    }
    return true
}

// MARK: - Main

guard #available(macOS 13.0, *) else { fail("it needs macOS 13 or later.") }
guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else { fail("run it in a terminal window.") }

let motor = Motor()
let capture = Capture()
capture.start()

signal(SIGINT) { _ in quit = true }       // a plain store: the loops below see it within one frame
signal(SIGTERM) { _ in quit = true }
enterScreen()
let playerDone = DispatchSemaphore(value: 0)
Thread { runPlayer(motor); playerDone.signal() }.start()

var selected = 0
var lastSize = (w: 0, h: 0)
while handleKeys(&selected, timeout: 50) && !locked({ quit }) {
    let size = terminalSize()
    if size != lastSize { print("\u{1B}[2J", terminator: ""); lastSize = size }
    draw(selected: selected, builtIn: motor.builtIn, size: size)
}

locked { quit = true }
playerDone.wait()
capture.stop()
motor.close()
leaveScreen()
