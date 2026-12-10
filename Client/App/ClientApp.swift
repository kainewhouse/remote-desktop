import SwiftUI
import RDKit

@main
struct ClientApp: App {
    @StateObject private var store = HostStore.shared
    @Environment(\.scenePhase) private var scenePhase

    init() {
        AppSettings.registerDefaults()
    }

    var body: some Scene {
        WindowGroup {
            HostListView()
                .environmentObject(store)
                .preferredColorScheme(.dark)
                .tint(.blue)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { store.startBrowsing() }
            if phase == .background { store.stopBrowsing() }
        }
    }
}
