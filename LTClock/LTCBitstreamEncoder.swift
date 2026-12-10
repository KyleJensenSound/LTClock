import Foundation

/// Supported SMPTE frame rates.
enum SMPTEFormat: String, CaseIterable, Identifiable {
    case fps24   = "24 fps"
    case fps2398 = "23.976 fps"
    case fps25   = "25 fps"
    case fps2997 = "29.97 fps"
    case fps30   = "30 fps"

    var id: String { rawValue }

    /// Nominal frames-per-second used for all frame-count math.
    var framesPerSecond: Double {
        switch self {
        case .fps24:   return 24.0
        case .fps2398: return 24000.0 / 1001.0
        case .fps25:   return 25.0
        case .fps2997: return 30000.0 / 1001.0
        case .fps30:   return 30.0
        }
    }

    /// Nominal integer frame count used for BCD field wraparound (25 -> 25, 29.97 -> 30, etc.)
    var nominalFrameCount: Int {
        switch self {
        case .fps24, .fps2398: return 24
        case .fps25:           return 25
        case .fps2997, .fps30: return 30
        }
    }

    /// Only 29.97 and 30 fps support drop-frame timecode.
    var supportsDropFrame: Bool {
        switch self {
        case .fps2997, .fps30: return true
        default: return false
        }
    }
}

/// A single SMPTE timecode value (H:M:S:F).
struct SMPTETime {
    var hours: Int
    var minutes: Int
    var seconds: Int
    var frames: Int
    var dropFrame: Bool

    /// Formatted HH:MM:SS:FF (or HH:MM:SS;FF for drop-frame).
    func formatted() -> String {
        let frameSep = dropFrame ? ";" : ":"
        return String(format: "%02d:%02d:%02d%@%02d", hours, minutes, seconds, frameSep, frames)
    }
}

/// Derives SMPTE timecode from wall-clock time and builds/encodes the 80-bit LTC frame.
final class LTCBitstreamEncoder {

    // MARK: Full-scale output. (No headroom limit -- max amplitude is 0 dBFS.)
    private static let targetPeakAmplitude: Float = 1.0

    private var format: SMPTEFormat
    private var sampleRate: Double

    // Biphase-mark bit-cell timing accumulator (fractional-sample-accurate).
    private var samplesPerBit: Double
    private var samplesIntoBit: Double = 0
    private var currentPolarity: Float = 1.0
    private var atBitStart: Bool = true
    private var currentFrameBits: [Bool] = []
    private var bitIndexInFrame: Int = 0
    private var needsNewFrame: Bool = true
    private var lastKnownTime = SMPTETime(hours: 0, minutes: 0, seconds: 0, frames: 0, dropFrame: false)

    // MARK: Frame counting.
    // IMPORTANT: the emitted timecode value must be driven by an internal, monotonically
    // incrementing frame counter -- NOT re-sampled from Date() every frame. Audio render
    // callbacks are not perfectly periodic (buffer-size variation, scheduling jitter), so
    // independently re-polling the wall clock at each frame boundary can yield the same
    // value twice in a row (receiver sees a frozen/repeated frame) or skip one (receiver
    // sees a jump) -- exactly an unreliable count. LTC must be phase-locked to the audio
    // sample clock that's actually driving its real-world rate; the wall clock is only used
    // once, to anchor the starting value.
    private var hasAnchored = false
    private var hours: Int = 0
    private var minutes: Int = 0
    private var seconds: Int = 0
    private var frames: Int = 0

    init(format: SMPTEFormat, sampleRate: Double) {
        self.format = format
        self.sampleRate = sampleRate
        // 80 bits per frame, biphase-mark = 2 "half-bit" transitions possible per bit,
        // but timing is driven per full bit cell.
        self.samplesPerBit = sampleRate / (format.framesPerSecond * 80.0)
        self.currentFrameBits = LTCBitstreamEncoder.buildFrame(
            time: SMPTETime(hours: 0, minutes: 0, seconds: 0, frames: 0, dropFrame: false)
        )
    }

    func updateSampleRate(_ newRate: Double) {
        sampleRate = newRate
        samplesPerBit = sampleRate / (format.framesPerSecond * 80.0)
    }

    /// Live-updates BOTH the frame rate and sample rate together, and realigns the bit-cell
    /// accumulator onto a new frame boundary. Previously `format` was immutable, so switching
    /// the frame-rate selection while LTC was already running had no effect on the signal --
    /// this is required for frame-rate changes to actually propagate without a full stop/start.
    func updateFormat(_ newFormat: SMPTEFormat, sampleRate newRate: Double) {
        format = newFormat
        sampleRate = newRate
        samplesPerBit = sampleRate / (format.framesPerSecond * 80.0)
        // Force a clean restart at the next frame boundary rather than resuming mid-frame
        // with stale bit timing from the old rate.
        samplesIntoBit = 0
        atBitStart = true
        bitIndexInFrame = 0
        needsNewFrame = true
        // A frame-rate change redefines the whole numbering scheme -- resync to wall clock
        // once at the new rate, then resume free-running from there.
        hasAnchored = false
    }

    /// Reads the current wall-clock instant directly into H:M:S:F counters. Used ONCE to seed
    /// the generator; every subsequent frame advances these counters incrementally (see
    /// `advanceOneFrame`), exactly how real hardware LTC generators work. This avoids a subtle
    /// units bug from an earlier "single raw integer + formula" design: the anchor was seeded
    /// using the NOMINAL rate (e.g. 30 for 29.97) while the per-frame counter advanced at the
    /// REAL rate (29.97), paced by actual audio samples. Non-drop happened to mostly cancel
    /// that mismatch out, but the drop-frame skip formula assumes a pure actual-rate count
    /// since midnight -- feeding it the hybrid value double-applied a catch-up correction,
    /// producing a growing-with-time-of-day offset (around a minute+ in the late afternoon).
    /// Seeding H:M:S:F directly from wall clock, then incrementing frame-by-frame with normal
    /// carries (and the drop-frame skip only exactly at a minute rollover), has no separate
    /// "raw count" and "formula" that can disagree with each other.
    private static func seedFromWallClock(format: SMPTEFormat) -> (h: Int, m: Int, s: Int, f: Int) {
        let now = Date()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current
        let comps = cal.dateComponents([.hour, .minute, .second, .nanosecond], from: now)
        let h = comps.hour ?? 0
        let m = comps.minute ?? 0
        let s = comps.second ?? 0
        let ns = comps.nanosecond ?? 0

        let fps = format.framesPerSecond
        let nominal = format.nominalFrameCount
        let frameOfSecond = min(nominal - 1, Int(Double(ns) / 1_000_000_000.0 * fps))
        return (h, m, s, frameOfSecond)
    }

    /// Advances the H:M:S:F counters by exactly one transmitted frame, applying normal carry
    /// rules and -- only at the instant a new minute begins -- the standard drop-frame skip
    /// (jump frame number 00 straight to 02, except on minutes divisible by 10). This is pure
    /// local arithmetic driven by the audio-sample-paced frame clock; it never re-reads the
    /// system clock, so it can't drift out of sync with itself the way a from-scratch formula
    /// re-derivation could.
    private func advanceOneFrame(dropFrame: Bool) {
        let nominal = format.nominalFrameCount
        let useDrop = dropFrame && format.supportsDropFrame

        frames += 1
        if frames >= nominal {
            frames = 0
            seconds += 1
            if seconds >= 60 {
                seconds = 0
                minutes += 1
                if minutes >= 60 {
                    minutes = 0
                    hours = (hours + 1) % 24
                }
                // Drop-frame: skip frame numbers 00 and 01 at the start of every minute
                // except every 10th minute, to keep the displayed count locked to real time.
                if useDrop && (minutes % 10 != 0) {
                    frames = 2
                }
            }
        }
    }

    /// Builds the 80-bit SMPTE LTC frame (MSB-first per nibble, LSB-first bit order on wire per spec).
    static func buildFrame(time: SMPTETime) -> [Bool] {
        var bits = [Bool](repeating: false, count: 80)

        func setBCD(_ value: Int, startBit: Int, bitCount: Int) {
            for i in 0..<bitCount {
                bits[startBit + i] = ((value >> i) & 0x1) == 1
            }
        }

        let frameUnits = time.frames % 10
        let frameTens  = time.frames / 10
        let secUnits   = time.seconds % 10
        let secTens    = time.seconds / 10
        let minUnits   = time.minutes % 10
        let minTens    = time.minutes / 10
        let hourUnits  = time.hours % 10
        let hourTens   = time.hours / 10

        // Canonical SMPTE 12M / EBU 80-bit LTC layout (matches libltc and every real-world
        // decoder). The frame alternates an 8-bit "value group" and an 8-bit "user bits group"
        // throughout -- value groups are NOT all contiguous with each other. Two prior versions
        // of this function got this wrong in two different ways: bits 0-11 (frame units/tens,
        // DF/CF flags) happened to be correct, but everything from seconds onward was packed
        // into the wrong byte groups, so a correct decoder found real data sitting in what it
        // expects to be zeroed user-bits fields, and zeros where it expects seconds/minutes/
        // hours -- producing a garbled or outright wrong decoded time on every single frame.
        setBCD(frameUnits, startBit: 0,  bitCount: 4)   // bits 0-3
        // bits 4-7: User bits field 1 (left zero)
        setBCD(frameTens,  startBit: 8,  bitCount: 2)   // bits 8-9
        bits[10] = time.dropFrame                       // Drop Frame flag
        bits[11] = false                                // Color Frame flag (unused)
        // bits 12-15: User bits field 2 (left zero)
        setBCD(secUnits, startBit: 16, bitCount: 4)      // bits 16-19
        // bits 20-23: User bits field 3 (left zero)
        setBCD(secTens,  startBit: 24, bitCount: 3)      // bits 24-26
        bits[27] = false                                 // Biphase Mark Phase Correction bit (unused)
        // bits 28-31: User bits field 4 (left zero)
        setBCD(minUnits, startBit: 32, bitCount: 4)      // bits 32-35
        // bits 36-39: User bits field 5 (left zero)
        setBCD(minTens,  startBit: 40, bitCount: 3)      // bits 40-42
        bits[43] = false                                 // Binary Group Flag 0
        // bits 44-47: User bits field 6 (left zero)
        setBCD(hourUnits, startBit: 48, bitCount: 4)     // bits 48-51
        // bits 52-55: User bits field 7 (left zero)
        setBCD(hourTens,  startBit: 56, bitCount: 2)     // bits 56-57
        bits[58] = false                                 // Binary Group Flag 1
        bits[59] = false                                 // Binary Group Flag 2
        // bits 60-63: User bits field 8 (left zero)

        // Sync word, bits 64-79: 0011 1111 1111 1101
        let syncWord: [Bool] = [false,false,true,true, true,true,true,true,
                                 true,true,true,true, true,true,false,true]
        for i in 0..<16 {
            bits[64 + i] = syncWord[i]
        }

        return bits
    }

    /// Renders `frameCount` samples of LTC audio (mono, -1...+1) into `buffer`, applying `gain`.
    /// Returns the most recently transmitted SMPTE time (for UI readout).
    @discardableResult
    func render(into buffer: UnsafeMutablePointer<Float>, frameCount: Int, dropFrame: Bool, gain: Float) -> SMPTETime {
        for i in 0..<frameCount {
            if needsNewFrame {
                // Seed H:M:S:F from the wall clock exactly once; every subsequent frame
                // advances the counters by exactly one frame tick, so the emitted count can
                // never repeat or skip regardless of audio callback timing/jitter. Advancing
                // is purely sample-clock-driven local arithmetic, which is what LTC must
                // actually be locked to -- and what keeps drop-frame numbering self-consistent
                // (see `advanceOneFrame`/`seedFromWallClock` for why a single incrementing
                // integer run through a from-scratch formula caused DF to drift ahead).
                if !hasAnchored {
                    let seed = LTCBitstreamEncoder.seedFromWallClock(format: format)
                    hours = seed.h
                    minutes = seed.m
                    seconds = seed.s
                    frames = seed.f
                    hasAnchored = true
                } else {
                    advanceOneFrame(dropFrame: dropFrame)
                }
                let useDrop = dropFrame && format.supportsDropFrame
                lastKnownTime = SMPTETime(hours: hours, minutes: minutes, seconds: seconds, frames: frames, dropFrame: useDrop)
                currentFrameBits = LTCBitstreamEncoder.buildFrame(time: lastKnownTime)
                needsNewFrame = false
            }

            let bitValue = currentFrameBits[bitIndexInFrame]

            // Biphase-mark coding: there is ALWAYS a transition at the start of every bit cell.
            // A "1" bit has an additional transition at the half-cell point; a "0" bit does not.
            if atBitStart {
                currentPolarity = -currentPolarity
                atBitStart = false
            }
            let halfPoint = samplesPerBit / 2.0
            if bitValue && samplesIntoBit >= halfPoint && samplesIntoBit < halfPoint + 1.0 {
                // Fire the mid-cell transition exactly once, as samplesIntoBit crosses the half point.
                currentPolarity = -currentPolarity
            }

            buffer[i] = currentPolarity * LTCBitstreamEncoder.targetPeakAmplitude * gain

            samplesIntoBit += 1.0
            if samplesIntoBit >= samplesPerBit {
                // Carry the fractional remainder forward so timing never drifts, but flag
                // explicitly that a new bit cell has begun (do NOT rely on comparing to 0).
                samplesIntoBit -= samplesPerBit
                atBitStart = true
                bitIndexInFrame += 1
                if bitIndexInFrame >= 80 {
                    bitIndexInFrame = 0
                    needsNewFrame = true
                }
            }
        }

        return lastKnownTime
    }
}
