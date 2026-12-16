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

Screen Sharing keeps one screen request in flight. The phone requests another capture after decoding the last rectangle, so taps and keystrokes sent during the transfer can reach the Mac before the next request. This can reduce the refresh rate on high-latency links. The phone still presents only complete updates. Checking the snapshot generation on the main thread is independent of the pixel-copy lock.

### Large moving backgrounds

An animated lock screen can change nearly every pixel across several displays. After two consecutive updates of at least 512 KiB that each take at least 120 ms to transfer and decode, the iPhone waits 250–750 ms before requesting the next capture. This gives the Mac time to handle input between large writes. The app sends input immediately. Motion or scrolling cancels the pause, and a click shortens it. Typing can extend the gap to a maximum of 1.2 seconds. A smaller or faster update ends the pause automatically.

This works from byte counts and timing. It does not inspect the screen for a login prompt or change any Mac settings. Video and other large animations on a slow link can also refresh less frequently. It cannot interrupt a transfer that is already underway.

A tap sends the target coordinates, button press, release and any modifiers together. Drag events are sent as they happen. Keyboard input cancels remaining scroll momentum, and each soft key is sent immediately with its release.

**Input send** measures the most recent click or key write through local network completion. **Next update** measures from the first pending input to the end of the next pixel update that began after it. Neither proves when macOS handled the input. Unrelated screen changes can affect the second number. The statistics store timings only.

Run `cd Packages/RDKit && swift test -c release --filter ProgressiveRFBTests` to check partial decoding and input during a stalled update. The mock server withholds part of the screen until it receives both a click and a key ahead of the next screen request. Actual interaction latency requires a live phone-to-Mac session.

## Optional Fast mode with the Mac host
1. Launch the host. Grant **Screen Recording** and **Accessibility** from its menu-bar panel, then relaunch it.
2. In the iPhone app, tap your Mac under *Nearby* and enter the code from **Pair new device**.
3. For Tailscale: once paired, the app remembers the Mac's Tailscale IP and tries it automatically. You can also add a host by its MagicDNS name with **+**.
