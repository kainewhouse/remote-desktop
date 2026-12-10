import SwiftUI
import Network
import RDKit

enum PairTarget: Identifiable {
    case discovered(DiscoveredHost)
    case manual

    var id: String {
        switch self {
        case .discovered(let h): return "d:\(h.endpoint)"
        case .manual: return "manual"
        }
    }
}

struct HostListView: View {
    @EnvironmentObject private var store: HostStore
    @ObservedObject private var router = AppRouter.shared

    var body: some View {
        NavigationStack {
            List {
                nearbySection
                savedSection
                fastModeSection
            }
            .navigationTitle("Desktop")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { router.sheet = .settings } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { router.sheet = .add } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Add Mac by address")
                }
            }
            .refreshable {
                store.stopBrowsing()
                store.startBrowsing()
            }
        }
        .sheet(item: $router.sheet, onDismiss: { router.sheetDismissed() }) { sheet in
            switch sheet {
            case .signIn(let target, let error):
                SignInSheet(target: target, error: error) { host, password in
                    router.launchAfterSheet(host, password: password)
                }
            case .pair(let d):
                PairSheet(target: .discovered(d)) { host in
                    router.launchAfterSheet(host, password: nil)
                }
            case .add:
                AddHostSheet { host, password in
                    router.launchAfterSheet(host, password: password)
                }
            case .settings:
                SettingsView()
            }
        }
        .onAppear { store.startBrowsing() }
    }

    // MARK: Screen Sharing (primary)

    private var nearbySection: some View {
        Section {
            if store.discoveredScreenSharing.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Looking for Macs on this network…")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(store.discoveredScreenSharing, id: \.self) { d in
                let saved = store.savedScreenSharing(for: d)
                Button {
                    if let saved {
                        router.open(saved)
                    } else {
                        router.sheet = .signIn(.discovered(d), error: nil)
                    }
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "desktopcomputer")
                            .font(.title2)
                            .foregroundStyle(.blue)
                            .frame(width: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.name).foregroundStyle(.primary)
                            Text(saved.flatMap(\.username).map { "Signed in as \($0) · tap to connect" } ?? "Screen Sharing · tap to sign in")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if saved != nil {
                            Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .contextMenu {
                    if let saved { hostMenu(saved) }
                }
            }
        } header: {
            Text("Nearby")
        } footer: {
            Text("Macs with Screen Sharing turned on (System Settings → General → Sharing). Sign in with your Mac username and password. No app needed on the Mac.")
        }
    }

    private var screenSharingSaved: [SavedHost] { store.saved.filter(\.isScreenSharing) }

    private var savedSection: some View {
        Section {
            if screenSharingSaved.isEmpty {
                Text("No saved Macs yet. Tap a nearby Mac to sign in, or tap + to add one by address (e.g. over Tailscale).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(screenSharingSaved) { host in
                savedRow(host)
            }
            .onDelete { idx in
                let hosts = screenSharingSaved
                for i in idx { store.delete(hosts[i].hostID) }
            }
        } header: {
            Text("Saved")
        }
    }

    // MARK: Fast mode (optional host app)

    private var fastModeSaved: [SavedHost] { store.saved.filter { !$0.isScreenSharing } }
    private var fastModeUnpaired: [DiscoveredHost] { store.discovered.filter { !store.isPaired($0.hostID) } }

    @ViewBuilder
    private var fastModeSection: some View {
        if !fastModeSaved.isEmpty || !fastModeUnpaired.isEmpty {
            Section {
                ForEach(fastModeUnpaired, id: \.self) { d in
                    Button {
                        router.sheet = .pair(d)
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "bolt.horizontal.circle")
                                .font(.title2)
                                .foregroundStyle(.orange)
                                .frame(width: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(d.name).foregroundStyle(.primary)
                                Text("Host app nearby · tap to pair")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            fastBadge
                        }
                        .contentShape(Rectangle())
                    }
                }
                ForEach(fastModeSaved) { host in
                    savedRow(host)
                }
                .onDelete { idx in
                    let hosts = fastModeSaved
                    for i in idx { store.delete(hosts[i].hostID) }
                }
            } header: {
                Text("Fast mode")
            } footer: {
                Text("Fast mode uses the optional Desktop host app on the Mac for lower latency once you’re logged in.")
            }
        }
    }

    // MARK: Rows

    private var fastBadge: some View {
        Text("Fast mode")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.orange.opacity(0.2)))
            .foregroundStyle(.orange)
    }

    private func savedRow(_ host: SavedHost) -> some View {
        Button {
            router.open(host)
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "macbook")
                    .font(.title2)
                    .foregroundStyle(store.discoveredEndpoint(for: host.hostID) != nil ? .green : .secondary)
                    .frame(width: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(host.name).foregroundStyle(.primary)
                    Text(subtitle(for: host))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if !host.isScreenSharing { fastBadge }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .contextMenu { hostMenu(host) }
    }

    @ViewBuilder
    private func hostMenu(_ host: SavedHost) -> some View {
        if host.isScreenSharing {
            Button {
                router.sheet = .signIn(.saved(host), error: nil)
            } label: {
                Label("Edit Login & Tailscale…", systemImage: "person.crop.circle")
            }
        }
        Button(role: .destructive) {
            store.delete(host.hostID)
        } label: {
            Label("Remove", systemImage: "trash")
        }
    }

    private func subtitle(for host: SavedHost) -> String {
        var parts: [String] = []
        let nearby = store.discoveredEndpoint(for: host.hostID) != nil
        if nearby { parts.append("Nearby") }
        if host.isScreenSharing, let user = host.username, !user.isEmpty { parts.append(user) }
        if let d = host.lastConnected {
            parts.append("Last connected " + d.formatted(.relative(presentation: .named)))
        } else {
            parts.append("Never connected")
        }
        if !nearby, let ts = host.addresses.first(where: { $0.kind == .tailscale || $0.kind == .hostname }) ?? host.addresses.first {
            parts.append(ts.host)
        }
        return parts.joined(separator: " · ")
    }
}
