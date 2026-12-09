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

## First run
1. Launch the host. Grant **Screen Recording** and **Accessibility** from its menu-bar panel, then relaunch it.
2. In the iPhone app, tap your Mac under *Nearby* and enter the code from **Pair new device**.
3. For Tailscale: once paired, the app remembers the Mac's Tailscale IP and tries it automatically. You can also add a host by its MagicDNS name with **+**.
