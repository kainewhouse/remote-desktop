# remote-desktop

Control your Mac from your iPhone over Wi‑Fi or Tailscale. Personal replacement for DualMac.

- `Host/`: the macOS menu-bar app (ScreenCaptureKit → H.264 → encrypted TCP, CGEvent input)
- `Client/`: the iOS app "Desktop"
- `Packages/RDKit/`: the shared protocol, plus `rdcli`, a test client

See [docs/SPEC.md](docs/SPEC.md) and [docs/PLAN.md](docs/PLAN.md).

## Build
```sh
make test     # RDKit unit + loopback tests
make host     # build host → /Applications, launch
make ios      # build, install & launch on the paired iPhone
```

## Screen Sharing with your Mac login

Enable Screen Sharing in macOS System Settings → General → Sharing. In Desktop on iPhone, select a nearby Mac or tap **+** and enter its Tailscale address. This mode uses TCP 5900 and needs no companion app. Use a trusted LAN or Tailscale. Keep port 5900 off the public internet.

Under **Settings → Screen Sharing → Color**, Automatic requests 16-bit color (RGB565) on detected Tailscale or cellular paths and full color on other paths. Reduced uses less bandwidth at native resolution, with some color banding. Select Full and reconnect if you see color issues. The Fast mode quality setting only affects the optional companion app.

To compare modes, enable **Show stats**, then scroll the same document on the same connection. Check the path, color depth, updates per second, and Mbps. “Last update” measures time from the update header through decoding its last rectangle. It excludes idle time, input transit and display time. Test cursor movement during scrolling as well as full-window changes.

The phone requests a redraw when an update finishes. The decoder can work incrementally, but showing partial rows during a two-finger scroll can cause visible tearing. Screen requests overlap scrolling. For 450 ms after a key event the client finishes reading the current update before requesting another capture, giving key events priority. Keyboard input cancels remaining scroll momentum. The app writes each soft-key press and release together immediately, without waiting for another character.

**Key send** measures time from input submission to completion in the local network stack. **Next update** measures from the first pending key to the end of the next pixel update that began after it. Neither proves when macOS handled the key. Other changes on screen can affect the second number. The statistics store timings only.

Run `cd Packages/RDKit && swift test -c release --filter ProgressiveRFBTests` to check partial decoding and typing during a stalled update. The mock server withholds part of a screen update until it receives the key. The test measures protocol delivery on the test machine. Actual keyboard latency requires a live phone-to-Mac session.

## Optional Fast mode with the Mac host
1. Launch the host. Grant **Screen Recording** and **Accessibility** from its menu-bar panel, then relaunch it.
2. In the iPhone app, tap your Mac under *Nearby* and enter the code from **Pair new device**.
3. For Tailscale: once paired, the app remembers the Mac's Tailscale IP and tries it automatically. You can also add a host by its MagicDNS name with **+**.
