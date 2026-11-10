import SwiftUI
import PortalKit

@main
struct PortalApp: App {
    @State private var pairing = PairingStore.load()

    var body: some Scene {
        WindowGroup {
            if let pairing {
                LockGate {
                    ViewerScreen(client: Client(pairing: pairing)) {
                        PairingStore.save(nil); self.pairing = nil
                    }
                }
                .id(pairing.hostID)
            } else {
                PairView { p in PairingStore.save(p); pairing = p }
            }
        }
    }
}

struct ViewerScreen: View {
    @State var client: Client
    var onForget: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var mode: ControlMode = ControlMode(rawValue: UserDefaults.standard.string(forKey: "mode") ?? "") ?? .trackpad
    @State private var showSettings = false
    @State private var barExpanded = true
    @State private var showActions = false
    @State private var showPaywall = false
    @State private var sessionStart: Date?
    @State private var remaining = Int(Store.freeSession)
    private let store = Store.shared
    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()
    @State private var showSource = false
    /// iPad only: the Mac's screen on top, a MacBook-style trackpad below.
    @AppStorage("trackpadPanel") private var trackpadPanel = false
    /// Share of the iPad's height the trackpad takes; set by dragging the handle.
    @AppStorage("trackpadShare") private var trackpadShare = 0.4
    @State private var dragStartShare: Double?
    private let isPad = UIDevice.current.userInterfaceIdiom == .pad

    var body: some View {
        GeometryReader { geo in
            let showPad = isPad && trackpadPanel
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    RemoteScreen(view: client.screen)
                    if client.phase != .live { statusCard }
                    VStack { topBar; Spacer(); NoticeBanner(client: client) }
                        .padding(.top, geo.safeAreaInsets.top)
                        .padding(.bottom, showPad ? 0 : geo.safeAreaInsets.bottom)
                }
                if showPad {
                    let total = geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom
                    VStack(spacing: 0) {
                        resizeHandle(total: total)
                        TrackpadPanel(screen: client.screen)
                    }
                    .frame(height: total * trackpadShare)
                    .transition(.move(edge: .bottom))
                }
            }
            .animation(.snappy, value: showPad)
            .ignoresSafeArea()
        }
        .background(Color.black.ignoresSafeArea())
        // Swipes that start at a screen edge reach Portal first; a second swipe goes Home.
        .defersSystemGestures(on: .all)
        .persistentSystemOverlays(.hidden)
        .statusBarHidden()
        .onAppear { client.screen.mode = mode; client.connect() }
        .onChange(of: mode) { _, m in client.screen.mode = m; UserDefaults.standard.set(m.rawValue, forKey: "mode") }
        .onChange(of: scenePhase) { _, p in
            UIApplication.shared.isIdleTimerDisabled = p == .active
            if p == .background { client.disconnect() }
            if p == .active, client.phase == .idle { client.connect() }
        }
        .onChange(of: client.phase) { _, p in
            // Each connection gets its own free 5 minutes.
            if p == .live { if sessionStart == nil { sessionStart = .now } } else { sessionStart = nil }
        }
        .onReceive(tick) { _ in
            guard !store.unlocked, client.phase == .live, let start = sessionStart else { return }
            remaining = max(0, Int(Store.freeSession - Date.now.timeIntervalSince(start)))
            if remaining == 0 {
                client.disconnect()
                showPaywall = true
            }
        }
        .fullScreenCover(isPresented: $showPaywall) {
            PaywallView { showPaywall = false; if store.unlocked { client.connect() } }
        }
        .sheet(isPresented: $showSettings) { SettingsSheet(client: client, mode: $mode, onForget: onForget) }
        .sheet(isPresented: $showActions) { QuickActionsSheet(client: client).presentationDetents([.medium, .large]) }
        .sheet(isPresented: $showSource) { SourcePicker(client: client).presentationDetents([.medium, .large]) }
        .sheet(item: Binding(get: { client.receivedFile.map(IdentifiedURL.init) }, set: { client.receivedFile = $0?.url })) {
            ShareSheet(url: $0.url).presentationDetents([.medium, .large])
        }
    }

    /// Drag up for a bigger trackpad, down for a bigger Mac screen.
    private func resizeHandle(total: CGFloat) -> some View {
        ZStack {
            Color(white: 0.07)
            Capsule().fill(Color.white.opacity(dragStartShare == nil ? 0.35 : 0.7)).frame(width: 56, height: 5)
        }
        .frame(height: 22)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { v in
                let start = dragStartShare ?? trackpadShare
                if dragStartShare == nil { dragStartShare = start }
                trackpadShare = min(max(start - Double(v.translation.height / max(total, 1)), 0.2), 0.75)
            }
            .onEnded { _ in dragStartShare = nil })
        .accessibilityLabel("Resize trackpad")
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            if barExpanded {
                Circle().fill(dotColor).frame(width: 8, height: 8)
                if client.phase == .live {
                    ViewThatFits {
                        Text(stats).font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                        Text(client.pingMs.map { "\($0) ms" } ?? "–").font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                    }
                }
                if !store.unlocked, client.phase == .live {
                    Button { showPaywall = true } label: {
                        Text(String(format: "%d:%02d", remaining / 60, remaining % 60))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(remaining < 60 ? .orange : .secondary)
                    }
                }
                Button { showActions = true } label: { Image(systemName: "bolt.fill") }
                Button { showSource = true } label: { Image(systemName: "macwindow.on.rectangle") }
                Button { client.screen.becomeFirstResponder() } label: { Image(systemName: "keyboard") }
                Button { mode = mode == .trackpad ? .touch : .trackpad } label: {
                    Image(systemName: mode == .trackpad ? "rectangle.and.hand.point.up.left" : "hand.point.up.left")
                }
                if isPad {
                    Button { trackpadPanel.toggle() } label: {
                        Image(systemName: trackpadPanel ? "rectangle.split.1x2.fill" : "rectangle.split.1x2")
                    }
                }
                Button { client.screen.resetZoom() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
            }
            Button { withAnimation(.snappy) { barExpanded.toggle() } } label: {
                Image(systemName: barExpanded ? "chevron.up" : "chevron.down")
            }
        }
        .font(.system(size: 16, weight: .medium))
        .padding(.horizontal, 14).padding(.vertical, 8)
        .glassEffect(.regular.interactive(), in: Capsule())
        .padding(.top, 4)
    }

    private var stats: String {
        let ping = client.pingMs.map { "\($0) ms" } ?? "–"
        return "\(ping) · \(client.fps) fps · \(String(format: "%.0f", client.mbps)) Mb/s"
    }

    private var dotColor: Color {
        switch client.phase {
        case .live: (client.pingMs ?? 0) < 30 ? .green : .yellow
        case .failed: .red
        default: .orange
        }
    }

    private var statusCard: some View {
        VStack(spacing: 14) {
            switch client.phase {
            case .searching: ProgressView(); Text("Looking for \(client.hostName)…")
            case .connecting: ProgressView(); Text(client.route.hasPrefix("Away") ? "Connecting over Tailscale…" : "Connecting securely…")
            case .idle where !store.unlocked && remaining == 0:
                Text("Free session ended").font(.headline)
                HStack {
                    Button("Unlock") { showPaywall = true }.buttonStyle(.borderedProminent)
                    Button("New Free Session") { remaining = Int(Store.freeSession); client.connect() }.buttonStyle(.bordered)
                }
            case .live, .idle: ProgressView(); Text("Starting…")
            case let .failed(msg):
                Image(systemName: "wifi.exclamationmark").font(.largeTitle)
                Text(msg).multilineTextAlignment(.center)
                HStack {
                    Button("Try Again") { client.connect() }.buttonStyle(.borderedProminent)
                    Button("Settings") { showSettings = true }.buttonStyle(.bordered)
                }
            }
        }
        .foregroundStyle(.white)
        .padding(24)
        .frame(maxWidth: 360)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24))
    }
}

struct SettingsSheet: View {
    @Bindable var client: Client
    @Binding var mode: ControlMode
    var onForget: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section("Picture") {
                    Picker("Quality", selection: $client.quality) {
                        ForEach(Quality.allCases, id: \.self) { Text($0.label) }
                    }.pickerStyle(.segmented)
                    Picker("Frame rate", selection: $client.frameRate) {
                        Text("60 fps").tag(60); Text("120 fps").tag(120)
                    }.pickerStyle(.segmented)
                    Text("Fast has the least delay. Sharp shows full Retina detail and needs strong Wi-Fi.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Sound from Mac", isOn: $client.soundOn)
                    Toggle("Copy Mac clipboard to iPhone", isOn: $client.syncClipboard)
                    Toggle("Require Face ID", isOn: Binding(
                        get: { UserDefaults.standard.object(forKey: "requireFaceID") as? Bool ?? true },
                        set: { UserDefaults.standard.set($0, forKey: "requireFaceID") }))
                } header: { Text("Sound, Clipboard & Security") } footer: {
                    Text("Passwords copied from password managers are never sent to the phone.")
                }
                Section("Control") {
                    Picker("Mode", selection: $mode) {
                        Text("Trackpad").tag(ControlMode.trackpad); Text("Touch").tag(ControlMode.touch)
                    }.pickerStyle(.segmented)
                    Text(mode == .trackpad
                         ? "Drag to move the pointer · tap to click · two-finger tap to right-click · two fingers to scroll · hold then move to drag · pinch to zoom"
                         : "Tap where you want to click · drag to drag · hold to right-click · two fingers to scroll · pinch to zoom")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    LabeledContent("Connected via", value: client.phase == .live ? client.route : "–")
                    LabeledContent("Away from home") {
                        TextField("Mac's Tailscale address", text: Binding(
                            get: { client.awayHost ?? "" },
                            set: { let t = $0.trimmingCharacters(in: .whitespaces); client.awayHost = t.isEmpty ? nil : t }))
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.numbersAndPunctuation)
                    }
                } header: { Text("Connection") } footer: {
                    Text(client.awayHost == nil
                         ? "To use Portal on other networks: install Tailscale on your Mac and this iPhone (same account), then enter the Mac's address shown in Portal Host's menu (starts with 100.), or connect once on home Wi-Fi."
                         : "On other networks Portal reaches your Mac through Tailscale automatically. Keep Tailscale switched on in its iPhone app.")
                }
                Section {
                    TextField("Automatic", text: $client.manualHost)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                } header: { Text("Mac address") } footer: {
                    Text("Leave empty: Portal finds your Mac on Wi-Fi, or through Tailscale when you're away.")
                }
                Section {
                    if Store.shared.unlocked {
                        Label("Portal is unlocked", systemImage: "checkmark.seal.fill")
                    } else {
                        Button("Unlock Unlimited Sessions") { Task { await Store.shared.buy() } }
                        Button("Restore Purchase") { Task { await Store.shared.restore() } }
                    }
                } header: { Text("Portal") } footer: {
                    if !Store.shared.unlocked { Text("Free sessions last 5 minutes. A one-time unlock removes the limit.") }
                }
                Section {
                    LabeledContent("Paired Mac", value: client.pairing.name)
                    Button("Reconnect") { client.connect(); dismiss() }
                    Button("Forget This Mac", role: .destructive) { client.disconnect(); dismiss(); onForget() }
                }
            }
            .navigationTitle("Portal")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

struct IdentifiedURL: Identifiable {
    let url: URL
    var id: String { url.path }
}
