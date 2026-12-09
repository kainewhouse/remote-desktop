import SwiftUI
import RDKit

@main
struct HostApp: App {
    var body: some Scene {
        MenuBarExtra("Remote Desktop", systemImage: "display") {
            Text("Remote Desktop Host (scaffold)")
            Button("Quit") { NSApp.terminate(nil) }
        }
    }
}
