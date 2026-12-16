import SwiftUI
import RDKit

/// Who the Screen Sharing sign-in is for.
enum SignInTarget: Identifiable {
    /// A nearby Mac (`_rfb._tcp`) that isn't saved yet.
    case discovered(DiscoveredHost)
    /// A saved Screen Sharing host (password missing or rejected, or changing the login).
    case saved(SavedHost)
    /// Typed address (from the "+" sheet).
    case manual

    var id: String {
        switch self {
        case .discovered(let d): return "d:\(d.name)"
        case .saved(let h): return "s:\(h.hostID)"
        case .manual: return "manual"
        }
    }
}

/// Mac username + password for built-in Screen Sharing. Saves the host, then hands off to the viewer.
struct SignInSheet: View {
    let target: SignInTarget
    var error: String?
    /// Shown inside another sheet's NavigationStack (the "+" sheet).
    var embedded = false
    /// The saved host and the password to use for this session.
    let onDone: (SavedHost, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""
    @State private var awayAddress = ""
    @State private var username = ""
    @State private var password = ""
    @State private var remember = true
    @State private var didLoad = false
    @FocusState private var focus: Field?

    private enum Field { case name, address, away, username, password }

    private var isManual: Bool {
        if case .manual = target { return true }
        return false
    }

    private var title: String {
        switch target {
        case .discovered(let d): return d.name
        case .saved(let h): return h.name
        case .manual: return "Add Mac"
        }
    }

    var body: some View {
        if embedded {
            content
        } else {
            NavigationStack { content }
                .presentationDetents([.large])
        }
    }

    private var content: some View {
        Form {
            if let error {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }

            if isManual {
                Section {
                    TextField("IP address or name", text: $address)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .address)
                        .submitLabel(.next)
                        .onSubmit { focus = .username }
                    TextField("Display name (optional)", text: $name)
                        .focused($focus, equals: .name)
                } header: {
                    Text("Mac")
                } footer: {
                    Text("LAN IP, Tailscale IP (100.x), or MagicDNS name.")
                }
            }

            if !isManual {
                Section {
                    TextField("Tailscale name or 100.x IP", text: $awayAddress)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focus, equals: .away)
                } header: {
                    Text("Away from home (Tailscale)")
                } footer: {
                    Text("Used when the Mac isn’t nearby. Turn Tailscale on on this iPhone. The Mac must be awake (plugged in with “Prevent sleep” on helps).")
                }
            }

            Section {
                TextField("Mac username", text: $username)
                    .textContentType(.username)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: .username)
                    .submitLabel(.next)
                    .onSubmit { focus = .password }
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .focused($focus, equals: .password)
                    .submitLabel(.go)
                    .onSubmit(submit)
                Toggle("Remember password", isOn: $remember)
            } header: {
                Text("Sign in")
            } footer: {
                Text("Use the name and password you use to log in to this Mac. Screen Sharing must be on: System Settings → General → Sharing → Screen Sharing.")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Connect", action: submit)
                    .disabled(!canSubmit)
            }
        }
        .onAppear(perform: load)
    }

    private var trimmedAddress: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedUsername: String { username.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canSubmit: Bool {
        guard !trimmedUsername.isEmpty, !password.isEmpty else { return false }
        return !isManual || !trimmedAddress.isEmpty
    }

    private var existingHost: SavedHost? {
        let store = HostStore.shared
        switch target {
        case .discovered(let d): return store.savedScreenSharing(for: d)
        case .saved(let h): return store.host(h.hostID) ?? h
        case .manual: return nil
        }
    }

    private func load() {
        guard !didLoad else { return }
        didLoad = true
        let store = HostStore.shared
        let existing = existingHost
        username = existing?.username ?? store.lastUsername
        if let a = existing?.addresses.first(where: { $0.kind == .tailscale || $0.kind == .hostname }) {
            awayAddress = a.host
        } else {
            awayAddress = Self.tailscaleGuess(for: target)
        }
        if let existing, error == nil, let saved = store.vncPassword(for: existing.hostID) {
            password = saved
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            if isManual { focus = .address } else { focus = username.isEmpty ? .username : .password }
        }
    }

    /// MagicDNS short name derived from the Mac's Bonjour name ("Alex’s Laptop" → "alexs-laptop").
    private static func tailscaleGuess(for target: SignInTarget) -> String {
        let name: String
        switch target {
        case .discovered(let d): name = d.name
        case .saved(let h): name = h.serviceName ?? ""
        case .manual: name = ""
        }
        return HostStore.sanitizedName(name).lowercased()
    }

    private func submit() {
        guard canSubmit else { return }
        let store = HostStore.shared
        var host: SavedHost
        if let existing = existingHost {
            host = existing
        } else {
            switch target {
            case .discovered(let d):
                host = SavedHost(hostID: UUID().uuidString, name: d.name, port: RDConstants.screenSharingPort,
                                 addresses: [], kind: .screenSharing, serviceName: d.name)
            case .saved(let h):
                host = h
            case .manual:
                let typedName = name.trimmingCharacters(in: .whitespaces)
                host = SavedHost(hostID: UUID().uuidString, name: typedName.isEmpty ? trimmedAddress : typedName,
                                 port: RDConstants.screenSharingPort,
                                 addresses: [HostStore.address(for: trimmedAddress)], kind: .screenSharing)
            }
        }
        host.username = trimmedUsername
        if !isManual {
            let away = awayAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            host.addresses.removeAll { $0.kind == .tailscale || $0.kind == .hostname }
            if !away.isEmpty { host.addresses.append(HostStore.address(for: away)) }
        }
        store.upsert(host)
        store.lastUsername = trimmedUsername
        store.setVNCPassword(remember ? password : nil, for: host.hostID)
        onDone(host, password)
    }
}

/// "+" sheet: add a Mac by address, via Screen Sharing (default) or fast-mode pairing.
struct AddHostSheet: View {
    enum Mode: String, CaseIterable, Identifiable {
        case screenSharing = "Screen Sharing"
        case fastMode = "Fast mode"
        var id: String { rawValue }
    }

    /// Host to open, plus the password for Screen Sharing (nil for fast mode).
    let onDone: (SavedHost, String?) -> Void
    @State private var mode: Mode = .screenSharing

    var body: some View {
        NavigationStack {
            Group {
                switch mode {
                case .screenSharing:
                    SignInSheet(target: .manual, embedded: true) { host, password in onDone(host, password) }
                case .fastMode:
                    PairSheet(target: .manual, embedded: true) { host in onDone(host, nil) }
                }
            }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Picker("Connection", selection: $mode) {
                        ForEach(Mode.allCases) { m in Text(m.rawValue).tag(m) }
                    }
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
            }
        }
    }
}
