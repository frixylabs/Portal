import Foundation
import Network
import IOKit.pwr_mgt
import CoreGraphics
import PortalKit

/// One connected iPhone: streams video and sound to it, applies its input,
/// and serves its other requests (files, clipboard, actions).
final class Session {
    let connection: NWConnection
    private let injector: InputInjector
    private var streamer: Streamer?
    private var reader: FramedReader?
    private let queue = DispatchQueue(label: "portal.session", qos: .userInteractive)
    private let lock = NSLock()
    private var inFlight = 0
    private var awake: IOPMAssertionID = 0
    private var startGeneration = 0
    private var config: Streamer.Config?
    private var windowTimer: DispatchSourceTimer?
    private var incoming: [UInt32: IncomingFile] = [:]
    private var nextFileID: UInt32 = 1
    private var clipboard: ClipboardWatcher?
    private(set) var deviceName: String?
    var onEnd: (Session) -> Void = { _ in }
    var onReady: (Session) -> Void = { _ in }
    var onState: (String) -> Void = { _ in }
    /// First config from a phone: it's now really using the Mac.
    var onIdentified: (Session, String) -> Void = { _, _ in }
    var onFileReceived: (URL) -> Void = { _ in }

    init(_ connection: NWConnection, injector: InputInjector) {
        self.connection = connection
        self.injector = injector
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                // Only reached after a successful TLS handshake with the shared key.
                self.onReady(self)
                self.reader = FramedReader(self.connection, onMessage: { [weak self] in self?.receive($0, $1) },
                                           onClose: { [weak self] _ in self?.end() })
                self.reader?.start()
                DispatchQueue.main.async { self.startClipboard() }
            case .failed, .cancelled: self.end()
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private var ended = false
    func end() {
        queue.async { [self] in
            guard !ended else { return }
            ended = true
            streamer?.stop(); streamer = nil
            windowTimer?.cancel(); windowTimer = nil
            incoming.values.forEach { $0.close() }; incoming.removeAll()
            DispatchQueue.main.async {
                self.injector.releaseAll()
                self.clipboard?.stop()
                Curtain.set(false)   // never leave the Mac blacked out
            }
            if awake != 0 { IOPMAssertionRelease(awake); awake = 0 }
            connection.cancel()
            onEnd(self)
        }
    }

    @MainActor private func startClipboard() {
        let w = ClipboardWatcher()
        w.onChange = { [weak self] text in self?.send(Control.clipboard(text).encoded()) }
        w.start()
        clipboard = w
    }

    private func receive(_ type: WireType, _ body: Data) {
        switch type {
        case .control:
            guard let c = Control.decode(body) else { return }
            handle(c)
        case .file:
            guard let chunk = FileChunk(body) else { return }
            receiveFile(chunk)
        default: break
        }
    }

    private func handle(_ c: Control) {
        switch c {
        case let .config(quality, fps, audio, target, device):
            if deviceName == nil { deviceName = device; onIdentified(self, device) }
            restart(.init(quality: quality, fps: min(max(fps, 15), 120), audio: audio, target: target))
        case let .ping(t): send(Control.pong(t: t).encoded())
        case .keyframe: streamer?.requestKeyframe()
        case let .action(a): DispatchQueue.main.async { QuickActions.run(a) }
        case let .curtain(on):
            let s = streamer
            Task { @MainActor in
                Curtain.set(on)
                try? await Task.sleep(for: .milliseconds(150))
                await s?.refreshExclusions()
            }
        case let .openApp(name): DispatchQueue.main.async { QuickActions.open(app: name) }
        case .listApps: send(Control.apps(QuickActions.installedApps()).encoded())
        case .listWindows:
            Task { let w = await Streamer.windows(); self.send(Control.windows(w).encoded()) }
        case let .listDir(path): send(Control.dir(path: path, entries: MacFiles.list(path)).encoded())
        case let .fetch(path): sendFile(path)
        case let .clipboard(text): DispatchQueue.main.async { self.clipboard?.set(text) }
        default: DispatchQueue.main.async { self.injector.handle(c) }
        }
    }

    // MARK: Streaming

    private func restart(_ config: Streamer.Config) {
        self.config = config
        streamer?.stop()
        windowTimer?.cancel(); windowTimer = nil
        startGeneration += 1
        let gen = startGeneration
        let s = Streamer()
        s.canSend = { [weak self] in
            guard let self else { return false }
            self.lock.lock(); defer { self.lock.unlock() }
            return self.inFlight < 2
        }
        s.onPacket = { [weak self] p in self?.send(p.encoded(), counted: true) }
        s.onAudio = { [weak self] pcm in self?.send(frame(.audio, pcm)) }
        s.onError = { [weak self] e in self?.onState("Capture stopped: \(e.localizedDescription)"); self?.end() }
        streamer = s
        injector.area = { [weak s] in s?.captureRect ?? CGDisplayBounds(CGMainDisplayID()) }
        if awake == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn), "Portal is streaming" as CFString, &awake)
        }
        Task {
            do {
                try await s.start(config)
                let displays = await Streamer.displays()
                queue.async { [self] in
                    guard gen == startGeneration else { return }
                    send(Control.hello(name: Host.current().localizedName ?? "Mac", width: s.width, height: s.height, fps: config.fps,
                                       remote: tailscaleAddress(), displays: displays, target: s.target).encoded())
                    onState("Streaming \(s.width)×\(s.height) @ \(config.fps) fps")
                    if s.windowID != nil { watchWindow(s, gen) }
                }
            } catch {
                send(Control.denied(reason: error.localizedDescription).encoded())
                onState("Can't capture: \(error.localizedDescription)")
            }
        }
    }

    /// Follows a streamed window as it moves; restarts if it's resized or closed.
    private func watchWindow(_ s: Streamer, _ gen: Int) {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self, weak s] in
            guard let self, let s, gen == self.startGeneration, let config = self.config else { return }
            if s.refreshWindowFrame() != nil { self.restart(config) }
        }
        t.resume()
        windowTimer = t
    }

    // MARK: Files

    private func receiveFile(_ chunk: FileChunk) {
        if chunk.offset == 0 { incoming[chunk.id]?.close(); incoming[chunk.id] = IncomingFile(name: chunk.name) }
        guard let f = incoming[chunk.id] else { return }
        f.write(chunk.data)
        if chunk.isLast {
            f.close(); incoming[chunk.id] = nil
            send(Control.notice("Saved “\(f.url.lastPathComponent)” to Downloads › From iPhone on your Mac").encoded())
            onFileReceived(f.url)
        }
    }

    /// Streams a file to the phone one chunk at a time, each after the last
    /// one has left, so it never crowds out the video.
    private func sendFile(_ relative: String) {
        guard let url = MacFiles.resolve(relative), let h = try? FileHandle(forReadingFrom: url),
              let total = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value else {
            send(Control.notice("Couldn't open that file.").encoded()); return
        }
        let id = nextFileID; nextFileID += 1
        let name = url.lastPathComponent
        func next(_ offset: UInt64) {
            guard !ended else { try? h.close(); return }
            let data = (try? h.read(upToCount: FileChunk.size)) ?? Data()
            let chunk = FileChunk(id: id, name: name, total: total, offset: offset, data: data)
            connection.send(content: chunk.encoded(), completion: .contentProcessed { [weak self] _ in
                guard let self else { return }
                if chunk.isLast || data.isEmpty { try? h.close() } else { self.queue.async { next(offset + UInt64(data.count)) } }
            })
        }
        next(0)
    }

    private func send(_ data: Data, counted: Bool = false) {
        if counted { lock.lock(); inFlight += 1; lock.unlock() }
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            guard counted, let self else { return }
            self.lock.lock(); self.inFlight -= 1; self.lock.unlock()
        })
    }
}

/// Listens on the local network (and peer-to-peer Wi-Fi) for the paired iPhone.
final class Server {
    private var listener: NWListener?
    private(set) var session: Session?
    /// Connections still doing the TLS handshake. Held strongly here: nothing
    /// else owns them until they prove the key and become `session`.
    private var pending: [ObjectIdentifier: Session] = [:]
    let injector = InputInjector()
    var onChange: (String, Bool) -> Void = { _, _ in }
    var onPhone: (String) -> Void = { _ in }
    var onFileReceived: (URL) -> Void = { _ in }

    func start(_ pairing: Pairing, port: UInt16 = portalPort, advertise: Bool = true) {
        stop()
        do {
            let l = try NWListener(using: portalParameters(pairing), on: NWEndpoint.Port(rawValue: port)!)
            let txt = NWTXTRecord(["id": pairing.hostID])
            if advertise { l.service = NWListener.Service(name: pairing.name, type: portalServiceType, txtRecord: txt) }
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self] st in
                switch st {
                case .ready: self?.report("Waiting for your iPhone", connected: false)
                case let .failed(e): self?.report("Network error: \(e.localizedDescription)", connected: false)
                default: break
                }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            report("Couldn't listen: \(error.localizedDescription)", connected: false)
        }
    }

    func stop() {
        session?.end(); session = nil
        pending.values.forEach { $0.end() }; pending.removeAll()
        listener?.cancel(); listener = nil
    }

    func disconnect() { session?.end() }

    private func accept(_ c: NWConnection) {
        let s = Session(c, injector: injector)
        let id = ObjectIdentifier(s)
        pending[id] = s
        s.onReady = { [weak self] ready in
            DispatchQueue.main.async {
                guard let self else { return }
                self.pending[id] = nil
                // A reconnecting phone replaces the old session, but only once it has proven the key.
                if let old = self.session, old !== ready { old.end() }
                self.session = ready
                self.report("iPhone connected", connected: true)
            }
        }
        s.onEnd = { [weak self] ended in
            DispatchQueue.main.async {
                guard let self else { return }
                self.pending[id] = nil
                guard self.session === ended else { return }
                self.session = nil
                self.report("Waiting for your iPhone", connected: false)
            }
        }
        s.onState = { [weak self] msg in DispatchQueue.main.async { self?.report(msg, connected: true) } }
        s.onIdentified = { [weak self] _, device in DispatchQueue.main.async { self?.onPhone(device) } }
        s.onFileReceived = { [weak self] url in DispatchQueue.main.async { self?.onFileReceived(url) } }
        s.start()
        // Drop anything that hasn't completed the handshake in time (wrong key, scanners).
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            if let stale = self?.pending.removeValue(forKey: id) { stale.end() }
        }
    }

    private func report(_ s: String, connected: Bool) { onChange(s, connected) }
}

/// The Mac's Tailscale IPv4 address (100.64.0.0/10), if Tailscale is running.
func tailscaleAddress() -> String? {
    var ifs: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifs) == 0, let first = ifs else { return nil }
    defer { freeifaddrs(ifs) }
    for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
        guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
        let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr.bigEndian }
        if addr >> 22 == (100 << 2 | 1) {   // 100.64.0.0/10
            return "\(addr >> 24).\((addr >> 16) & 0xff).\((addr >> 8) & 0xff).\(addr & 0xff)"
        }
    }
    return nil
}
