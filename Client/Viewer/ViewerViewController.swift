import UIKit
import AVFoundation
import RDKit

/// Touch surface that reports touch-down (used to stop scroll momentum).
private final class SurfaceView: UIView {
    var onTouchesBegan: (() -> Void)?
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        onTouchesBegan?()
        super.touchesBegan(touches, with: event)
    }
}

/// Full-screen session viewer: picture, zoom/pan, gestures, keyboard, toolbar, stats.
/// Works with either session type: fast mode (H.264 → VideoView) or Screen Sharing (VNC → FramebufferView).
final class ViewerViewController: UIViewController {
    private let session: RemoteSession
    /// Typed handles for protocol-specific wiring (exactly one is set).
    private let fastSession: SessionController?
    private let vncSession: VNCSessionController?
    private let gestures = GestureController()
    let modifierState = ModifierState()
    var onClose: (() -> Void)?
    /// Called after the viewer dismissed itself because the Mac needs (new) credentials.
    var onNeedsLogin: ((SavedHost, String?) -> Void)?

    private let surface = SurfaceView()
    /// The picture view (VideoView or FramebufferView). Positioned with bounds/center so `transform` drives zoom/pan.
    private let contentView: UIView
    private let videoView: VideoView?
    private let framebufferView: FramebufferView?
    private let keyBar = KeyBar()
    private lazy var keyboardInput = KeyboardInputView(accessory: keyBar)

    private let statsLabel = PaddedLabel()
    private let bannerLabel = PaddedLabel()
    private let statusOverlay = UIView()
    private let statusSpinner = UIActivityIndicatorView(style: .large)
    private let statusLabel = UILabel()
    private let retryButton = UIButton(type: .system)
    private let closeButton = UIButton(type: .system)

    private let toolbar = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
    private let toolbarStack = UIStackView()
    private let handleButton = UIButton(type: .custom)
    private var keyboardButton: UIButton!
    private var modeButton: UIButton!
    private var displayButton: UIButton!
    private var qualityButton: UIButton!
    private var pasteButton: UIButton!
    private var statsButton: UIButton!
    private var toolbarHideWork: DispatchWorkItem?
    private var bannerHideWork: DispatchWorkItem?

    private(set) var inputMode: InputMode = AppSettings.inputMode
    private var quality: QualityPreset = AppSettings.quality
    private var showStats = AppSettings.showStats
    private var started = false
    private var closingForLogin = false
    private var keyboardHeight: CGFloat = 0

    // Zoom state (local view only).
    private(set) var zoomScale: CGFloat = 1
    private var zoomOffset: CGPoint = .zero
    private let maxZoom: CGFloat = 5

    // Approximate local cursor estimate, normalized.
    private var cursor = CGPoint(x: 0.5, y: 0.5)

    init(host: SavedHost, password: String? = nil) {
        switch host.kind {
        case .screenSharing:
            let vnc = VNCSessionController(host: host, password: password)
            let fb = FramebufferView()
            session = vnc
            vncSession = vnc
            fastSession = nil
            framebufferView = fb
            videoView = nil
            contentView = fb
        case .fastMode:
            let fast = SessionController(host: host, quality: AppSettings.quality)
            let video = VideoView()
            session = fast
            fastSession = fast
            vncSession = nil
            videoView = video
            framebufferView = nil
            contentView = video
        }
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        modalTransitionStyle = .crossDissolve
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: System chrome

    override var prefersStatusBarHidden: Bool { true }
    override var prefersHomeIndicatorAutoHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
    }
    override var canBecomeFirstResponder: Bool { true }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = .black

        surface.backgroundColor = .black
        surface.clipsToBounds = true
        surface.onTouchesBegan = { [weak self] in self?.gestures.touchesBegan() }
        view.addSubview(surface)
        surface.addSubview(contentView)
        view.addSubview(keyboardInput)

        gestures.target = self
        gestures.install(on: surface)

        keyBar.delegate = self
        keyboardInput.delegate = self
        modifierState.onChange = { [weak self] in self?.keyBar.refreshModifiers() }

        setupStats()
        setupBanner()
        setupStatusOverlay()
        setupToolbar()
        wireSession()

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(appWillEnterForeground), name: UIApplication.willEnterForegroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(keyboardWillChange(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        nc.addObserver(self, selector: #selector(keyboardWillHide(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)

        updateStatus(session.state)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        UIApplication.shared.isIdleTimerDisabled = true
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        if !keyboardInput.isFirstResponder { becomeFirstResponder() }
        if !started {
            started = true
            session.start()
            showToolbar()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        UIApplication.shared.isIdleTimerDisabled = false
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        var frame = view.bounds
        frame.size.height = max(100, frame.height - keyboardHeight)
        surface.frame = frame
        // contentView is positioned with bounds/center so that `transform` drives zoom/pan.
        contentView.transform = .identity
        contentView.bounds = CGRect(origin: .zero, size: frame.size)
        contentView.center = CGPoint(x: frame.width / 2, y: frame.height / 2)
        applyZoom(animated: false)
    }

    @objc private func appDidEnterBackground() {
        session.suspend()
    }

    @objc private func appWillEnterForeground() {
        videoView?.reset()
        session.resume()
    }

    private func close() {
        keyboardInput.resignFirstResponder()
        session.stop()
        UIApplication.shared.isIdleTimerDisabled = false
        dismiss(animated: true) { [onClose] in onClose?() }
    }

    /// Credentials missing or rejected: leave, then let the host list ask again (no automatic retry).
    private func closeForLogin(_ message: String?) {
        guard !closingForLogin else { return }
        closingForLogin = true
        keyboardInput.resignFirstResponder()
        session.stop()
        UIApplication.shared.isIdleTimerDisabled = false
        let host = session.host
        dismiss(animated: true) { [onClose, onNeedsLogin] in
            onClose?()
            onNeedsLogin?(host, message)
        }
    }

    // MARK: Session wiring

    private func wireSession() {
        session.onStateChange = { [weak self] st in self?.updateStatus(st) }
        session.onBanner = { [weak self] msg in self?.showBanner(msg) }
        session.onStats = { [weak self] stats in self?.updateStats(stats) }

        if let fast = fastSession, let video = videoView {
            fast.onVideo = { frame in video.enqueue(frame) }
            video.onNeedKeyframe = { [weak fast] in
                DispatchQueue.main.async { fast?.requestKeyframe() }
            }
            fast.onNewConnection = { [weak video] in video?.reset() }
            fast.onHostInfo = { [weak self] _ in self?.rebuildMenus() }
            fast.onStreamStarted = { [weak self] _ in
                guard let self else { return }
                self.rebuildMenus()
                self.applyZoom(animated: false)
            }
        }

        if let vnc = vncSession, let fb = framebufferView {
            vnc.onFrameUpdate = { [weak fb] in fb?.markDirty() }
            vnc.onFramebuffer = { [weak fb] framebuffer in fb?.framebuffer = framebuffer }
            vnc.onCursor = { [weak fb] cursor in fb?.setCursor(cursor) }
            vnc.onGeometryChange = { [weak self, weak vnc, weak fb] in
                guard let self else { return }
                if let size = vnc?.contentSize { fb?.setPixelSize(size) }
                self.applyZoom(animated: false)
                self.syncRemoteCursor()
            }
        }
    }

    /// Screen Sharing: move the drawn cursor to where the Mac pointer now is.
    private func syncRemoteCursor() {
        guard let vnc = vncSession, let fb = framebufferView else { return }
        fb.setCursorPosition(vnc.cursorPixel)
        if let n = vnc.cursorNormalized { cursor = n }
    }

    // MARK: Video geometry

    private var videoAspectSize: CGSize {
        session.contentSize ?? CGSize(width: 16, height: 10)
    }

    /// Aspect-fit content rect in contentView's (untransformed) bounds.
    private var contentRect: CGRect {
        AVMakeRect(aspectRatio: videoAspectSize, insideRect: contentView.bounds)
    }

    /// Remote screen size in pointer units (display points for fast mode, framebuffer pixels for VNC).
    private var displayPointSize: CGSize { session.pointerSpaceSize }

    private func clampOffset() {
        let cr = contentRect
        let w = surface.bounds.width, h = surface.bounds.height
        let maxX = max(0, (zoomScale * cr.width - w) / 2)
        let maxY = max(0, (zoomScale * cr.height - h) / 2)
        zoomOffset.x = min(max(zoomOffset.x, -maxX), maxX)
        zoomOffset.y = min(max(zoomOffset.y, -maxY), maxY)
    }

    private func applyZoom(animated: Bool) {
        clampOffset()
        let t = CGAffineTransform(translationX: zoomOffset.x, y: zoomOffset.y).scaledBy(x: zoomScale, y: zoomScale)
        framebufferView?.zoomScale = zoomScale
        if animated {
            UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
                self.contentView.transform = t
            }
        } else {
            contentView.transform = t
        }
    }

    /// Keeps the estimated cursor inside the visible area when zoomed (trackpad mode).
    private func followCursor() {
        guard zoomScale > 1.01, inputMode == .trackpad else { return }
        let cr = contentRect
        let local = CGPoint(x: cr.minX + cursor.x * cr.width, y: cr.minY + cursor.y * cr.height)
        let p = contentView.convert(local, to: surface)
        let visible = surface.bounds.insetBy(dx: min(60, surface.bounds.width / 4), dy: min(60, surface.bounds.height / 4))
        var dx: CGFloat = 0, dy: CGFloat = 0
        if p.x < visible.minX { dx = visible.minX - p.x } else if p.x > visible.maxX { dx = visible.maxX - p.x }
        if p.y < visible.minY { dy = visible.minY - p.y } else if p.y > visible.maxY { dy = visible.maxY - p.y }
        guard dx != 0 || dy != 0 else { return }
        zoomOffset.x += dx
        zoomOffset.y += dy
        applyZoom(animated: false)
    }

    // MARK: Status overlay

    private func setupStatusOverlay() {
        statusOverlay.backgroundColor = UIColor.black.withAlphaComponent(0.55)
        statusOverlay.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statusOverlay)

        statusSpinner.color = .white
        statusLabel.textColor = .white
        statusLabel.font = .preferredFont(forTextStyle: .headline)
        statusLabel.numberOfLines = 0
        statusLabel.textAlignment = .center

        var retryCfg = UIButton.Configuration.filled()
        retryCfg.title = "Retry"
        retryCfg.cornerStyle = .capsule
        retryButton.configuration = retryCfg
        retryButton.addAction(UIAction { [weak self] _ in self?.session.retry() }, for: .primaryActionTriggered)

        var closeCfg = UIButton.Configuration.gray()
        closeCfg.title = "Close"
        closeCfg.cornerStyle = .capsule
        closeButton.configuration = closeCfg
        closeButton.addAction(UIAction { [weak self] _ in self?.close() }, for: .primaryActionTriggered)

        let buttons = UIStackView(arrangedSubviews: [closeButton, retryButton])
        buttons.spacing = 12
        let stack = UIStackView(arrangedSubviews: [statusSpinner, statusLabel, buttons])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        statusOverlay.addSubview(stack)

        NSLayoutConstraint.activate([
            statusOverlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            statusOverlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            statusOverlay.topAnchor.constraint(equalTo: view.topAnchor),
            statusOverlay.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.centerXAnchor.constraint(equalTo: statusOverlay.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: statusOverlay.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: statusOverlay.safeAreaLayoutGuide.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: statusOverlay.safeAreaLayoutGuide.trailingAnchor, constant: -32),
        ])
    }

    private func updateStatus(_ state: SessionState) {
        let name = session.host.name
        switch state {
        case .needsLogin(let msg):
            statusOverlay.isHidden = false
            statusSpinner.stopAnimating()
            statusLabel.text = msg ?? "Sign in to \(name)"
            retryButton.isHidden = true
            closeForLogin(msg)
        case .streaming:
            statusOverlay.isHidden = true
            statusSpinner.stopAnimating()
            syncRemoteCursor()
        case .connecting:
            statusOverlay.isHidden = false
            statusSpinner.startAnimating()
            statusLabel.text = "Connecting to \(name)…"
            retryButton.isHidden = true
        case .reconnecting(let n):
            statusOverlay.isHidden = false
            statusSpinner.startAnimating()
            statusLabel.text = "Can’t reach \(name). Retrying (\(n)/3)…"
            retryButton.isHidden = true
        case .failed(let msg):
            statusOverlay.isHidden = false
            statusSpinner.stopAnimating()
            statusLabel.text = msg
            retryButton.isHidden = false
        }
        view.bringSubviewToFront(statusOverlay)
        view.bringSubviewToFront(bannerLabel)
    }

    // MARK: Stats & banner

    private func setupStats() {
        statsLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        statsLabel.textColor = .white
        statsLabel.numberOfLines = 0
        statsLabel.backgroundColor = UIColor.black.withAlphaComponent(0.5)
        statsLabel.layer.cornerRadius = 6
        statsLabel.clipsToBounds = true
        statsLabel.isUserInteractionEnabled = false
        statsLabel.isHidden = !showStats
        statsLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(statsLabel)
        NSLayoutConstraint.activate([
            statsLabel.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8),
            statsLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
        ])
    }

    private func updateStats(_ s: SessionStats) {
        guard showStats else { return }
        var text = String(format: "%.0f %@  %.1f Mbps\n", s.fps, s.rateUnit, s.mbps)
        if fastSession != nil {
            text += "RTT \(s.rttMs.map { String(format: "%.0f ms", $0) } ?? "–")\n"
        } else {
            if let write = s.inputWriteMS {
                let update = s.inputUpdateMS.map { String(format: "%.0f ms", $0) } ?? "–"
                text += String(format: "Input send %.0f ms", write) + " · Next update " + update + "\n"
            }
            if let ms = s.lastTransferMS {
                text += String(format: "Last update %.0f ms\n", ms)
            } else {
                text += "Screen Sharing\n"
            }
        }
        statsLabel.text = text + "\(s.resolution)\n\(s.path)"
    }

    private func setupBanner() {
        bannerLabel.font = .preferredFont(forTextStyle: .subheadline)
        bannerLabel.textColor = .white
        bannerLabel.numberOfLines = 2
        bannerLabel.textAlignment = .center
        bannerLabel.backgroundColor = UIColor.systemRed.withAlphaComponent(0.85)
        bannerLabel.layer.cornerRadius = 12
        bannerLabel.clipsToBounds = true
        bannerLabel.alpha = 0
        bannerLabel.isUserInteractionEnabled = false
        bannerLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bannerLabel)
        NSLayoutConstraint.activate([
            bannerLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            bannerLabel.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 64),
            bannerLabel.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48),
        ])
    }

    private func showBanner(_ text: String) {
        bannerLabel.text = text
        view.bringSubviewToFront(bannerLabel)
        UIView.animate(withDuration: 0.2) { self.bannerLabel.alpha = 1 }
        bannerHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            UIView.animate(withDuration: 0.4) { self?.bannerLabel.alpha = 0 }
        }
        bannerHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }

    // MARK: Toolbar

    private func toolbarButton(_ symbol: String, tint: UIColor = .white, action: UIAction?) -> UIButton {
        var cfg = UIButton.Configuration.plain()
        cfg.image = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium))
        cfg.baseForegroundColor = tint
        let b = UIButton(configuration: cfg, primaryAction: action)
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 44).isActive = true
        b.heightAnchor.constraint(equalToConstant: 44).isActive = true
        return b
    }

    private func setupToolbar() {
        toolbar.layer.cornerRadius = 24
        toolbar.clipsToBounds = true
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toolbar)

        keyboardButton = toolbarButton("keyboard", action: UIAction { [weak self] _ in self?.toggleKeyboard() })
        modeButton = toolbarButton(inputMode.symbol, action: UIAction { [weak self] _ in self?.toggleMode() })
        displayButton = toolbarButton("display.2", action: nil)
        displayButton.showsMenuAsPrimaryAction = true
        qualityButton = toolbarButton("dial.medium", action: nil)
        qualityButton.showsMenuAsPrimaryAction = true
        pasteButton = toolbarButton("doc.on.clipboard", action: UIAction { [weak self] _ in self?.pasteToMac() })
        pasteButton.accessibilityLabel = "Paste to Mac"
        statsButton = toolbarButton("chart.bar.xaxis", action: UIAction { [weak self] _ in self?.toggleStats() })
        let disconnect = toolbarButton("xmark.circle.fill", tint: .systemRed, action: UIAction { [weak self] _ in self?.close() })

        displayButton.isHidden = !session.supportsDisplayPicker
        qualityButton.isHidden = !session.supportsQuality
        pasteButton.isHidden = !session.supportsClipboard
        for b in [keyboardButton!, modeButton!, displayButton!, qualityButton!, pasteButton!, statsButton!, disconnect] where !b.isHidden {
            toolbarStack.addArrangedSubview(b)
        }
        toolbarStack.axis = .horizontal
        toolbarStack.spacing = 2
        toolbarStack.translatesAutoresizingMaskIntoConstraints = false
        toolbar.contentView.addSubview(toolbarStack)

        // Handle: a small grabber at the top center that reveals the toolbar.
        var hcfg = UIButton.Configuration.plain()
        hcfg.image = UIImage(systemName: "chevron.compact.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold))
        hcfg.baseForegroundColor = UIColor.white.withAlphaComponent(0.55)
        handleButton.configuration = hcfg
        handleButton.addAction(UIAction { [weak self] _ in self?.showToolbar() }, for: .primaryActionTriggered)
        handleButton.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(handleButton)

        NSLayoutConstraint.activate([
            toolbar.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            toolbar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
            toolbarStack.leadingAnchor.constraint(equalTo: toolbar.contentView.leadingAnchor, constant: 6),
            toolbarStack.trailingAnchor.constraint(equalTo: toolbar.contentView.trailingAnchor, constant: -6),
            toolbarStack.topAnchor.constraint(equalTo: toolbar.contentView.topAnchor, constant: 2),
            toolbarStack.bottomAnchor.constraint(equalTo: toolbar.contentView.bottomAnchor, constant: -2),
            handleButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            handleButton.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: -4),
            handleButton.widthAnchor.constraint(equalToConstant: 72),
            handleButton.heightAnchor.constraint(equalToConstant: 30),
        ])
        rebuildMenus()
        updateToolbarState()
    }

    private func rebuildMenus() {
        guard session.supportsDisplayPicker || session.supportsQuality else { return }
        displayButton.menu = UIMenu(title: "Display", children: [UIDeferredMenuElement.uncached { [weak self] done in
            guard let self else { return done([]) }
            self.showToolbar(hideAfter: 8)
            let displays = self.session.displays
            if displays.isEmpty {
                return done([UIAction(title: "No displays yet", attributes: .disabled) { _ in }])
            }
            let current = self.session.currentDisplayID
            done(displays.map { d in
                UIAction(title: d.name, subtitle: "\(d.pointWidth)×\(d.pointHeight)\(d.isMain ? " · main" : "")",
                         state: d.id == current ? .on : .off) { [weak self] _ in
                    self?.session.selectDisplay(d.id)
                    self?.videoView?.reset()
                }
            })
        }])
        qualityButton.menu = UIMenu(title: "Quality", children: [UIDeferredMenuElement.uncached { [weak self] done in
            guard let self else { return done([]) }
            self.showToolbar(hideAfter: 8)
            done(QualityPreset.allCases.map { q in
                UIAction(title: q.title, subtitle: q.detail, state: q == self.quality ? .on : .off) { [weak self] _ in
                    self?.quality = q
                    self?.session.setQuality(q)
                }
            })
        }])
    }

    private func updateToolbarState() {
        modeButton.configuration?.image = UIImage(systemName: inputMode.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .medium))
        statsButton.configuration?.baseForegroundColor = showStats ? .systemBlue : .white
        keyboardButton.configuration?.baseForegroundColor = keyboardInput.isFirstResponder ? .systemBlue : .white
    }

    private func showToolbar(hideAfter: TimeInterval = 4) {
        view.bringSubviewToFront(toolbar)
        UIView.animate(withDuration: 0.2) {
            self.toolbar.alpha = 1
            self.handleButton.alpha = 0
        }
        toolbar.isUserInteractionEnabled = true
        toolbarHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.hideToolbar() }
        toolbarHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + hideAfter, execute: work)
    }

    private func hideToolbar() {
        toolbar.isUserInteractionEnabled = false
        UIView.animate(withDuration: 0.3) {
            self.toolbar.alpha = 0
            self.handleButton.alpha = 1
        }
    }

    private func toggleMode() {
        inputMode = inputMode == .trackpad ? .touch : .trackpad
        updateToolbarState()
        showBannerInfo(inputMode == .trackpad ? "Trackpad mode" : "Touch mode")
        showToolbar()
    }

    private func toggleStats() {
        showStats.toggle()
        AppSettings.showStats = showStats
        statsLabel.isHidden = !showStats
        if showStats { updateStats(session.stats) }
        updateToolbarState()
        showToolbar()
    }

    /// Puts the iPhone clipboard on the Mac's clipboard, then presses ⌘V.
    private func pasteToMac() {
        showToolbar()
        guard session.state == .streaming else { return }
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            showBannerInfo("Clipboard is empty")
            return
        }
        session.sendClipboard(text)
        // Give the Mac a moment to take the new clipboard before pasting.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            guard let self, self.session.state == .streaming else { return }
            self.send(.keyTap(code: MacKey.v, modifiers: .command))
        }
        showBannerInfo("Pasted to Mac")
    }

    private func showBannerInfo(_ text: String) {
        bannerLabel.backgroundColor = UIColor(white: 0.2, alpha: 0.9)
        showBanner(text)
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            self?.bannerLabel.backgroundColor = UIColor.systemRed.withAlphaComponent(0.85)
        }
    }

    // MARK: Keyboard

    private func toggleKeyboard() {
        if keyboardInput.isFirstResponder {
            keyboardInput.resignFirstResponder()
            becomeFirstResponder()
        } else {
            keyboardInput.becomeFirstResponder()
        }
        updateToolbarState()
        showToolbar()
    }

    @objc private func keyboardWillChange(_ note: Notification) {
        guard let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        let local = view.convert(end, from: nil)
        let height = max(0, view.bounds.maxY - local.minY)
        guard abs(height - keyboardHeight) > 1 else { return }
        keyboardHeight = height
        view.setNeedsLayout()
        UIView.animate(withDuration: 0.25) { self.view.layoutIfNeeded() }
        updateToolbarState()
    }

    @objc private func keyboardWillHide(_ note: Notification) {
        keyboardHeight = 0
        view.setNeedsLayout()
        UIView.animate(withDuration: 0.25) { self.view.layoutIfNeeded() }
        updateToolbarState()
    }

    // Hardware keyboard (when the hidden text view is not first responder).
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = handlePresses(presses, down: true)
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = handlePresses(presses, down: false)
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = handlePresses(presses, down: false)
        if !rest.isEmpty { super.pressesCancelled(rest, with: event) }
    }
}

// MARK: - GestureTarget

extension ViewerViewController: GestureTarget {
    var trackpadBase: Double {
        let w = max(1, surface.bounds.width)
        return Double(displayPointSize.width) * 0.5 / Double(w)
    }

    var stickyModifiers: Modifiers { modifierState.active }

    func consumeStickyModifiers() { modifierState.consume() }

    func click(_ button: MouseButton, count: Int, at normalized: CGPoint?) {
        let mods = stickyModifiers
        if let vnc = vncSession {
            vnc.click(button, at: normalized, modifiers: mods)
            if normalized != nil { syncRemoteCursor() }
        } else {
            if let n = normalized {
                send(.pointerAbsolute(x: Double(n.x), y: Double(n.y)))
                cursorMovedAbsolute(n)
            }
            send(.button(button, down: true, clickCount: count, modifiers: mods))
            send(.button(button, down: false, clickCount: count, modifiers: mods))
        }
    }

    func send(_ event: InputEvent) {
        switch event {
        case .key, .keyTap, .text: gestures.keyboardActivity()
        default: break
        }
        session.send(event)
        if vncSession != nil {
            switch event {
            case .pointerAbsolute, .pointerRelative: syncRemoteCursor()
            default: break
            }
        }
    }

    func normalizedPoint(for point: CGPoint) -> CGPoint {
        let p = surface.convert(point, to: contentView)
        let cr = contentRect
        guard cr.width > 0, cr.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: min(max((p.x - cr.minX) / cr.width, 0), 1),
                       y: min(max((p.y - cr.minY) / cr.height, 0), 1))
    }

    func cursorMovedRelative(dx: Double, dy: Double) {
        if let exact = session.cursorNormalized {
            cursor = exact
        } else {
            let size = displayPointSize
            cursor.x = min(max(cursor.x + CGFloat(dx) / size.width, 0), 1)
            cursor.y = min(max(cursor.y + CGFloat(dy) / size.height, 0), 1)
        }
        followCursor()
    }

    func cursorMovedAbsolute(_ normalized: CGPoint) {
        cursor = session.cursorNormalized ?? normalized
    }

    func zoom(by factor: CGFloat, from: CGPoint, to: CGPoint) {
        let c = CGPoint(x: surface.bounds.midX, y: surface.bounds.midY)
        let s = zoomScale
        let newScale = min(max(s * factor, 1), maxZoom)
        // Content point (relative to center) under `from`, kept under `to`.
        let px = (from.x - c.x - zoomOffset.x) / s
        let py = (from.y - c.y - zoomOffset.y) / s
        zoomScale = newScale
        zoomOffset = CGPoint(x: to.x - c.x - newScale * px, y: to.y - c.y - newScale * py)
        applyZoom(animated: false)
    }

    func resetZoom() {
        zoomScale = 1
        zoomOffset = .zero
        applyZoom(animated: true)
    }
}

// MARK: - Keyboard delegates

extension ViewerViewController: KeyboardInputDelegate, KeyBarDelegate {
    func sendInput(_ event: InputEvent) { send(event) }

    func handlePresses(_ presses: Set<UIPress>, down: Bool) -> Set<UIPress> {
        var rest = Set<UIPress>()
        for press in presses {
            guard let key = press.key, let code = MacKey.fromHIDUsage(key.keyCode.rawValue) else {
                rest.insert(press)
                continue
            }
            send(.key(code: code, down: down, modifiers: KeyMap.modifiers(from: key.modifierFlags)))
        }
        return rest
    }

    func keyBar(_ bar: KeyBar, tap code: UInt16, modifiers: Modifiers) {
        send(.keyTap(code: code, modifiers: modifiers))
    }

    func keyBarConfirmQuit(_ bar: KeyBar) {
        let alert = UIAlertController(title: "Quit app on the Mac?", message: "Sends ⌘Q to the frontmost app.", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Quit", style: .destructive) { [weak self] _ in
            self?.send(.keyTap(code: MacKey.q, modifiers: .command))
        })
        present(alert, animated: true)
    }

    func keyBarDismissKeyboard(_ bar: KeyBar) {
        keyboardInput.resignFirstResponder()
        becomeFirstResponder()
        updateToolbarState()
    }
}

/// UILabel with insets.
final class PaddedLabel: UILabel {
    var insets = UIEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: insets)) }
    override var intrinsicContentSize: CGSize {
        let s = super.intrinsicContentSize
        return CGSize(width: s.width + insets.left + insets.right, height: s.height + insets.top + insets.bottom)
    }
    override func textRect(forBounds bounds: CGRect, limitedToNumberOfLines n: Int) -> CGRect {
        let r = super.textRect(forBounds: bounds.inset(by: insets), limitedToNumberOfLines: n)
        return r.inset(by: UIEdgeInsets(top: -insets.top, left: -insets.left, bottom: -insets.bottom, right: -insets.right))
    }
}
