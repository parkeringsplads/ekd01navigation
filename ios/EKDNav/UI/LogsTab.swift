import SwiftUI

struct LogsTab: View {
    @ObservedObject var client: ECD01Client
    @State private var showShare = false

    var body: some View {
        NavigationView {
            List(client.logs) { entry in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(entry.direction.rawValue)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(color(for: entry.direction))
                        Text(entry.time, style: .time)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(entry.label)
                            .font(.caption)
                            .lineLimit(1)
                    }
                    if !entry.hex.isEmpty {
                        Text(entry.hex)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Log (BLE)")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        client.clearLogs()
                    } label: {
                        Text("Ryd")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showShare = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .disabled(client.logs.isEmpty)
                }
            }
            .sheet(isPresented: $showShare) {
                ShareSheet(items: [exportText()])
            }
        }
    }

    private func color(for direction: LogEntry.Direction) -> Color {
        switch direction {
        case .tx: return .blue
        case .rx: return .green
        case .info: return .secondary
        case .error: return .red
        }
    }

    private func exportText() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return client.logs.map { entry in
            let time = formatter.string(from: entry.time)
            let hex = entry.hex.isEmpty ? "" : "  \(entry.hex)"
            return "[\(time)] \(entry.direction.rawValue) \(entry.label)\(hex)"
        }.joined(separator: "\n")
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}