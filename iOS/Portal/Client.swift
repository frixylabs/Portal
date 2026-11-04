import Foundation
import Network
import AVFoundation
import CoreMedia
import Observation
import UIKit
import PortalKit

/// Finds the paired Mac, holds the encrypted connection, and feeds the
/// hardware decoder. Frames are shown the instant they arrive (no jitter
/// buffer): that's what keeps it feeling local.
@Observable @MainActor
final class Client {
    enum Phase: Equatable { case idle, searching, connecting, live, failed(String) }

    var phase: Phase = .idle
    var hostName: String
    var streamSize = CGSize(width: 16, height: 10)
    var fps = 0
    var mbps = 0.0
    var pingMs: Int?
    var quality: Quality { didSet { save(); sendConfig() } }
    var frameRate: Int { didSet { save(); sendConfig() } }
    var manualHost: String { didSet { save() } }
    /// Learned from the Mac while on home Wi-Fi; used automatically elsewhere.
    var awayHost: String? { didSet { UserDefaults.standard.set(awayHost, forKey: "away-\(pairing.hostID)") } }
    var route: String = ""
    var soundOn: Bool { didSet { UserDefaults.standard.set(soundOn, forKey: "sound"); sendConfig(); if !soundOn { audio.stop() } } }
    var syncClipboard: Bool { didSet { UserDefaults.standard.set(syncClipboard, forKey: "syncClipboard") } }
    var target: Target = .display(0) { didSet { if target != oldValue { sendConfig() } } }
    /// What the Mac says it's actually showing (display 0 resolved to a real ID).
    var streaming: Target = .display(0)
    var displays: [DisplayInfo] = []
    var windows: [WindowInfo] = []
    var apps: [String] = []
    var curtainOn = false { didSet { if curtainOn != oldValue { send(.curtain(curtainOn)) } } }
    var notice: String?
    /// A file transfer in progress: name, fraction done, true when sending to the Mac.
    var transfer: (name: String, progress: Double, upload: Bool)?
    /// A file that arrived from the Mac, ready to share or save.
    var receivedFile: URL?
    var dirPath = ""
    var dirEntries: [DirEntry] = []
    var dirLoading = false

    let pairing: Pairing
    @ObservationIgnored let screen = RemoteScreenView()
    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var connection: NWConnection?
    @ObservationIgnored private var reader: FramedReader?
    // Touched only on the network queue (the reader delivers there serially).
    @ObservationIgnored nonisolated(unsafe) private var format: CMVideoFormatDescription?
    @ObservationIgnored nonisolated(unsafe) private var lastKeyRequest = 0.0
    @ObservationIgnored nonisolated(unsafe) private let renderer: AVSampleBufferVideoRenderer
    @ObservationIgnored private var statTimer: Timer?
    @ObservationIgnored private var searchTimeout: Task<Void, Never>?
    @ObservationIgnored private var frameCount = 0
    @ObservationIgnored private var byteCount = 0
    @ObservationIgnored private let net = DispatchQueue(label: "portal.net", qos: .userInteractive)
    @ObservationIgnored nonisolated(unsafe) private let audio = AudioPlayer()
    @ObservationIgnored nonisolated(unsafe) private var soundEnabled = true
    // Files arriving from the Mac; touched only on the network queue.
    @ObservationIgnored nonisolated(unsafe) private var downloads: [UInt32: (handle: FileHandle, url: URL)] = [:]
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    @ObservationIgnored private var nextFileID: UInt32 = 1

    init(pairing: Pairing) {
        self.pairing = pairing
        hostName = pairing.name
        let d = UserDefaults.standard
        quality = Quality(rawValue: d.string(forKey: "quality") ?? "") ?? .balanced
        frameRate = d.integer(forKey: "fps") == 0 ? 60 : d.integer(forKey: "fps")
        manualHost = d.string(forKey: "manualHost") ?? ""
        awayHost = d.string(forKey: "away-\(pairing.hostID)") ?? pairing.remote
        let sound = d.object(forKey: "sound") as? Bool ?? true
        soundOn = sound
        syncClipboard = d.object(forKey: "syncClipboard") as? Bool ?? true
        soundEnabled = sound
        renderer = screen.renderer
        screen.send = { [weak self] c in self?.send(c) }
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(quality.rawValue, forKey: "quality"); d.set(frameRate, forKey: "fps"); d.set(manualHost, forKey: "manualHost")
    }

    // MARK: Connect

    /// Order: an address you typed → your Mac on this Wi-Fi (Bonjour, also
    /// peer-to-peer) → your Mac's Tailscale address if Wi-Fi search comes up empty.
    func connect() {
        disconnect()
        let host = manualHost.trimmingCharacters(in: .whitespaces)
        if !host.isEmpty { return openHost(host, route: "Custom address") }
        phase = .searching
        let params = NWParameters()
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: portalServiceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let id = self?.pairing.hostID
            guard let match = results.first(where: {
                if case let .bonjour(txt) = $0.metadata { return txt["id"] == id }
                return false
            }) else { return }
            Task { @MainActor in
                guard let self, self.phase == .searching else { return }
                self.browser?.cancel(); self.browser = nil
                self.route = "Same Wi-Fi"
                self.open(match.endpoint)
            }
        }
        b.stateUpdateHandler = { [weak self] st in
            // No local-network permission yet: go straight to the away route if we have one.
            if case .waiting = st { Task { @MainActor in self?.searchFailed() } }
            if case .failed = st { Task { @MainActor in self?.searchFailed() } }
        }
        b.start(queue: net)
        browser = b
        searchTimeout = Task { [weak self] in
            // Bonjour answers in well under a second at home; don't make away use wait long.
            try? await Task.sleep(for: .seconds(self?.awayHost == nil ? 8 : 2))
            guard let self, !Task.isCancelled else { return }
            self.searchFailed()
        }
    }

    private func searchFailed() {
        guard phase == .searching else { return }
        browser?.cancel(); browser = nil
        if let away = awayHost {
            openHost(away, route: "Away (Tailscale)")
        } else {
            fail("Couldn't find \(hostName). Make sure Portal Host is running and you're on the same Wi-Fi. To connect from anywhere, set up Tailscale (see Settings).")
        }
    }

    private func openHost(_ host: String, route: String) {
        self.route = route
        let parts = host.split(separator: ":")
        let port = parts.count > 1 ? UInt16(parts[1]) ?? portalPort : portalPort
        open(.hostPort(host: .init(String(parts[0])), port: .init(rawValue: port)!))
    }

    private func open(_ endpoint: NWEndpoint) {
        phase = .connecting
        let c = NWConnection(to: endpoint, using: portalParameters(pairing))
        c.stateUpdateHandler = { [weak self] st in
            Task { @MainActor in
                guard let self, self.connection === c else { return }
                switch st {
                case .ready: self.ready(c)
                case let .failed(e): self.giveUp(Self.describe(e))
                case let .waiting(e): self.giveUp(Self.describe(e))
                case .cancelled: if self.phase == .live { self.phase = .idle }
                default: break
                }
            }
        }
        connection = c
        c.start(queue: net)
        // The handshake or the Mac's first frame never arriving shouldn't leave you staring at a spinner.
        // A Mac found nearby answers almost instantly, so that attempt gets less time.
        let limit: Double = route == "Same Wi-Fi" ? 5 : 15
        searchTimeout?.cancel()
        searchTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            guard let self, !Task.isCancelled, self.connection === c, self.phase == .connecting else { return }
            self.giveUp("\(self.hostName) didn't respond. Make sure Portal Host is running (and up to date) on your Mac, then try again.")
        }
    }

    /// Networks like college or hotel Wi-Fi let you *see* the Mac but block
    /// talking to it. When the nearby route fails, try Tailscale before giving up.
    private func giveUp(_ message: String) {
        if route == "Same Wi-Fi", let away = awayHost {
            let old = connection
            connection = nil
            old?.cancel()
            openHost(away, route: "Away (Tailscale)")
        } else {
            fail(message)
        }
    }

    private static func describe(_ e: NWError) -> String {
        if case .tls = e { return "The Mac rejected the key. Pair again (scan the QR code)." }
        if case .posix(.ETIMEDOUT) = e { return "Your Mac didn't answer. Is it awake, with Portal Host and Tailscale running?" }
        return "Connection lost (\(e.localizedDescription))."
    }

    private func ready(_ c: NWConnection) {
        net.async { self.format = nil }
        let r = FramedReader(c, onMessage: { [weak self] t, d in self?.receive(t, d) },
                             onClose: { [weak self] _ in Task { @MainActor in
                                 guard let self, self.connection === c else { return }
                                 self.fail("Disconnected from \(self.hostName).")
                             } })
        reader = r
        r.start()
        sendConfig()
        statTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    func disconnect() {
        searchTimeout?.cancel()
        browser?.cancel(); browser = nil
        let c = connection
        connection = nil
        c?.cancel()
        reader = nil
        statTimer?.invalidate(); statTimer = nil
        screen.releaseButtons()
        audio.stop()
        phase = .idle
        pingMs = nil
        curtainOn = false   // the Mac lifts the curtain itself when we go
        transfer = nil
        net.async { self.downloads.values.forEach { try? $0.handle.close() }; self.downloads.removeAll() }
    }

    private func fail(_ msg: String) {
        disconnect()
        phase = .failed(msg)
    }

    // MARK: Messages

    nonisolated func send(_ c: Control) {
        let data = c.encoded()
        Task { @MainActor in self.connection?.send(content: data, completion: .idempotent) }
    }

    private func sendConfig() {
        soundEnabled = soundOn
        guard connection != nil else { return }
        send(.config(quality: quality, fps: frameRate, audio: soundOn, target: target, device: UIDevice.current.name))
    }

    func show(_ message: String) {
        notice = message
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    // MARK: Requests

    func refreshWindows() { send(.listWindows) }
    func refreshApps() { if apps.isEmpty { send(.listApps) } }
    func run(_ a: QuickAction) { send(.action(a)) }
    func openApp(_ name: String) { send(.openApp(name)); show("Opening \(name)…") }

    func browse(_ path: String) {
        dirPath = path; dirLoading = true
        send(.listDir(path))
    }

    func fetch(_ name: String) {
        send(.fetch(dirPath.isEmpty ? name : dirPath + "/" + name))
        transfer = (name, 0, false)
    }

    func sendClipboardToMac() {
        // Reading triggers iOS's "Allow Paste" prompt (choose "Allow" in Settings › Portal to skip it).
        guard let s = UIPasteboard.general.string, !s.isEmpty else { show("Your iPhone clipboard has no text."); return }
        send(.clipboard(s))
        show("Copied to your Mac's clipboard")
    }

    /// Sends a file in chunks, each after the previous one has left, so the
    /// picture keeps flowing while big files go across.
    func upload(_ data: Data, name: String) async {
        guard let c = connection else { show("Not connected."); return }
        let id = nextFileID; nextFileID += 1
        let total = UInt64(data.count)
        transfer = (name, 0, true)
        var offset = 0
        repeat {
            let end = min(offset + FileChunk.size, data.count)
            let chunk = FileChunk(id: id, name: name, total: total, offset: UInt64(offset), data: data.subdata(in: offset..<end))
            let ok: Bool = await withCheckedContinuation { cont in
                c.send(content: chunk.encoded(), completion: .contentProcessed { cont.resume(returning: $0 == nil) })
            }
            guard ok, connection === c else { transfer = nil; show("Sending “\(name)” failed."); return }
            offset = end
            transfer = (name, total == 0 ? 1 : Double(offset) / Double(total), true)
        } while offset < data.count
        transfer = nil
    }

    private func tick() {
        fps = frameCount; mbps = Double(byteCount) * 8 / 1_000_000
        frameCount = 0; byteCount = 0
        send(.ping(t: CACurrentMediaTime()))
    }

    /// Runs on the network queue so frames never wait for the main thread.
    nonisolated private func receive(_ type: WireType, _ body: Data) {
        switch type {
        case .video:
            guard let p = VideoPacket(body) else { return }
            decode(p, size: body.count)
        case .control:
            guard let c = Control.decode(body) else { return }
            Task { @MainActor in self.handle(c) }
        case .audio:
            if soundEnabled { audio.play(body) }
        case .file:
            if let chunk = FileChunk(body) { receiveFile(chunk) }
        }
    }

    nonisolated private func receiveFile(_ chunk: FileChunk) {
        if chunk.offset == 0 {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("From Mac-\(chunk.id)-\(UUID().uuidString.prefix(6))", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(safeFileName(chunk.name))
            FileManager.default.createFile(atPath: url.path, contents: nil)
            if let h = try? FileHandle(forWritingTo: url) { downloads[chunk.id] = (h, url) }
        }
        guard let d = downloads[chunk.id] else { return }
        try? d.handle.write(contentsOf: chunk.data)
        let progress = chunk.total == 0 ? 1 : Double(chunk.offset + UInt64(chunk.data.count)) / Double(chunk.total)
        if chunk.isLast {
            try? d.handle.close(); downloads[chunk.id] = nil
            Task { @MainActor in self.transfer = nil; self.receivedFile = d.url }
        } else {
            Task { @MainActor in self.transfer = (chunk.name, progress, false) }
        }
    }

    private func handle(_ c: Control) {
        switch c {
        case let .hello(name, w, h, _, remote, displays, target):
            hostName = name
            if let remote { awayHost = remote }
            self.displays = displays
            streaming = target
            streamSize = CGSize(width: w, height: h)
            screen.streamSize = streamSize
            phase = .live
        case let .pong(t): pingMs = Int((CACurrentMediaTime() - t) * 1000)
        case let .denied(reason):
            if case .window = target { target = .display(0); show("Couldn't show that window: \(reason)") }
            else { fail("The Mac can't share its screen: \(reason)") }
        case let .clipboard(text):
            if syncClipboard { UIPasteboard.general.string = text; show("Mac clipboard copied to iPhone") }
        case let .apps(list): apps = list
        case let .windows(list): windows = list
        case let .dir(path, entries): if path == dirPath { dirEntries = entries; dirLoading = false }
        case let .notice(text): show(text)
        default: break
        }
    }

    nonisolated private func decode(_ p: VideoPacket, size: Int) {
        Task { @MainActor in self.frameCount += 1; self.byteCount += size }
        if !p.parameterSets.isEmpty { format = Self.makeFormat(p.parameterSets) }
        guard let fmt = format else { askKeyframe(); return }

        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            if !p.keyframe { askKeyframe(); return }
        }
        guard let sb = Self.makeSample(p.sample, fmt) else { return }
        renderer.enqueue(sb)
    }

    nonisolated private func askKeyframe() {
        let now = CACurrentMediaTime()
        guard now - lastKeyRequest > 0.5 else { return }
        lastKeyRequest = now
        send(.keyframe)
    }

    nonisolated private static func makeFormat(_ sets: [Data]) -> CMVideoFormatDescription? {
        var fmt: CMVideoFormatDescription?
        let ptrs = sets.map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count)
            d.copyBytes(to: p, count: d.count)
            return p
        }
        defer { ptrs.forEach { $0.deallocate() } }
        let sizes = sets.map(\.count)
        let constPtrs = ptrs.map { UnsafePointer($0) }
        _ = constPtrs.withUnsafeBufferPointer { pp in
            sizes.withUnsafeBufferPointer { ss in
                CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count,
                                                                    parameterSetPointers: pp.baseAddress!, parameterSetSizes: ss.baseAddress!,
                                                                    nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)
            }
        }
        return fmt
    }

    nonisolated private static func makeSample(_ data: Data, _ fmt: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: data.count,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block else { return nil }
        data.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count) }
        var sb: CMSampleBuffer?
        var size = data.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: fmt, sampleCount: 1,
                                        sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
                                        sampleSizeArray: &size, sampleBufferOut: &sb) == noErr, let sb else { return nil }
        if let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(att) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(att, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sb
    }
}
