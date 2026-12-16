# remote-desktop — Spec

How the iPhone → Mac remote control works, and why it is built this way. See the [README](../README.md) for setup.

## Modes (updated 2026-12-10)
1. **Screen Sharing mode (primary, no Mac app):** the iOS app speaks VNC/RFB to macOS's built-in Screen Sharing (port 5900, Bonjour `_rfb._tcp`) and signs in with your **Mac username + password**, using Apple's auth (RFB security type 30: DH + AES-128). This is how DualMac works. It works at the login window and with the lid closed (if the Mac is awake or can wake for network access), runs as your real user with all your permissions, and needs no TCC grants. Codecs: ZRLE/Hextile/CopyRect/Raw, plus the cursor pseudo-encoding.
2. **Fast mode (optional Mac app):** the custom H.264 host described below. It needs the host app plus Screen Recording and Accessibility permissions. Lower latency and bandwidth once you're logged in.

Original two-app design:

- **Host** (macOS menu-bar app) — captures the screen, encodes H.264 in hardware, injects mouse/keyboard input.
- **Client** (iOS app) — discovers/pairs with hosts, shows the live screen, sends touch/keyboard input.

Works on the same Wi‑Fi (Bonjour) and over Tailscale (100.x IP / MagicDNS name). No accounts, no cloud, no subscription.

## Why native (not a web app)
- Host must be native regardless: ScreenCaptureKit + CGEvent injection need a signed Mac app with Screen Recording + Accessibility permission.
- Client could be Safari/WebRTC, but native gives hardware H.264 decode with `AVSampleBufferDisplayLayer`, Bonjour, Keychain, real gesture recognizers, hardware-keyboard capture, and no browser chrome.

## Research summary (what good apps do)
| Area | DualMac | Screens 5 | Jump (Fluid) | Moonlight/Sunshine | **Ours** |
|---|---|---|---|---|---|
| Host | macOS VNC (+opt. H.264 companion) | macOS VNC | Jump Connect host | Sunshine host | Custom host |
| Codec | VNC / H.264 | VNC | custom 60fps | H.264/HEVC | H.264 (HW, low-latency) |
| LAN discovery | yes | Bonjour | yes | mDNS | Bonjour |
| Remote | Tailscale / SSH | Screens Connect | relay | port fwd | Tailscale |
| Touch + trackpad modes | yes | yes | yes | trackpad | both |
| Special-keys bar | yes | yes | yes | partial | yes |

Common core: two input modes, two-finger tap = right click, two-finger scroll, pinch-zoom the local view, keyboard and modifier bar, saved hosts with Keychain, encrypted transport, quality selector.
Differentiators: hardware H.264 at 60fps, Retina-correct mapping, multi-monitor switching, clipboard sync, three-finger → Mission Control and Spaces, audio, keep-awake.

## Features

### v1 (MVP)
1. **Host menu-bar app**: status, permission checks with "Open Settings" buttons, pairing window that shows a 6-digit code, paired-device count, "Forget all devices", quality preset, launch at login.
2. **Pairing**: the host shows a code for 2 minutes. The phone enters the code and receives a 256-bit host secret, which it keeps in the Keychain. Pairing only happens once per host.
3. **Discovery and connection**: Bonjour `_rdesktop._tcp` on the LAN. Saved hosts also remember their LAN IPs and Tailscale IPs, and you can add a host manually by name or IP. On connect the client races every known address, Bonjour first, and the first one to succeed wins. The port is fixed at **47800**.
4. **Streaming**: ScreenCaptureKit, H.264 in hardware, real-time with no frame reordering, 30/60 fps, and a bitrate preset. Frames are only sent when the screen changes. Under backpressure the host drops frames, then sends a keyframe. Keyframes are sent on request.
5. **Viewer**: aspect-fit video, pinch-zoom/pan of the local view, landscape and portrait, the cursor drawn in the video, and stats (fps, kbps, RTT).
6. **Input** (gesture table):

| Gesture | Trackpad mode (default) | Touch mode |
|---|---|---|
| 1-finger drag | move cursor (accelerated) | cursor follows finger |
| Tap | left click (at cursor) | left click at tap |
| Double tap | double click | double click |
| Long-press then drag | drag/select | drag |
| 2-finger tap | right click | right click |
| 2-finger drag | scroll | scroll |
| Pinch | zoom local view | zoom local view |
| 3-finger tap | middle click | middle click |
| 3-finger swipe ↑/↓/←/→ | Mission Control / App Exposé / Spaces (⌃+arrow) | same |

7. **Keyboard**: the iOS soft keyboard sends text and Return/Backspace. An accessory bar has sticky ⌘ ⌥ ⌃ ⇧, Esc, Tab, arrows and a few common shortcuts (⌘Tab, ⌘Space, ⌘C/V/Z, ⌘W/Q). A hardware keyboard is passed through as mac key codes.
8. **Keep-awake**: while a client is connected, the host holds an IOPM no-idle-display-sleep assertion.
9. **Multi-monitor**: the client lists displays and switches between them.

### v2
Clipboard sync (both ways), QR pairing, adaptive bitrate, HEVC option, wake-on-LAN, resolution match (virtual display), audio, curtain/privacy mode, file transfer, QUIC/UDP transport.

## Architecture

```
iPhone (Client)                                  Mac (Host)
SwiftUI host list ─┐                            ┌─ MenuBarExtra UI
Viewer (AVSampleBufferDisplayLayer) ◀── video ──┤  SCStream → VTCompressionSession
Gestures/keyboard ──── input events ──────────▶ │  CGEvent injector
           RDKit (shared Swift package): framing, crypto, messages, H.264 packetizing, connector
                        TCP (Network.framework), port 47800, Bonjour _rdesktop._tcp
```

### Wire protocol (RDKit)
- **Framing**: `u32 BE length` + body. Body byte 0: `0` = plaintext handshake JSON, `1` = sealed.
- **Handshake** (X25519 + HKDF):
  1. Client → `Hello{v, mode: pair|session, ephemeralKey, nonce, deviceName, deviceID}`
  2. Host → `Hello{v, ephemeralKey, nonce, hostName, hostID}`
  3. Both sides derive keys: `HKDF-SHA256(ikm: ECDH, salt: authSecret, info: "rd1" ‖ SHA256(helloC ‖ helloH))` → 64 bytes, used as the c→h and h→c ChaCha20-Poly1305 keys. The nonce is a per-direction counter.
  4. `authSecret` is the host secret in a session, or `SHA256("rd-pair" ‖ code)` while pairing. Each side's first sealed message proves it holds the key, because a wrong key fails to decrypt. On failure the host sends a plaintext `{error}` and closes.
  - Session traffic has forward secrecy (ephemeral ECDH). A passive sniffer can't recover the pairing code. An active MITM during the 2-minute pairing window could brute-force the code offline. That's acceptable for a personal tool; QR pairing in v2 removes it.
- **Sealed payload**: `u8 type` + data. Type `1` = control JSON (`ControlMessage`), type `2` = video frame (binary).
- **Video frame**: `u8 codec, u8 flags(keyframe), u32 streamGen, u64 ptsMicros, u16 nParamSets, [u16 len, bytes]…, AVCC NAL data`.
- **Control messages**: clientInfo, hostInfo{displays, addresses}, pairResult{hostID, secret, addresses}, startStream{displayID, maxWidth, fps, bitrate}, streamStarted{size, point size}, requestKeyframe, input(InputEvent), ping/pong, error.
- **InputEvent**: pointerAbsolute (normalized 0–1 within the streamed display), pointerRelative (points), button(down/up, clickCount, modifiers), scroll(dx, dy, phase), key(macKeyCode, down, modifiers), text(String).

### Host details
- Non-sandboxed, `LSUIElement`, signed with Apple Development. The signature must stay stable so the TCC grants persist across rebuilds.
- The secret and the hostID live in `~/Library/Application Support/RemoteDesktopHost/` with permissions 0600.
- Cursor position = display origin (points) + normalized × display size. For relative moves the host keeps the position clamped to the display, and button-held moves become `*MouseDragged` events.
- Address list: IPv4 addresses on non-loopback interfaces. The 100.64.0.0/10 range is tagged "tailscale".

### Client details
- iOS 17+, SwiftUI shell with a UIKit viewer (`UIView` backed by `AVSampleBufferDisplayLayer`).
- Info.plist: `NSLocalNetworkUsageDescription`, `NSBonjourServices = [_rfb._tcp, _rdesktop._tcp]`.
- Saved hosts are stored as JSON in UserDefaults, and the secrets are in the Keychain.

## Screen Sharing latency

Screen Sharing keeps one screen request in flight. The phone requests another capture after decoding the last rectangle, so taps and keystrokes sent during the transfer can reach the Mac before the next request. This can reduce the refresh rate on high-latency links. The phone still presents only complete updates. Checking the snapshot generation on the main thread is independent of the pixel-copy lock.

### Large moving backgrounds

An animated lock screen can change nearly every pixel across several displays. After two consecutive updates of at least 512 KiB that each take at least 120 ms to transfer and decode, the iPhone waits 250–750 ms before requesting the next capture. This gives the Mac time to handle input between large writes. The app sends input immediately. Motion or scrolling cancels the pause, and a click shortens it. Typing can extend the gap to a maximum of 1.2 seconds. A smaller or faster update ends the pause automatically.

This works from byte counts and timing. It does not inspect the screen for a login prompt or change any Mac settings. Video and other large animations on a slow link can also refresh less frequently. It cannot interrupt a transfer that is already underway.

### Input and statistics

A tap sends the target coordinates, button press, release and any modifiers together. Drag events are sent as they happen. Keyboard input cancels remaining scroll momentum, and each soft key is sent immediately with its release.

**Input send** measures the most recent click or key write through local network completion. **Next update** measures from the first pending input to the end of the next pixel update that began after it. Neither proves when macOS handled the input. Unrelated screen changes can affect the second number. The statistics store timings only.

Run `cd Packages/RDKit && swift test -c release --filter ProgressiveRFBTests` to check partial decoding and input during a stalled update. The mock server withholds part of the screen until it receives both a click and a key ahead of the next screen request. Actual interaction latency requires a live phone-to-Mac session.

## Non-goals
Windows/Linux hosts, App Store distribution, internet exposure without Tailscale, login-window control in Fast mode (macOS restricts capture and input there; Screen Sharing mode handles it).

## Known limits
- Lid closed with no external display means no screen to capture.
- The phone app has to be in the foreground (iOS suspends it otherwise).
- Developer-signed iOS builds stay valid for 1 year on a paid account.
