import SwiftUI

struct ControlsTab: View {
    @ObservedObject var client: ECD01Client

    var body: some View {
        NavigationView {
            Form {
                if client.status != .connected {
                    Section {
                        Label("Forbind til et EKD01-display under fanen Navigation, før du styrer displayet.",
                              systemImage: "antenna.radiowaves.left.and.right.slash")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Assist level (0 = af)") {
                    Picker("Assist", selection: assistBinding) {
                        ForEach(0...5, id: \.self) { level in
                            Text("\(level)").tag(level)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(client.status != .connected)
                }

                Section("Lys") {
                    Toggle("Lys på", isOn: lightsBinding)
                        .disabled(client.status != .connected)
                    Text("Styrer cykelens lys. Displayet bekræfter ikke tilstanden — appen antager at kommandoen lykkedes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Lysstyrke (backlight)") {
                    Picker("Styrke", selection: brightnessBinding) {
                        ForEach(1...5, id: \.self) { level in
                            Text("\(level)").tag(level)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(client.status != .connected)
                }

                Section("Hastighedsenhed") {
                    Picker("Enhed", selection: speedUnitBinding) {
                        Text("km/t").tag(false)
                        Text("mph").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .disabled(client.status != .connected)
                }
            }
            .navigationTitle("Kontrol")
        }
    }

    // Optimistic bindings: update local UI on user intent, send the write,
    // only revert on transport failure (PROTOCOL.md §6 — no state echo).

    private var assistBinding: Binding<Int> {
        Binding(
            get: { client.telemetry.assistLevel ?? 0 },
            set: { newValue in
                client.setAssistLevel(newValue)
            }
        )
    }

    private var lightsBinding: Binding<Bool> {
        Binding(
            get: { client.lightsOn ?? false },
            set: { newValue in
                client.setLights(on: newValue)
            }
        )
    }

    private var brightnessBinding: Binding<Int> {
        Binding(
            get: { client.brightness ?? 3 },
            set: { newValue in
                client.setBrightness(newValue)
            }
        )
    }

    private var speedUnitBinding: Binding<Bool> {
        Binding(
            get: { client.speedUnitMph },
            set: { newValue in
                client.setSpeedUnit(mph: newValue)
            }
        )
    }
}