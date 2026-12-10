import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import Combine
import os

/// Realtime-safe shared state between the CoreAudio render thread and the main thread.
///
/// IMPORTANT: the audio render callback must never touch GCD (DispatchQueue.async), ARC-heavy
/// optional/weak self capture, or any other non-realtime-safe API. Both of those were previously
/// done on EVERY single render callback (DispatchQueue.main.async to push UI state, plus a
/// [weak self] retain/release promotion to read dropFrame/gain). CoreAudio's render thread has a
/// hard deadline per buffer; GCD dispatch and ARC traffic can both be deprioritized by the OS
/// scheduler at exactly the wrong moment, and missing the deadline makes CoreAudio insert a
/// glitch/dropout in the actual output signal. For LTC, a receiver doesn't see "a glitch" -- it
/// sees a corrupted or missing bit-cell transition, which reads as a dropped or duplicated frame.
/// That matches "doesn't reliably count up" even though the frame-counting math itself is sound.
///
/// Fix: the render thread only ever does a cheap, lock-protected write of plain values here; a
/// Timer on the main thread polls this at a modest fixed rate for the UI. No GCD, no ARC, no
/// allocation on the audio thread.
final class LTCRenderState {
    private var lock = os_unfair_lock()

    // Written by the main thread (UI), read by the render thread.
    var dropFrame: Bool = true
    var gain: Float = 1.0

    // Written by the render thread, read by the main thread's polling Timer.
    private var meterLevel: Float = 0
    private var timecodeText: String = "00:00:00:00"

    func setUIReadback(meter: Float, text: String) {
        os_unfair_lock_lock(&lock)
        meterLevel = meter
        timecodeText = text
        os_unfair_lock_unlock(&lock)
    }

    func readUIReadback() -> (meter: Float, text: String) {
        os_unfair_lock_lock(&lock)
        let m = meterLevel
        let t = timecodeText
        os_unfair_lock_unlock(&lock)
        return (m, t)
    }
}

final class AudioOutputManager: ObservableObject {

    // MARK: Published UI state
    @Published var availableDevices: [AudioOutputDevice] = []
    @Published var selectedDevice: AudioOutputDevice?
    @Published var selectedChannel: Int = 1           // 1-based channel number
    @Published var format: SMPTEFormat = .fps2997
    @Published var dropFrame: Bool = true {
        didSet { renderState.dropFrame = dropFrame }
    }
    @Published var isRunning: Bool = false
    @Published var statusMessage: String = "Stopped"
    @Published var timecodeReadout: String = "00:00:00:00"
    @Published var meterLevel: Float = 0.0            // 0...1, post-fader peak
    @Published var volumeDB: Double = 0.0 {           // 0 dB = unity (max), -60 = treated as -inf/mute
        didSet { renderState.gain = currentGain }
    }

    // MARK: Engine
    // A fresh AVAudioEngine is created on every start() and discarded on stop() (see start()/
    // stop() for why). It's a `var`, not `let`, so the instance can be fully replaced rather
    // than reused.
    private var engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private var encoder: LTCBitstreamEncoder?
    private var sampleRate: Double = 48000.0

    private var meterPeakAccumulator: Float = 0.0
    private var meterSampleCounter: Int = 0

    // Realtime-safe bridge between the render thread and the UI (see LTCRenderState doc comment).
    private let renderState = LTCRenderState()
    private var uiPollTimer: Timer?

    init() {
        refreshDevices()
    }

    func refreshDevices() {
        availableDevices = AudioDeviceManager.listOutputDevices()
        if selectedDevice == nil {
            selectedDevice = availableDevices.first
        }
    }

    /// Linear gain derived from the volume slider. -60 dB (slider floor) is treated as true mute.
    private var currentGain: Float {
        if volumeDB <= -60.0 { return 0.0 }
        return Float(pow(10.0, volumeDB / 20.0))
    }

    func updateLiveFormat() {
        // Must update BOTH the frame-rate and the sample rate together: the encoder's
        // samplesPerBit calculation depends on both, and previously the encoder's format was
        // frozen at init time, so changing the Frame Rate picker while LTC was already running
        // had no effect on the transmitted signal at all -- it kept sending whatever rate was
        // active when start() built the encoder.
        encoder?.updateFormat(format, sampleRate: sampleRate)
    }

    // MARK: Start / Stop

    func start() {
        guard let device = selectedDevice else {
            statusMessage = "No output device selected"
            return
        }

        // Always build a brand-new AVAudioEngine for each run instead of reusing/reinitializing
        // the previous one. Repeatedly flipping the output AudioUnit's device property on a
        // long-lived engine instance -- even through the engine's own stop()/prepare() calls --
        // leaves its internal graph bookkeeping very slightly out of sync after a switch or two,
        // which eventually surfaces as CoreAudio's
        // "inputNode != nullptr || outputNode != nullptr" assertion. Discarding the engine on
        // every stop() and creating a fresh one here means any such drift dies with the old
        // instance instead of accumulating across the app's lifetime.
        engine = AVAudioEngine()

        let channelCount = max(selectedChannel, device.outputChannelCount)

        // Set the output device BEFORE engine.prepare()/start(). Merely accessing
        // engine.outputNode lazily instantiates the underlying AUHAL AudioUnit, but does NOT
        // initialize it -- initialization only happens inside engine.prepare()/start(). Setting
        // the device property here, while the unit is still uninitialized, needs no manual
        // uninitialize/initialize bracket at all, and avoids fighting the engine's own prepare()
        // call for control of the unit's lifecycle. (Doing this *after* prepare() -- as earlier
        // builds did -- meant prepare() had already initialized the unit as part of building the
        // engine's graph, so our raw AudioUnitUninitialize/Initialize calls right afterward
        // desynced AVAudioEngine's internal bookkeeping from the unit's real state before the
        // graph was even fully built. That mismatch is what caused the
        // "inputNode != nullptr || outputNode != nullptr" assertion -- not engine reuse.)
        guard setOutputDevice(device.id, engineIsLive: false) else {
            statusMessage = "Could not set output device: \(device.name)"
            return
        }

        // AVAudioEngine does not fully instantiate the underlying AudioUnit for a node until
        // the engine has been prepared at least once.
        engine.prepare()

        // Ground truth for sample rate is AVAudioEngine's OWN negotiated hardware format for
        // outputNode -- NOT a separately-queried CoreAudio device property. Querying
        // kAudioDevicePropertyNominalSampleRate directly was the previous approach, but that
        // property can be scope/element-ambiguous on multi-rate or aggregate devices, and more
        // importantly it tells you nothing about what AVAudioEngine itself will actually render
        // at once it finishes its own format negotiation on this node. Any gap between "what we
        // assumed" and "what the engine actually does" shows up downstream as every bit cell
        // being stretched/compressed by a fixed ratio -- which a receiver reports as a flatly
        // wrong fps, on every rate and every device, exactly as observed. Asking the engine
        // after prepare() removes that whole class of mismatch at the source.
        let engineReportedRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        sampleRate = engineReportedRate > 0 ? engineReportedRate : AudioDeviceManager.nominalSampleRate(for: device.id)

        let layoutTag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channelCount)
        guard let channelLayout = AVAudioChannelLayout(layoutTag: layoutTag) else {
            statusMessage = "Could not build channel layout (\(channelCount) ch)"
            return
        }
        let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                          sampleRate: sampleRate,
                                          interleaved: false,
                                          channelLayout: channelLayout)

        let targetChannelIndex = max(0, selectedChannel - 1)
        let enc = LTCBitstreamEncoder(format: format, sampleRate: sampleRate)
        encoder = enc

        // Prime the realtime-safe state with current values before the render thread starts
        // reading it, and start a modest-rate main-thread poll to drive the UI meter/readout
        // instead of the render thread dispatching to the UI itself.
        renderState.dropFrame = dropFrame
        renderState.gain = currentGain
        uiPollTimer?.invalidate()
        uiPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            let (meter, text) = self.renderState.readUIReadback()
            self.meterLevel = meter
            self.timecodeReadout = text
        }

        // Captures `enc` and `renderState` directly -- deliberately NOT `self`. The render
        // callback runs on CoreAudio's realtime thread and must never touch GCD or do ARC-heavy
        // optional/weak-self promotion (see LTCRenderState doc comment for why that previously
        // caused intermittent LTC signal corruption read by receivers as unreliable counting).
        let state = renderState
        let node = AVAudioSourceNode(format: outputFormat) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let gain = state.gain

            // Silence every channel first, then write LTC only into the selected channel.
            for buffer in abl {
                if let ptr = buffer.mData?.assumingMemoryBound(to: Float.self) {
                    for i in 0..<Int(frameCount) { ptr[i] = 0 }
                }
            }

            guard targetChannelIndex < abl.count,
                  let targetPtr = abl[targetChannelIndex].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }

            let lastTime = enc.render(into: targetPtr, frameCount: Int(frameCount), dropFrame: state.dropFrame, gain: gain)

            // Peak-detect for the meter from the same post-fader samples actually sent out.
            var peak: Float = 0
            for i in 0..<Int(frameCount) {
                peak = max(peak, abs(targetPtr[i]))
            }
            // Cheap lock-protected write only -- no GCD, no allocation, no self capture.
            state.setUIReadback(meter: peak, text: lastTime.formatted())

            return noErr
        }

        sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.outputNode, fromBus: 0, toBus: 0, format: outputFormat)

        do {
            try engine.start()
        } catch {
            statusMessage = "Engine start failed: \(error.localizedDescription)"
            return
        }

        // CoreAudio can occasionally resettle to a different device during the start
        // sequence; verify and re-apply if it drifted.
        if currentOutputDeviceID() != device.id {
            _ = setOutputDevice(device.id, engineIsLive: true)
        }

        // Re-check the engine's actual rendering sample rate now that it is genuinely running.
        // Some devices/drivers only finalize their real operating rate once the HAL is actively
        // pulling audio (as opposed to merely prepared), so this is the final, authoritative
        // confirmation. If it moved, rebuild the encoder's bit timing to match -- this is the
        // correction that actually matters, since it catches drift that pre-start queries (both
        // the old CoreAudio property call AND the post-prepare() check above) cannot see.
        let liveRate = engine.outputNode.outputFormat(forBus: 0).sampleRate
        if liveRate > 0, liveRate != sampleRate {
            sampleRate = liveRate
            encoder?.updateFormat(format, sampleRate: sampleRate)
        }

        isRunning = true
        statusMessage = "Running: \(format.rawValue) -> \(device.name), ch \(selectedChannel)"
    }

    func stop() {
        guard isRunning || engine.isRunning else { return }
        uiPollTimer?.invalidate()
        uiPollTimer = nil
        engine.stop()
        if let node = sourceNode {
            engine.disconnectNodeOutput(node)
            engine.detach(node)
        }
        sourceNode = nil
        encoder = nil
        // The engine instance itself is discarded here (replaced with a fresh, never-started
        // AVAudioEngine) rather than reused or reset(). This sidesteps two separate issues
        // found in earlier builds:
        //  - engine.reset() on a unit whose AudioUnit lifecycle was manipulated directly via
        //    AudioUnitUninitialize/Initialize can block waiting on a HAL-thread acknowledgment
        //    that never arrives (a hang requiring force-quit).
        //  - Reusing one long-lived engine across repeated device switches lets its internal
        //    graph bookkeeping drift out of sync, eventually surfacing as CoreAudio's
        //    "inputNode != nullptr || outputNode != nullptr" assertion.
        // start() always builds the whole graph (engine, format, node, device routing) from
        // scratch, so nothing is lost by discarding the engine here.
        engine = AVAudioEngine()
        isRunning = false
        meterLevel = 0
        statusMessage = "Stopped"
    }

    // MARK: Device plumbing

    /// Sets the AUHAL output unit's current device.
    ///
    /// - `engineIsLive == false` (the normal path, called pre-prepare()/start()): the unit is
    ///   still uninitialized at this point, so the property can be set directly with no
    ///   uninitialize/initialize bracket. This is the important case -- bracketing here was the
    ///   actual root cause of the "inputNode != nullptr || outputNode != nullptr" assertion,
    ///   because it fought engine.prepare()'s own initialization of the same unit immediately
    ///   afterward and desynced the engine's internal graph bookkeeping.
    /// - `engineIsLive == true` (only used for the post-start drift-correction check): the
    ///   engine is genuinely running, so CoreAudio requires the unit to be uninitialized before
    ///   this property can change (otherwise: "!IsRunning()"). The bracket is required here, and
    ///   is only safe because `engine` is a fresh, never-reused-across-switches instance that is
    ///   fully discarded on the next stop().
    @discardableResult
    private func setOutputDevice(_ deviceID: AudioDeviceID, engineIsLive: Bool) -> Bool {
        guard let audioUnit = engine.outputNode.audioUnit else {
            return false
        }

        if engineIsLive {
            AudioUnitUninitialize(audioUnit)
        }

        var devID = deviceID
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &devID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )

        if engineIsLive {
            AudioUnitInitialize(audioUnit)
        }

        if status != noErr {
            statusMessage = "setOutputDevice failed: OSStatus \(status)"
            return false
        }
        return true
    }

    private func currentOutputDeviceID() -> AudioDeviceID? {
        guard let audioUnit = engine.outputNode.audioUnit else { return nil }
        var devID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioUnitGetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &devID,
            &size
        )
        return status == noErr ? devID : nil
    }
}
