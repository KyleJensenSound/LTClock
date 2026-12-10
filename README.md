[LTClock ReadME.md](https://github.com/user-attachments/files/36167129/LTClock.ReadME.md)
# LTC Timecode — macOS App (v30)

A native macOS (SwiftUI/AppKit) application that converts the computer's system clock into SMPTE Linear Timecode (LTC) audio, output through a selected audio interface and channel.

## Features

- **Timecode readout** — large monospaced `HH:MM:SS:FF` display (colon separator for non-drop, semicolon for drop-frame), reflecting the actual LTC bits being transmitted.
- **Selectable SMPTE frame rates** — 24, 23.976, 25, 29.97, 30 fps.
- **Drop-frame / non-drop-frame checkbox** — enabled only for 29.97 and 30 fps (the only rates drop-frame applies to); automatically disabled and cleared for other rates.
- **Audio meter** — live peak meter reading the post-fader signal actually being sent to the output device.
- **Audio output device selection** — enumerates real CoreAudio output devices.
- **LTC output channel selection** — choose which physical channel on the selected device carries LTC; all other channels on that device are explicitly zeroed.
- **Volume slider** — ranges from -∞ to 0 dBFS (unity gain at maximum). The LTC signal itself is generated at full scale (0 dBFS, no attenuation ceiling); the slider is the only gain stage applied after that.
- **Centered app title** in the top bar, with an overlaid minimize button that doesn't affect centering.
- **Minimize-to-top-bar button** — miniaturizes the window to the Dock while LTC keeps running and remains controllable from the menu-bar item.
- **Menu-bar (status item) control** — dropdown menu with Open, Start/Stop LTC, frame rate selection (checkmark shows the active rate), and Quit. Shares the same underlying engine/state as the main window, so both stay in sync.
- **Footer** — displays the app version and build number (read live from the bundle's `CFBundleShortVersionString` / `CFBundleVersion`) together with "Copyright (c) 2026 Kyle Jensen Sound Design. All Rights Reserved."

## Timecode Generation Design

### SMPTE 12M bit layout
The 80-bit LTC frame is built to the exact SMPTE 12M / EBU bit layout, alternating 8-bit value groups and user-bits groups across the full frame:

| Field | Bits |
|---|---|
| Frame units | 0–3 |
| Frame tens | 8–9 |
| Drop Frame flag | 10 |
| Color Frame flag | 11 |
| Seconds units | 16–19 |
| Seconds tens | 24–26 |
| Minutes units | 32–35 |
| Minutes tens | 40–42 |
| Hours units | 48–51 |
| Hours tens | 56–57 |
| Sync word | 64–79 |

Getting this interleaving exactly right (rather than packing value nibbles back-to-back) was essential — a misplaced field reads as corrupted or zeroed data to a real decoder even though it looks structurally plausible.

### Wall-clock seed + frame-by-frame advance
Timecode is **seeded once** from the system wall clock as H:M:S:F, then advanced one frame at a time with normal carries into seconds/minutes/hours. Drop-frame numbering (skipping frame numbers 00 and 01) is applied only exactly at a minute rollover, matching standard drop-frame behavior.

This replaced an earlier design that derived a single raw frame count using the nominal rate (e.g. 30) but advanced it using the real rate (e.g. 29.97) — a units mismatch that caused drop-frame timecode to drift out of sync with the wall clock by a growing offset over the course of a session. The seed-and-advance approach has no separate raw count and reverse formula to disagree with each other, so this class of error cannot recur.

### Bit-cell timing
Biphase-mark encoding uses a phase accumulator that carries its fractional remainder forward across bit-cell boundaries (rather than resetting to an exact zero), so timing stays accurate at frame rates with a non-integer number of samples per bit (e.g. 29.97, 23.976). An explicit flag marks the start of each new bit cell so the required polarity transition fires reliably regardless of floating-point rounding.

## Audio Engine Design

- A fresh `AVAudioEngine` instance is created on every Start and fully discarded on Stop, preventing internal graph bookkeeping from drifting out of sync across repeated device switches.
- The output device is set on the AUHAL unit **before** `engine.prepare()` is called, avoiding conflicts between manual CoreAudio property changes and the engine's own initialization of that unit.
- The real sample rate used for encoding and output format is read back from `engine.outputNode.outputFormat(forBus: 0)` after preparing (and re-checked after starting) — this is the engine's own ground truth, avoiding mismatches between an assumed/nominal device rate and what is actually rendered.
- Output format uses an explicit discrete, in-order channel layout, supporting devices with more than 2 channels (required for arbitrary channel selection, up to 128 channels).
- The render callback performs no heap allocation, no GCD dispatch, and no ARC-triggering captures of `self` — it writes to a lock-protected plain state struct read by a separate 20Hz UI timer, keeping the real-time audio thread free of work that could cause CoreAudio to miss its render deadline.
- `engine.reset()` is not called on Stop, since it can conflict with the manual AudioUnit lifecycle calls used for device switching and has caused deadlocks (hangs) in earlier testing.

## Architecture

- `AudioOutputManager` — owns the engine, encoder, device/channel/format state, gain, and meter.
- `LTCBitstreamEncoder` — builds and encodes the 80-bit SMPTE frame into a biphase-mark audio signal.
- `AppDelegate` — owns a single shared `AudioOutputManager` instance (via `NSApplicationDelegateAdaptor`) and the `StatusBarController`, so the menu bar and the main window control the same engine/state.
- `StatusBarController` — the `NSStatusItem` menu-bar controller.
- `ContentView` — the main SwiftUI window: timecode readout, format/drop-frame controls, device/channel pickers, meter, volume slider, minimize button, and footer.

## Requirements

- macOS (Xcode project; uses AppKit/`NSStatusItem`, CoreAudio, and AVFoundation — not iOS-compatible).
- Xcode with a recent macOS SDK.

## Scope

This application generates LTC audio output from the system clock. It does not decode or read incoming LTC.
