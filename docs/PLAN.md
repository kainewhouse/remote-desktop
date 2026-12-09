# Implementation plan

Project generated with XcodeGen (`project.yml`). The shared code lives in the local Swift package `Packages/RDKit`.

## Phase 0 — Scaffolding
- [ ] `project.yml`: targets `RemoteDesktopHost` (macOS 14, menu-bar app) and `RemoteDesktop` (iOS 17). Both link the RDKit package and use automatic signing with team C9S74D58NN.
- [ ] Bundle IDs `com.thinkoff.remotedesktop` and `com.thinkoff.remotedesktop.host`.
- [ ] `Makefile`: `gen`, `test`, `host` (build + copy to /Applications + launch), `ios` (build + install to the paired iPhone via devicectl).

## Phase 1 — RDKit (shared core, unit-tested with `swift test`)
- [ ] Framing: writer, plus a streaming reader with a max size.
- [ ] Crypto: X25519/HKDF handshake state machine and a ChaChaPoly sealed channel.
- [ ] Messages: `ControlMessage`, `InputEvent`, `Modifiers`, `HostInfo`, `DisplayInfo`, `StreamConfig`.
- [ ] Video frame binary codec, and CMSampleBuffer ⇄ VideoFrame (H.264/HEVC param sets).
- [ ] `RDConnection`: NWConnection wrapper (handshake, sealed send/recv, video backpressure accounting).
- [ ] `Connector`: race several endpoints, first ready wins. `Discovery`: NWBrowser for `_rdesktop._tcp`.
- [ ] `MacKeyCode` table plus HID-usage → mac key code (for hardware keyboards).
- [ ] `rdcli` (macOS executable): `pair <host> <code>`, `stream <host>`. Connects, receives N frames, decodes them, prints fps/kbps/RTT. This gives an end-to-end check without the phone.

## Phase 2 — Host app
- [ ] `HostServer`: NWListener on port 47800 with a Bonjour TXT record (hostID, name), and the connection lifecycle.
- [ ] `PairingManager`: random 6-digit code, 2-minute window, max 5 attempts, issues the secret.
- [ ] `ScreenStreamer`: SCShareableContent → SCStream (display filter, cursor shown, 60fps, queueDepth 3) → `VideoEncoder` (VTCompressionSession H.264, low-latency spec, RealTime, no reordering, MaxFrameDelayCount 0, bitrate and data-rate limits, keyframe on demand).
- [ ] Backpressure: if more than 1 MB is pending, drop frames and force a keyframe when the queue drains.
- [ ] `InputInjector`: CGEvent mouse (move/drag/buttons/click counts/scroll), keys with flags, unicode text.
- [ ] `KeepAwake`: IOPMAssertion while any client is streaming.
- [ ] Menu-bar UI: status, permissions (CGPreflightScreenCaptureAccess / AXIsProcessTrusted), pairing code, devices, quality, launch at login (SMAppService).

## Phase 3 — iOS client
- [ ] `HostStore`: saved hosts (UserDefaults), secrets (Keychain), Bonjour browse merge.
- [ ] Screens: host list (discovered + saved), pair sheet (code entry), manual add (name/IP), settings.
- [ ] `SessionController`: connect via Connector, handshake, startStream, ping loop, reconnect.
- [ ] `VideoView`: AVSampleBufferDisplayLayer, display-immediately, flush on a new streamGen, request a keyframe on decode error.
- [ ] `ViewerViewController`: zoom/pan container, gesture recognizers per the spec table, trackpad/touch modes, coordinate mapping (view → video rect → normalized).
- [ ] Keyboard: hidden `UIKeyInput` first responder, accessory bar with sticky modifiers and special keys, hardware `pressesBegan` → HID → mac key code.
- [ ] Toolbar: mode toggle, keyboard, display picker, quality, disconnect, stats overlay.

## Phase 4 — Verify and ship to phone
- [ ] `swift test` passes. Host builds and runs, and the user grants permissions.
- [ ] `rdcli` end-to-end test over the LAN IP and the Tailscale IP.
- [ ] Install on the iPhone and test pairing, LAN, Tailscale (Wi‑Fi off) and gestures.

## Phase 5 — v2 backlog
Clipboard sync, QR pairing, adaptive bitrate, HEVC, wake-on-LAN, audio, privacy curtain, QUIC.
