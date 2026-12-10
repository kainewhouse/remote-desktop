import Foundation
import Network
import RDKit
import VideoToolbox
import ImageIO

// rdcli — end-to-end test client for the host.
//   rdcli pair <host> <code>          → saves secret to ~/.rdcli/<hostID>.json
//   rdcli stream <host> [seconds]     → connects with saved secret, streams, decodes, prints stats
//   rdcli input <host>                → moves the mouse in a small square (needs Accessibility on host)

struct Saved: Codable { var hostID: String; var hostName: String; var secret: Data; var port: UInt16 }

let args = CommandLine.arguments
func usage() -> Never {
    print("usage: rdcli pair <host> <code> | stream <host> [seconds] | input <host> | vnc <host> <user>")
    exit(2)
}
guard args.count >= 3 else { usage() }
let cmd = args[1]
let hostArg = args[2]
let queue = DispatchQueue(label: "rdcli")
let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".rdcli")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let savedURL = dir.appendingPathComponent("\(hostArg).json")
let deviceID = "rdcli-" + (Host.current().localizedName ?? "mac")

func connect(mode: HandshakeMode, secret: Data, then: @escaping (RDConnection) -> Void) {
    let parts = hostArg.split(separator: ":")
    let port = parts.count > 1 ? UInt16(parts[1])! : RDConstants.defaultPort
    let connector = Connector(queue: queue)
    connector.connect(to: [.host(String(parts[0]), port: port)]) { result in
        switch result {
        case .failure(let e):
            print("connect failed: \(e)"); exit(1)
        case .success(let nw):
            let c = RDConnection(connection: nw, role: .client(mode: mode, authSecret: secret, name: "rdcli", deviceID: deviceID), queue: queue)
            c.onClose = { err in print("closed: \(err.map { "\($0.localizedDescription)" } ?? "ok")"); exit(err == nil ? 0 : 1) }
            c.onEstablished = { hello in
                print("established with \(hello.name) [\(hello.id)] via \(nw.endpoint)")
                c.send(.clientInfo(ClientInfo(deviceID: deviceID, deviceName: "rdcli", appVersion: "0.1")))
                then(c)
            }
            c.start()
            withExtendedLifetime(connector) {}
        }
    }
}

switch cmd {
case "pair":
    guard args.count >= 4 else { usage() }
    connect(mode: .pair, secret: PairingSecret.fromCode(args[3])) { c in
        c.onControl = { msg in
            if case .pairResult(let r) = msg {
                let s = Saved(hostID: r.hostID, hostName: r.hostName, secret: r.secret, port: r.port)
                try! JSONEncoder().encode(s).write(to: savedURL)
                print("paired with \(r.hostName); addresses: \(r.addresses.map { "\($0.host)(\($0.kind.rawValue))" })")
                exit(0)
            } else if case .error(let e) = msg { print("error: \(e)"); exit(1) }
        }
    }

case "stream", "input":
    guard let data = try? Data(contentsOf: savedURL), let saved = try? JSONDecoder().decode(Saved.self, from: data) else {
        print("not paired with \(hostArg); run: rdcli pair \(hostArg) <code>"); exit(1)
    }
    let seconds = args.count >= 4 ? Double(args[3]) ?? 5 : 5
    var frames = 0, keyframes = 0, bytes = 0, decoded = 0, decodeErrors = 0
    var format: CMVideoFormatDescription?
    var session: VTDecompressionSession?
    var rtts: [Double] = []
    let t0 = Date()
    connect(mode: .session, secret: saved.secret) { c in
        c.onControl = { msg in
            switch msg {
            case .hostInfo(let info):
                print("host: \(info.hostName) displays=\(info.displays.map { "\($0.name) \($0.pixelWidth)x\($0.pixelHeight)" }) screenRec=\(info.screenRecordingGranted) ax=\(info.accessibilityGranted)")
                if cmd == "stream" { c.send(.startStream(.balanced)) }
                else {
                    var step = 0
                    let moves: [(Double, Double)] = [(100, 0), (0, 100), (-100, 0), (0, -100)]
                    DispatchQueue.main.async { Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { t in
                        let m = moves[step % 4]; step += 1
                        c.send(.input(.pointerRelative(dx: m.0, dy: m.1)))
                        if step >= 8 { t.invalidate(); print("sent 8 relative moves"); exit(0) }
                    } }
                }
            case .streamStarted(let s):
                print("stream gen=\(s.generation) \(s.encodedWidth)x\(s.encodedHeight) display=\(s.display.name)")
            case .pong(let t):
                rtts.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
            case .error(let e):
                print("host error: \(e)")
            default: break
            }
        }
        c.onVideo = { f in
            frames += 1; bytes += f.data.count
            if f.isKeyframe {
                keyframes += 1
                if let fmt = f.makeFormatDescription(), format == nil || !CMFormatDescriptionEqual(fmt, otherFormatDescription: format!) {
                    format = fmt
                    session = nil
                    var s: VTDecompressionSession?
                    VTDecompressionSessionCreate(allocator: nil, formatDescription: fmt, decoderSpecification: nil, imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &s)
                    session = s
                }
            }
            guard let fmt = format, let s = session, let sb = f.makeSampleBuffer(format: fmt) else { return }
            let st = VTDecompressionSessionDecodeFrame(s, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
                if status == noErr && image != nil { decoded += 1 } else { decodeErrors += 1 }
            }
            if st != noErr { decodeErrors += 1 }
        }
        DispatchQueue.main.async { Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            c.send(.ping(DispatchTime.now().uptimeNanoseconds))
        } }
        if cmd == "stream" {
            queue.asyncAfter(deadline: .now() + seconds) {
                let el = Date().timeIntervalSince(t0)
                let avgRtt = rtts.isEmpty ? 0 : rtts.reduce(0, +) / Double(rtts.count)
                print(String(format: "frames=%d (key=%d) decoded=%d errors=%d fps=%.1f kbps=%.0f rtt=%.1fms", frames, keyframes, decoded, decodeErrors, Double(frames) / el, Double(bytes) * 8 / el / 1000, avgRtt))
                exit(frames > 0 && decodeErrors == 0 ? 0 : 1)
            }
        }
    }
case "vnc":
    // rdcli vnc <host> <username>  (password prompted; or RD_VNC_PASSWORD)
    guard args.count >= 4 else { usage() }
    let user = args[3]
    let pass = ProcessInfo.processInfo.environment["RD_VNC_PASSWORD"] ?? String(cString: getpass("Mac password for \(user): "))
    let client = RFBClient(connection: NWConnection(to: .host(hostArg, port: RDConstants.screenSharingPort), using: .tcp))
    let start = Date()
    client.onClose = { e in print("closed: \(e.map { "\($0)" } ?? "ok")") }
    Task {
        do {
            let info = try await client.connect(username: user, password: pass)
            print("logged in: \(info.name) \(info.width)x\(info.height) server=\(info.version) in \(String(format: "%.2f", Date().timeIntervalSince(start)))s")
            try await Task.sleep(nanoseconds: 4_000_000_000)
            let el = Date().timeIntervalSince(start)
            print(String(format: "updates=%d (%.1f/s) received=%.1f MB", client.updatesReceived, Double(client.updatesReceived) / el, Double(client.bytesReceived) / 1e6))
            if let img = client.framebuffer.makeImage(), let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: "/tmp/rdcli-vnc.png") as CFURL, "public.png" as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, img, nil); CGImageDestinationFinalize(dest)
                print("saved /tmp/rdcli-vnc.png")
            }
            client.close(); exit(0)
        } catch { print("failed: \(error.localizedDescription)"); exit(1) }
    }
default:
    usage()
}

RunLoop.main.run()
