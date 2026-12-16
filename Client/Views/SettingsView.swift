import SwiftUI

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SettingsKey.screenSharingColor) private var screenSharingColor: ScreenSharingColor = .automatic
    @AppStorage(SettingsKey.quality) private var quality: QualityPreset = .balanced
    @AppStorage(SettingsKey.inputMode) private var inputMode: InputMode = .trackpad
    @AppStorage(SettingsKey.naturalScrolling) private var naturalScrolling = true
    @AppStorage(SettingsKey.trackpadSpeed) private var trackpadSpeed = 1.0
    @AppStorage(SettingsKey.showStats) private var showStats = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Color", selection: $screenSharingColor) {
                        ForEach(ScreenSharingColor.allCases) { choice in
                            Text(choice.title).tag(choice)
                        }
                    }
                } header: {
                    Text("Screen Sharing")
                } footer: {
                    Text("Automatic uses reduced color on Tailscale and cellular to save bandwidth. Resolution stays the same. Choose Full if colors look wrong. Applies on the next connection.")
                }

                Section("Stream") {
                    Picker("Fast mode quality", selection: $quality) {
                        ForEach(QualityPreset.allCases) { q in
                            VStack(alignment: .leading) {
                                Text(q.title)
                                Text(q.detail).font(.caption).foregroundStyle(.secondary)
                            }
                            .tag(q)
                        }
                    }
                    .pickerStyle(.navigationLink)
                    Toggle("Show stats", isOn: $showStats)
                }

                Section("Input") {
                    Picker("Default mode", selection: $inputMode) {
                        ForEach(InputMode.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    Toggle("Natural scrolling", isOn: $naturalScrolling)
                    VStack(alignment: .leading) {
                        HStack {
                            Text("Trackpad speed")
                            Spacer()
                            Text(String(format: "%.1f×", trackpadSpeed)).foregroundStyle(.secondary).monospacedDigit()
                        }
                        Slider(value: $trackpadSpeed, in: 0.3...3.0, step: 0.1) {
                            Text("Trackpad speed")
                        } minimumValueLabel: {
                            Image(systemName: "tortoise")
                        } maximumValueLabel: {
                            Image(systemName: "hare")
                        }
                    }
                }

                Section("Gestures") {
                    gestureRow("Tap", "Click")
                    gestureRow("Long-press, then drag", "Drag / select")
                    gestureRow("Two-finger tap", "Right click")
                    gestureRow("Two-finger drag", "Scroll")
                    gestureRow("Pinch", "Zoom view (two-finger double tap resets)")
                    gestureRow("Three-finger tap", "Middle click")
                    gestureRow("Three-finger swipe", "Mission Control / Spaces")
                }

                Section {
                    LabeledContent("Version", value: HostStore.appVersion)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func gestureRow(_ gesture: String, _ action: String) -> some View {
        LabeledContent(gesture) {
            Text(action).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
        .font(.subheadline)
    }
}
