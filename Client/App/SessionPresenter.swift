import UIKit

/// Presents the UIKit viewer full screen over the SwiftUI shell, so it fully controls
/// status bar, home indicator, edge gestures and hardware key handling.
enum SessionPresenter {
    static func present(_ host: SavedHost) {
        guard let root = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?.rootViewController else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        guard !(top is ViewerViewController) else { return }
        let vc = ViewerViewController(host: host)
        top.present(vc, animated: true)
    }
}
