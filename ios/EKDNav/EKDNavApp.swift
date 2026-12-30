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

    var body: some View {
        TabView {
            RideTab(client: container.client, nav: container.nav)
                .tabItem { Label("Navigation", systemImage: "location") }
            ControlsTab(client: container.client)
                .tabItem { Label("Kontrol", systemImage: "slider.horizontal.3") }
            TelemetryTab(client: container.client)
                .tabItem { Label("Data", systemImage: "gauge.medium") }
            LogsTab(client: container.client)
                .tabItem { Label("Log", systemImage: "doc.text.magnifyingglass") }
        }
        .onAppear {
            container.nav.requestPermission()
        }
    }
}