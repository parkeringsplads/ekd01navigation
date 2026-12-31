import SwiftUI

/// Shared object graph: BLE/protocol client + navigation controller.
@MainActor
final class AppContainer: ObservableObject {
    let client = ECD01Client()
    let nav: NavController

    init() {
        nav = NavController(client: client)
    }
}

@main
struct EKDNavApp: App {
    @StateObject private var container = AppContainer()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(container)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var container: AppContainer
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            RideTab(client: container.client, nav: container.nav)
                .tabItem { Label("Navigation", systemImage: "location") }
                .tag(0)
            ControlsTab(client: container.client)
                .tabItem { Label("Kontrol", systemImage: "slider.horizontal.3") }
                .tag(1)
            TelemetryTab(client: container.client)
                .tabItem { Label("Data", systemImage: "gauge.medium") }
                .tag(2)
            LogsTab(client: container.client)
                .tabItem { Label("Log", systemImage: "doc.text.magnifyingglass") }
                .tag(3)
        }
        .onAppear {
            container.nav.requestPermission()
            // Debug hook (used by the CI screenshot workflow): start on a
            // specific tab via launch arguments, e.g. `-tabIndex 2`.
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-tabIndex"), i + 1 < args.count,
               let n = Int(args[i + 1]), (0...3).contains(n) {
                selectedTab = n
            }
        }
    }
}