import Foundation
import os

enum Log {
    static let subsystem = Bundle.main.bundleIdentifier ?? "remotedesktop.host"
    static let server = Logger(subsystem: subsystem, category: "server")
    static let pairing = Logger(subsystem: subsystem, category: "pairing")
    static let stream = Logger(subsystem: subsystem, category: "stream")
    static let input = Logger(subsystem: subsystem, category: "input")
    static let app = Logger(subsystem: subsystem, category: "app")
}
