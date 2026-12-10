import SwiftUI
import Network
import RDKit

/// Pair with a discovered host, or with a manually entered address (e.g. Tailscale).
struct PairSheet: View {
    let target: PairTarget
    /// Shown inside another sheet's NavigationStack (the "+" sheet).
    var embedded = false
    let onPaired: (SavedHost) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var pairing = PairingController()
    @State private var code = ""
    @State private var name = ""
    @State private var address = ""
    @State private var port = String(RDConstants.defaultPort)
    @FocusState private var focus: Field?

    private enum Field { case name, address, port, code }

    private var isManual: Bool {
        if case .manual = target { return true }
        return false
    }

    private var title: String {
        switch target {
        case .discovered(let d): return d.name
        case .manual: return "Add Mac"
        }
    }

    var body: some View {
        if embedded {
            content
        } else {
            NavigationStack { content }
                .presentationDetents(isManual ? [.large] : [.medium, .large])
        }
    }

    private var content: some View {
        Form {
            if isManual {
                Section {
                    TextField("Name (optional)", text: $name)
                        .focused($focus, equals: .name)
                    TextField("IP address or MagicDNS name", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .address)
                    TextField("Port", text: $port)
                        .keyboardType(.numberPad)
                        .focused($focus, equals: .port)
                } header: {
                    Text("Mac")
                } footer: {
                    Text("Fast mode needs the Desktop host app on the Mac. Use the Mac's Tailscale IP (100.x.y.z) or MagicDNS name to connect from anywhere.")
                }
            }

            Section {
                VStack(spacing: 14) {
                    codeField
                    statusView
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            } header: {
                Text("Pairing code")
            } footer: {
                Text("On the Mac, open the host’s menu-bar app and start pairing to show a 6-digit code.")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    pairing.cancel()
                    dismiss()
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Pair") { submit() }
                    .disabled(!canSubmit)
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                focus = isManual ? .address : .code
            }
        }
        .onChange(of: pairing.state) { _, state in
            switch state {
            case .paired(let host):
                onPaired(host)
            case .failed:
                code = ""
                focus = .code
            default:
                break
            }
        }
    }

    private var codeField: some View {
        TextField("000000", text: $code)
            .keyboardType(.numberPad)
            .textContentType(.oneTimeCode)
            .font(.system(size: 44, weight: .semibold, design: .monospaced))
            .tracking(10)
            .multilineTextAlignment(.center)
            .focused($focus, equals: .code)
            .disabled(pairing.state == .pairing)
            .onChange(of: code) { _, new in
                let digits = String(new.filter(\.isNumber).prefix(6))
                if digits != new { code = digits }
                if digits.count == 6, canSubmit { submit() }
            }
    }

    @ViewBuilder
    private var statusView: some View {
        switch pairing.state {
        case .pairing:
            HStack(spacing: 8) {
                ProgressView()
                Text("Pairing…").foregroundStyle(.secondary)
            }
        case .failed(let msg):
            Label(msg, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .multilineTextAlignment(.center)
        case .paired:
            Label("Paired", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .idle:
            EmptyView()
        }
    }

    private var trimmedAddress: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canSubmit: Bool {
        guard code.count == 6, pairing.state != .pairing else { return false }
        if isManual { return !trimmedAddress.isEmpty && UInt16(port) != nil }
        return true
    }

    private func submit() {
        guard canSubmit else { return }
        switch target {
        case .discovered(let d):
            pairing.pair(endpoint: d.endpoint, code: code)
        case .manual:
            let p = UInt16(port) ?? RDConstants.defaultPort
            let manual = HostStore.address(for: trimmedAddress)
            pairing.pair(endpoint: .host(trimmedAddress, port: p), code: code,
                         customName: name.trimmingCharacters(in: .whitespaces), manualAddress: manual)
        }
    }
}
