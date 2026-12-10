import SwiftUI

struct ContentView: View {
    @EnvironmentObject var manager: AudioOutputManager

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }
    private var appBuild: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {

                // Title bar: centered app name with a minimize button overlaid so the
                // button's width never throws off the centering.
                ZStack {
                    Text("LTC Timecode")
                        .font(.title2)
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity, alignment: .center)

                    HStack {
                        Spacer()
                        Button(action: minimizeToTitleBar) {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.plain)
                        .help("Minimize to menu bar / Dock")
                    }
                }
                .padding(.top, 8)
                .padding(.horizontal)

                // Timecode readout
                Text(manager.timecodeReadout)
                    .font(.system(size: 48, weight: .bold, design: .monospaced))
                    .padding(.vertical, 4)

                // Format + drop-frame
                GroupBox("Timecode Format") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Frame Rate", selection: $manager.format) {
                            ForEach(SMPTEFormat.allCases) { fmt in
                                Text(fmt.rawValue).tag(fmt)
                            }
                        }
                        .pickerStyle(.menu)

                        Toggle("Drop Frame", isOn: $manager.dropFrame)
                            .disabled(!manager.format.supportsDropFrame)
                    }
                    .padding(8)
                }

                // Device / channel routing
                GroupBox("Audio Output") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Device", selection: $manager.selectedDevice) {
                            ForEach(manager.availableDevices) { device in
                                Text(device.name).tag(Optional(device))
                            }
                        }
                        .pickerStyle(.menu)

                        Stepper(value: $manager.selectedChannel, in: 1...max(1, manager.selectedDevice?.outputChannelCount ?? 1)) {
                            Text("LTC Output Channel: \(manager.selectedChannel)")
                        }

                        Divider()

                        VStack(alignment: .leading, spacing: 4) {
                            Text(manager.volumeDB <= -60 ? "Volume: \u{2212}\u{221E} dB" : String(format: "Volume: %.1f dB", manager.volumeDB))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Slider(value: $manager.volumeDB, in: -60...0)
                        }

                        Divider()

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Output Level")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            MeterView(level: manager.meterLevel)
                                .frame(height: 14)
                        }
                    }
                    .padding(8)
                }

                // Start / Stop
                Button(action: toggleLTC) {
                    Text(manager.isRunning ? "Stop LTC" : "Start LTC")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .padding(.horizontal)

                Text(manager.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                // Footer
                VStack(spacing: 2) {
                    Divider()
                    Text("Copyright (c) 2026 Kyle Jensen Sound Design. All Rights Reserved")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text("Version \(appVersion) (\(appBuild))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 8)
                .padding(.bottom, 12)
            }
            .padding(.horizontal)
        }
        .frame(minWidth: 420, idealWidth: 460, minHeight: 460, idealHeight: 620)
        .onChange(of: manager.format) {
            if !manager.format.supportsDropFrame { manager.dropFrame = false }
            manager.updateLiveFormat()
        }
        .onChange(of: manager.dropFrame) { manager.updateLiveFormat() }
    }

    private func toggleLTC() {
        if manager.isRunning {
            manager.stop()
        } else {
            manager.start()
        }
    }

    private func minimizeToTitleBar() {
        if let window = NSApplication.shared.windows.first(where: { $0.isVisible || $0.isMiniaturized }) {
            window.miniaturize(nil)
        }
    }
}

/// Simple horizontal peak meter.
struct MeterView: View {
    let level: Float // 0...1

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.gray.opacity(0.25))
                RoundedRectangle(cornerRadius: 3)
                    .fill(meterColor)
                    .frame(width: geo.size.width * CGFloat(min(level, 1.0)))
            }
        }
    }

    private var meterColor: Color {
        if level > 0.95 { return .red }
        if level > 0.8 { return .yellow }
        return .green
    }
}

#Preview {
    ContentView()
        .environmentObject(AudioOutputManager())
}
