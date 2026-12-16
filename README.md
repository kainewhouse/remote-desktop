<img src="Client/Assets.xcassets/AppIcon.appiconset/icon-1024.png" width="96" alt="App icon: a blue screen outline with a white pointer">

# Remote Desktop

Control your Mac from your iPhone, over Wi‑Fi or [Tailscale](https://tailscale.com). It's a native Swift app with no accounts, cloud service or subscription.

There are two ways to connect:

| | Screen Sharing (default) | Fast mode (optional) |
|---|---|---|
| On the Mac | Turn on Screen Sharing; nothing to install | Run the menu-bar host app from this repo |
| Sign in with | Your Mac username and password | A one-time 6-digit pairing code |
| Works at the lock screen | Yes | No |
| Video | VNC (ZRLE, Hextile, CopyRect, Raw) | Hardware H.264 |
| Encrypted | Login only | Everything |

This is a personal project and isn't on the App Store, so you build and sign it yourself.

## Controls

| Gesture | Action |
|---|---|
| Tap | Click |
| Long-press, then drag | Drag or select |
| Two-finger tap | Right click |
| Two-finger drag | Scroll |
| Pinch | Zoom the view (two-finger double tap resets) |
| Three-finger tap | Middle click |
| Three-finger swipe | Mission Control and Spaces |

One finger works as a trackpad or as direct touch. The on-screen keyboard adds a bar with modifiers, Esc, Tab, arrows and common shortcuts. Hardware keyboards work too.

## Build

You need a Mac with macOS 14 or later, Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), and an iPhone on iOS 17 or later that's paired with Xcode.

1. Copy `Config/Local.example.xcconfig` to `Config/Local.xcconfig`, then fill in your Apple team ID and a bundle ID prefix. Git ignores that file.
2. Connect and unlock your iPhone, then run `make ios`.

| Command | What it does |
|---|---|
| `make ios` | Build, install and launch on your iPhone |
| `make host` | Build the Fast mode host, install it to `/Applications` and launch it |
| `make test` | Run the unit and loopback tests |
| `make ios-sim` | Build for the Simulator, without signing |
| `make cli` | Build `rdcli`, a command-line test client |

## Connect

### Screen Sharing

1. On the Mac, turn on **System Settings → General → Sharing → Screen Sharing**.
2. In the app, tap your Mac under *Nearby*, or tap **+** and enter its address.
3. Sign in with your Mac username and password. If you choose to remember the password, it's saved in the iPhone's Keychain.

> [!IMPORTANT]
> Screen Sharing mode encrypts your login, but not the screen or what you type. Use it over Tailscale or on a network you trust, and never expose port 5900 to the internet.

### Fast mode

1. Run `make host`. Grant **Screen Recording** and **Accessibility** from its menu-bar panel, then relaunch it.
2. Click **Pair new device** on the Mac, then tap the Mac in the iPhone app and enter the code.

After pairing, the app remembers the Mac's Tailscale address and tries it automatically.

## If it feels slow

- **Color:** under **Settings → Screen Sharing**, Automatic uses 16-bit color over Tailscale and cellular, and Reduced always does. Resolution stays the same.
- **Animated lock screens:** these can redraw every pixel on every display. When large updates are slow to arrive, the app spaces out its screen requests to leave room for taps and keys. The picture refreshes less often while that happens.
- **Show stats:** this displays the connection path, update rate and input timings.

[The design notes](docs/SPEC.md#screen-sharing-latency) explain the latency work in detail.

## Layout

```
Client/           iOS app (SwiftUI, with a UIKit viewer)
Host/             macOS menu-bar host for Fast mode
Packages/RDKit/   Shared Swift package: VNC client, Fast mode protocol, tests, rdcli
Config/           Signing settings
docs/SPEC.md      Design and protocol notes
project.yml       XcodeGen recipe for RemoteDesktop.xcodeproj
```

## License

[MIT](LICENSE)
