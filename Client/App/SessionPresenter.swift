import UIKit
import SwiftUI
import RDKit

/// Which sheet the host list shows.
enum ActiveSheet: Identifiable {
    /// Screen Sharing sign-in (new nearby Mac, or a saved one whose password is missing/wrong).
    case signIn(SignInTarget, error: String?)
    /// Fast-mode pairing with a discovered host app.
    case pair(DiscoveredHost)
    /// "+": add by address (Screen Sharing or fast-mode pairing).
    case add
    case settings

    var id: String {
        switch self {
        case .signIn(let t, let e): return "signin:\(t.id):\(e ?? "")"
        case .pair(let d): return "pair:\(d.endpoint)"
        case .add: return "add"
        case .settings: return "settings"
        }
    }
}

/// Routes "connect to this host" between sheets and the full-screen viewer.
final class AppRouter: ObservableObject {
    static let shared = AppRouter()

    @Published var sheet: ActiveSheet?
    /// Viewer to open once the current sheet has finished dismissing.
    private var pendingLaunch: (host: SavedHost, password: String?)?

    /// Connect to a saved host, asking for credentials first if a Screen Sharing password isn't stored.
    func open(_ host: SavedHost) {
        if host.isScreenSharing {
            let hasUser = !(host.username ?? "").isEmpty
            if !hasUser || HostStore.shared.vncPassword(for: host.hostID) == nil {
                sheet = .signIn(.saved(host), error: nil)
                return
            }
        }
        SessionPresenter.present(host, password: nil)
    }

    /// Close the sheet, then open the viewer.
    func launchAfterSheet(_ host: SavedHost, password: String?) {
        pendingLaunch = (host, password)
        sheet = nil
    }

    /// Called by the sheet's onDismiss.
    func sheetDismissed() {
        guard let p = pendingLaunch else { return }
        pendingLaunch = nil
        SessionPresenter.present(p.host, password: p.password)
    }

    /// The viewer closed because credentials were rejected or missing: ask again (once, no loop).
    func needsLogin(_ host: SavedHost, error: String?) {
        let fresh = HostStore.shared.host(host.hostID) ?? host
        sheet = .signIn(.saved(fresh), error: error)
    }
}

/// Presents the UIKit viewer full screen over the SwiftUI shell, so it fully controls
/// status bar, home indicator, edge gestures and hardware key handling.
enum SessionPresenter {
    static func present(_ host: SavedHost, password: String? = nil) {
        guard let root = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.rootViewController else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        guard !(top is ViewerViewController) else { return }
        let vc = ViewerViewController(host: host, password: password)
        vc.onNeedsLogin = { host, error in
            AppRouter.shared.needsLogin(host, error: error)
        }
        top.present(vc, animated: true)
    }
}
