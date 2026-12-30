import SwiftUI

struct TelemetryTab: View {
    @ObservedObject var client: ECD01Client

    var body: some View {
        NavigationView {
            List {
                Section("Display") {
                    LabeledContent("Status", value: client.status.rawValue)
                    if let model = client.deviceInfo.modelName, !model.isEmpty {
                        LabeledContent("Model", value: model)
                    }
                    if let name = client.deviceInfo.deviceName, !name.isEmpty {
                        LabeledContent("Navn", value: name)
                    }
                    if client.status == .connected {
                        Button {
                            client.disconnect()
                        } label: {
                            Label("Afbryd-forbindelse", systemImage: "xmark.circle")
                                .foregroundStyle(.red)
                        }
                    }
                }

                Section("Telemetry") {
                    LabeledContent("Fart", value: speedText)
                    LabeledContent("Assist level", value: assistText)
                    LabeledContent("Odometer", value: odometerText)
                    LabeledContent("Battery", value: batteryText)
                }

                Section {
                    Text("Batteriniveauet er flagget som upålideligt i PROTOCOL.md §9.2 — forskydning og/eller skalering kan være forkerte, indtil mere captured-data er verificeret.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Data")
        }
    }

    private var speedText: String {
        guard let kmh = client.telemetry.speedKmh else { return "—" }
        if client.speedUnitMph {
            return String(format: "%.1f mph", kmh * 0.621371)
        }
        return String(format: "%.1f km/t", kmh)
    }

    private var assistText: String {
        guard let level = client.telemetry.assistLevel else { return "—" }
        return "\(level) / 5"
    }

    private var odometerText: String {
        guard let km = client.telemetry.odometerKm else { return "—" }
        return String(format: "%.2f km", km)
    }

    private var batteryText: String {
        guard let pct = client.telemetry.batteryPercent else { return "—" }
        return "\(pct) %"
    }
}