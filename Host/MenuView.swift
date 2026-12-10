import SwiftUI
import RDKit

struct MenuBarLabel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Image(systemName: model.clients.isEmpty ? "display" : "dot.radiowaves.left.and.right")
            .accessibilityLabel(model.clients.isEmpty ? "Remote Desktop" : "Remote Desktop: client connected")
    }
}

struct MenuView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var pairing: PairingManager
    @State private var confirmForget = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            Divider()
            permissions
            Divider()
            pairingSection
            Divider()
            addressesSection
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 330)
        .onAppear { model.refresh() }
    }

    // MARK: Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Image(systemName: "display").font(.title2)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Remote Desktop Host").font(.headline)
                    Text(model.hostName).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 6) {
                Circle().fill(statusColor).frame(width: 8, height: 8)
                Text(statusText).font(.callout)
            }
            if !model.clients.isEmpty {
                ForEach(model.clients) { c in
                    HStack(spacing: 6) {
                        Image(systemName: c.streaming ? "play.circle.fill" : "iphone")
                            .foregroundStyle(c.streaming ? .green : .secondary)
                        Text(c.name).font(.callout)
                        Spacer()
                        Text(c.streaming ? "streaming" : "connected").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var statusColor: Color {
        switch model.listenerStatus {
        case .listening: return model.clients.isEmpty ? .green : .blue
        case .starting: return .yellow
        case .failed: return .red
        }
    }

    private var statusText: String {
        switch model.listenerStatus {
        case .starting: return "Starting…"
        case .failed(let msg): return msg
        case .listening:
            let n = model.clients.count
            let base = "Listening on port \(RDConstants.defaultPort)"
            return n == 0 ? base : "\(base) · \(n) client\(n == 1 ? "" : "s") connected"
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Permissions").font(.subheadline.weight(.semibold))
            PermissionRow(title: "Screen Recording", granted: model.screenRecordingGranted,
                          action: model.requestScreenRecording)
            PermissionRow(title: "Accessibility", granted: model.accessibilityGranted,
                          action: model.requestAccessibility)
            if !model.screenRecordingGranted || !model.accessibilityGranted {
                HStack {
                    Text("After granting, the app may need a relaunch.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Relaunch") { model.relaunch() }.controlSize(.small)
                }
            }
        }
    }

    private var pairingSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Devices").font(.subheadline.weight(.semibold))
            if pairing.isOpen {
                VStack(spacing: 4) {
                    Text("Enter this code on your iPhone").font(.caption).foregroundStyle(.secondary)
                    Text(formattedCode)
                        .font(.system(size: 34, weight: .bold, design: .monospaced))
                        .textSelection(.enabled)
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        let left = max(0, Int(pairing.expiresAt.timeIntervalSince(ctx.date).rounded(.up)))
                        Text("Expires in \(left / 60):\(String(format: "%02d", left % 60)) · \(pairing.attemptsLeft) attempts left")
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                    Button("Cancel") { model.cancelPairing() }.controlSize(.small)
                }
                .frame(maxWidth: .infinity)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1)))
            } else {
                Button {
                    model.startPairing()
                } label: {
                    Label("Pair new device", systemImage: "plus.circle")
                }
            }
            if let msg = pairing.lastMessage {
                Text(msg).font(.caption).foregroundStyle(.secondary)
            }
            if model.pairedDevices.isEmpty {
                Text("No paired devices").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(model.pairedDevices) { d in
                    HStack {
                        Image(systemName: "iphone").foregroundStyle(.secondary)
                        Text(d.name).font(.callout)
                        Spacer()
                        Text(d.pairedAt, style: .date).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if confirmForget {
                    HStack {
                        Text("Unpair every device?").font(.caption)
                        Spacer()
                        Button("Cancel") { confirmForget = false }.controlSize(.small)
                        Button("Forget All", role: .destructive) {
                            confirmForget = false
                            model.forgetAllDevices()
                        }.controlSize(.small)
                    }
                } else {
                    Button("Forget all devices…") { confirmForget = true }.controlSize(.small)
                }
            }
        }
    }

    private var formattedCode: String {
        let c = pairing.code
        guard c.count == 6 else { return c }
        return "\(c.prefix(3)) \(c.suffix(3))"
    }

    private var addressesSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Addresses").font(.subheadline.weight(.semibold))
            if model.addresses.isEmpty {
                Text("No network").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(model.addresses, id: \.host) { a in
                HStack {
                    Text(a.host).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    Text(a.kind.rawValue).font(.caption2).foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .background(Capsule().fill(Color.secondary.opacity(0.15)))
                    Spacer()
                    Button {
                        model.copyToPasteboard(a.host)
                    } label: {
                        Image(systemName: "doc.on.doc")
                    }
                    .buttonStyle(.borderless)
                    .help("Copy")
                }
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Launch at login", isOn: Binding(get: { model.launchAtLogin },
                                                    set: { model.setLaunchAtLogin($0) }))
                .toggleStyle(.checkbox)
            if let err = model.launchAtLoginError {
                Text(err).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Quit Remote Desktop Host") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
            }
        }
    }
}

private struct PermissionRow: View {
    let title: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(granted ? .green : .orange)
            Text(title).font(.callout)
            Spacer()
            if granted {
                Text("Granted").font(.caption).foregroundStyle(.secondary)
            } else {
                Button("Grant…", action: action).controlSize(.small)
            }
        }
    }
}
