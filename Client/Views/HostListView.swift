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
    @State private var pairTarget: PairTarget?
    @State private var showSettings = false
    @State private var pendingSession: SavedHost?

    var body: some View {
        NavigationStack {
            List {
                nearbySection
                savedSection
            }
            .navigationTitle("Desktop")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { pairTarget = .manual } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Add Mac by address")
                }
            }
            .refreshable {
                store.stopBrowsing()
                store.startBrowsing()
            }
        }
        .sheet(item: $pairTarget, onDismiss: {
            if let host = pendingSession {
                pendingSession = nil
                SessionPresenter.present(host)
            }
        }) { target in
            PairSheet(target: target) { host in
                pendingSession = host
                pairTarget = nil
            }
        }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .onAppear { store.startBrowsing() }
    }

    private var nearbySection: some View {
        Section {
            if store.discovered.isEmpty {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Looking for Macs on this network…")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(store.discovered, id: \.self) { d in
                Button {
                    if let id = d.hostID, let saved = store.host(id) {
                        SessionPresenter.present(saved)
                    } else {
                        pairTarget = .discovered(d)
                    }
                } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "desktopcomputer")
                            .font(.title2)
                            .foregroundStyle(.blue)
                            .frame(width: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(d.name).foregroundStyle(.primary)
                            Text(store.isPaired(d.hostID) ? "Paired · tap to connect" : "Tap to pair")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if store.isPaired(d.hostID) {
                            Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                        }
                    }
                    .contentShape(Rectangle())
                }
            }
        } header: {
            Text("Nearby")
        }
    }

    private var savedSection: some View {
        Section {
            if store.saved.isEmpty {
                Text("No saved Macs yet. Pair with a nearby Mac, or tap + to add one by address (e.g. over Tailscale).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(store.saved) { host in
                Button {
                    SessionPresenter.present(host)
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
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
            }
            .onDelete { idx in
                for i in idx { store.delete(store.saved[i].hostID) }
            }
        } header: {
            Text("Saved")
        }
    }

    private func subtitle(for host: SavedHost) -> String {
        var parts: [String] = []
        if store.discoveredEndpoint(for: host.hostID) != nil { parts.append("Nearby") }
        if let d = host.lastConnected {
            parts.append("Last connected " + d.formatted(.relative(presentation: .named)))
        } else {
            parts.append("Never connected")
        }
        if store.discoveredEndpoint(for: host.hostID) == nil,
           let ts = host.addresses.first(where: { $0.kind == .tailscale || $0.kind == .hostname }) {
            parts.append(ts.host)
        }
        return parts.joined(separator: " · ")
    }
}
