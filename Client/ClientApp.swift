import SwiftUI
import RDKit

@main
struct ClientApp: App {
    var body: some Scene {
        WindowGroup { Text("Desktop (scaffold) — port \(RDConstants.defaultPort)") }
    }
}
