import AVFAudio
import AudioToolbox
import CoreMedia
import QuartzCore
import os.lock

/// Sound on the iPad. One RemoteIO unit reads the capture card's USB audio and feeds the speakers (or AirPods) in the
/// same callback, which is the shortest path iPadOS offers; clips and test patterns push their sound in with `enqueue`.
///
/// iPadOS decides which microphone an app hears. If the card's USB audio isn't the current input, the "microphone" is
/// the iPad's own, and playing it through the speakers would howl. So input is only ever used while the route says it
/// comes from USB, and that's checked again on every route change.
final class CaptureAudioEngine: @unchecked Sendable {
    static let sampleRate: Double = 48_000
    private static let maxFrames = 4096

    /// Read the capture card (true) or only play what's passed to `enqueue` (false). Set before `start`.
    var usesCard = false
    /// The card's sound as interleaved stereo, with the host time of its first sample. Called on the audio thread.
    var onCardPCM: (@Sendable (UnsafePointer<Float>, Int, Double) -> Void)?

    private let line = DelayLine()
    /// Shared by every engine: the audio session is one per app, so one viewer closing and the next opening must take turns.
    private static let sharedQueue = DispatchQueue(label: "app.castlight.audio", qos: .userInitiated)
    private var queue: DispatchQueue { Self.sharedQueue }
    private var unit: AudioUnit?
    private var wantRunning = false
    private var observers: [NSObjectProtocol] = []
    private var restartScheduled = false
    private let inputScratch: UnsafeMutablePointer<Float>
    private var delayMs = 0.0

    // Shared with the audio thread
    private var lock = os_unfair_lock_s()
    private var _enabled = true, _muted = false, _volume: Float = 1
    private var _cardIsInput = false
    private var _inputChannels = 2
    private var _inputLatency = 0.0
    private var _peak: Float = 0
    private var _inputErrors = 0
    private var _state = "stopped"
    private var _clipOffset: Double?

    init() {
        inputScratch = .allocate(capacity: Self.maxFrames * 2)
        inputScratch.initialize(repeating: 0, count: Self.maxFrames * 2)
    }

    deinit {
        if let unit { AudioOutputUnitStop(unit); AudioComponentInstanceDispose(unit) }
        observers.forEach(NotificationCenter.default.removeObserver)
        inputScratch.deallocate()
    }

    private func locked<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }
        return body()
    }

    var enabled: Bool { get { locked { _enabled } } set { locked { _enabled = newValue } } }
    var muted: Bool { get { locked { _muted } } set { locked { _muted = newValue } } }
    var volume: Float { get { locked { _volume } } set { locked { _volume = max(0, min(2, newValue)) } } }
    var bufferedMs: Double { Double(line.bufferedFrames) / Self.sampleRate * 1000 }

    /// For the session log: what's being heard, and the loudest sample since the last look (silence shows up as 0).
    var stateSummary: String {
        locked {
            let peak = _peak
            _peak = 0
            return "\(_state), peak \(String(format: "%.3f", peak)), \(_inputErrors) input errors, \(line.jumps) delay jumps"
        }
    }

    func setDelayMs(_ ms: Double) {
        delayMs = ms
        // The card is read in the callback that plays it, so its delay is exact. The test pattern hands over each piece
        // just as it's due, so there it takes a little delay not to run dry.
        line.configure(delayFrames: Int((usesCard ? ms : max(ms, 10)) * Self.sampleRate / 1000), slack: usesCard ? 96 : 480)
    }

    func start() {
        queue.async { [self] in
            wantRunning = true
            observe()
            configure()
        }
    }

    func stop() {
        queue.async { [self] in
            wantRunning = false
            tearDown()
            locked { _state = "stopped"; _cardIsInput = false }
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    /// Clips and test patterns: a picture stamped `ptsNs` was handed over at host time `time`. Sound is played against it.
    func notePicture(ptsNs: Int64, at time: Double) {
        let offset = time - Double(ptsNs) / 1_000_000_000
        locked {
            // Pictures come from a timer that's up to a few ms late; only a real change (the clip looped) counts.
            if _clipOffset.map({ abs($0 - offset) > 0.02 || offset < $0 }) ?? true { _clipOffset = offset }
        }
    }

    /// Clip and test-pattern sound (interleaved stereo), stamped on the same clock as the pictures.
    func enqueue(samples: UnsafePointer<Float>, frameCount: Int, sampleRate: Double, ptsNs: Int64) {
        guard enabled, !usesCard, abs(sampleRate - Self.sampleRate) < 1, let offset = locked({ _clipOffset }) else { return }
        line.push(samples, frames: frameCount, dueAt: Double(ptsNs) / 1_000_000_000 + offset)
    }

    // MARK: Session

    private func configure() {
        guard wantRunning else { return }
        tearDown()
        let session = AVAudioSession.sharedInstance()
        let readCard = usesCard && AVAudioApplication.shared.recordPermission == .granted
        do {
            if readCard {
                try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            } else {
                try session.setCategory(.playback, mode: .default)
            }
            try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
            try? session.setPreferredSampleRate(Self.sampleRate)
            try? session.setPreferredIOBufferDuration(0.005)
            try session.setActive(true)
        } catch {
            log("Audio", "Audio session failed: \(error.localizedDescription)")
            locked { _state = "session failed" }
            retry(after: 2)
            return
        }

        var channels = 2
        if readCard {
            if let usb = session.availableInputs?.first(where: { $0.portType == .usbAudio }) {
                do { try session.setPreferredInput(usb) } catch { log("Audio", "Choosing \(usb.portName) failed: \(error.localizedDescription)") }
                try? session.setPreferredInputNumberOfChannels(min(2, max(1, session.maximumInputNumberOfChannels)))
            }
            channels = max(1, session.inputNumberOfChannels)
        }
        let cardIsInput = readCard && Self.cardIsCurrentInput(session)
        locked {
            _cardIsInput = cardIsInput
            _inputChannels = min(2, channels)
            _inputLatency = session.inputLatency
            _state = !usesCard ? "playing a clip" : cardIsInput ? "playing the card" : "no sound from the card"
        }
        startUnit(input: cardIsInput, channels: min(2, channels))
        logRoute(session, cardIsInput: cardIsInput)
    }

    private static func cardIsCurrentInput(_ session: AVAudioSession) -> Bool {
        session.currentRoute.inputs.first?.portType == .usbAudio
    }

    private func logRoute(_ session: AVAudioSession, cardIsInput: Bool) {
        let ins = session.currentRoute.inputs.map { "\($0.portName) (\($0.portType.rawValue), \($0.channels?.count ?? 0) ch)" }
        let outs = session.currentRoute.outputs.map { "\($0.portName) (\($0.portType.rawValue))" }
        log("Audio", "Route: \(ins.isEmpty ? "no input" : ins.joined(separator: ", ")) → \(outs.joined(separator: ", ")); "
            + "available inputs: \((session.availableInputs ?? []).map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", "))")
        log("Audio", String(format: "%.0f Hz, IO buffer %.1f ms, input %d ch, latency in %.1f / out %.1f ms, card sound %@",
                            session.sampleRate, session.ioBufferDuration * 1000, session.inputNumberOfChannels,
                            session.inputLatency * 1000, session.outputLatency * 1000, cardIsInput ? "on" : "off"))
    }

    private func observe() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default
        observers = [
            nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil) { [weak self] n in
                let raw = n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
                self?.routeChanged(AVAudioSession.RouteChangeReason(rawValue: raw) ?? .unknown)
            },
            nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [weak self] n in
                let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ?? 0
                let ended = AVAudioSession.InterruptionType(rawValue: raw) == .ended
                log("Audio", ended ? "Interruption ended" : "Interrupted")
                if ended { self?.retry(after: 0.1) }
            },
            nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [weak self] _ in
                log("Audio", "Media services were reset")
                self?.retry(after: 0.5)
            },
        ]
    }

    private func routeChanged(_ reason: AVAudioSession.RouteChangeReason) {
        guard usesCard else { return }
        // Silence straight away if the input is no longer the card; set things up again once the route settles.
        let isCard = Self.cardIsCurrentInput(AVAudioSession.sharedInstance())
        let was = locked { let w = _cardIsInput; _cardIsInput = w && isCard; return w }
        switch reason {
        case .newDeviceAvailable, .oldDeviceUnavailable:
            retry(after: 0.3)
        default:
            // Setting the session up changes the route too; by the time this runs, it may already be right.
            guard was != isCard else { return }
            queue.async { [self] in
                if wantRunning, locked({ _cardIsInput }) != Self.cardIsCurrentInput(AVAudioSession.sharedInstance()) { retry(after: 0.3) }
            }
        }
    }

    private func retry(after seconds: Double) {
        queue.async { [self] in
            guard wantRunning, !restartScheduled else { return }
            restartScheduled = true
            queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
                self?.restartScheduled = false
                self?.configure()
            }
        }
    }

    // MARK: Audio unit

    private func tearDown() {
        if let unit {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        unit = nil
        line.reset()
    }

    private func startUnit(input: Bool, channels: Int) {
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_RemoteIO,
                                             componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var made: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &desc), AudioComponentInstanceNew(component, &made) == noErr, let u = made else {
            log("Audio", "RemoteIO isn't available")
            return
        }
        func set<T>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ bus: AudioUnitElement, _ value: T, _ what: String) -> Bool {
            var v = value
            let status = AudioUnitSetProperty(u, property, scope, bus, &v, UInt32(MemoryLayout<T>.size))
            if status != noErr { log("Audio", "Setting \(what) failed: \(status)") }
            return status == noErr
        }
        func format(_ channels: Int) -> AudioStreamBasicDescription {
            let bytes = UInt32(channels * MemoryLayout<Float>.size)
            return AudioStreamBasicDescription(mSampleRate: Self.sampleRate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: bytes,
                                               mFramesPerPacket: 1, mBytesPerFrame: bytes, mChannelsPerFrame: UInt32(channels),
                                               mBitsPerChannel: 32, mReserved: 0)
        }
        var ok = set(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, UInt32(Self.maxFrames), "slice size")
        if input {
            ok = set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1), "input") && ok
            ok = set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, format(channels), "input format") && ok
        }
        ok = set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, format(2), "output format") && ok
        let callback = AURenderCallbackStruct(inputProc: renderAudio, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        ok = set(kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, callback, "callback") && ok
        setDelayMs(delayMs)
        let status = ok ? AudioUnitInitialize(u) : -1
        guard status == noErr else {
            log("Audio", "RemoteIO setup failed (\(status))")
            AudioComponentInstanceDispose(u)
            retry(after: 2)
            return
        }
        unit = u
        let started = AudioOutputUnitStart(u)
        if started != noErr {
            log("Audio", "RemoteIO start failed (\(started))")
            retry(after: 2)
        }
    }

    fileprivate func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>,
                            _ frames: UInt32, _ io: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
        guard let io, let data = UnsafeMutableAudioBufferListPointer(io).first?.mData else { return noErr }
        let out = data.assumingMemoryBound(to: Float.self)
        let n = Int(frames)
        let (isCard, channels, gain, inputLatency) = locked {
            (_cardIsInput, _inputChannels, _enabled && !_muted ? _volume : 0, _inputLatency)
        }
        if usesCard {
            guard isCard, let unit, n <= Self.maxFrames else {
                out.update(repeating: 0, count: n * 2)
                flags.pointee.insert(.unitRenderAction_OutputIsSilence)
                return noErr
            }
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: UInt32(channels),
                                                                               mDataByteSize: UInt32(n * channels * MemoryLayout<Float>.size),
                                                                               mData: inputScratch))
            var inputFlags = AudioUnitRenderActionFlags()
            let status = AudioUnitRender(unit, &inputFlags, time, 1, frames, &list)
            if status == noErr {
                if channels == 1 {
                    for i in stride(from: n - 1, through: 0, by: -1) {
                        let s = inputScratch[i]
                        inputScratch[i * 2] = s
                        inputScratch[i * 2 + 1] = s
                    }
                }
                var peak: Float = 0
                for i in stride(from: 0, to: n * 2, by: 7) { peak = max(peak, abs(inputScratch[i])) }
                locked { _peak = max(_peak, peak) }
                line.push(inputScratch, frames: n)
                if let onCardPCM {
                    let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                    onCardPCM(inputScratch, n, now - Double(n) / Self.sampleRate - inputLatency)
                }
            } else {
                inputScratch.update(repeating: 0, count: n * 2)
                line.push(inputScratch, frames: n)
                locked { _inputErrors += 1 }
            }
        }
        line.pull(into: out, frames: n, gain: gain, now: usesCard ? 0 : CACurrentMediaTime())
        return noErr
    }
}

private func renderAudio(_ refCon: UnsafeMutableRawPointer, _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                         _ time: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32,
                         _ io: UnsafeMutablePointer<AudioBufferList>?) -> OSStatus {
    Unmanaged<CaptureAudioEngine>.fromOpaque(refCon).takeUnretainedValue().render(flags, time, frames, io)
}
