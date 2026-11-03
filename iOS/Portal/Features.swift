import SwiftUI
import PhotosUI
import LocalAuthentication
import UniformTypeIdentifiers
import PortalKit

// MARK: - Face ID lock

/// Covers Portal until you unlock with Face ID (or your passcode) — on launch
/// and whenever you come back to it, so a borrowed phone can't reach your Mac.
struct LockGate<Content: View>: View {
    @ViewBuilder var content: Content
    @AppStorage("requireFaceID") private var required = true
    @State private var unlocked = false
    @State private var failed = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            if unlocked || !required { content }
            else {
                VStack(spacing: 18) {
                    Image(systemName: "faceid").font(.system(size: 56)).foregroundStyle(.tint)
                    Text("Portal is locked").font(.title2.bold())
                    if failed { Text("Couldn't verify it's you.").foregroundStyle(.secondary) }
                    Button("Unlock") { authenticate() }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.background)
            }
        }
        .onAppear { if required && !unlocked { authenticate() } }
        .onChange(of: scenePhase) { _, p in
            if p == .background { unlocked = false }
            if p == .active, required, !unlocked { authenticate() }
        }
    }

    private func authenticate() {
        let ctx = LAContext()
        ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock Portal to reach your Mac") { ok, _ in
            Task { @MainActor in unlocked = ok; failed = !ok }
        }
    }
}

// MARK: - Quick actions

struct QuickActionsSheet: View {
    @Bindable var client: Client
    @Environment(\.dismiss) private var dismiss
    @State private var photos: [PhotosPickerItem] = []
    @State private var importing = false

    private let groups: [[(QuickAction, String, String)]] = [
        [(.volumeDown, "speaker.minus.fill", "Volume −"), (.mute, "speaker.slash.fill", "Mute"), (.volumeUp, "speaker.plus.fill", "Volume +")],
        [(.previous, "backward.fill", "Previous"), (.playPause, "playpause.fill", "Play/Pause"), (.next, "forward.fill", "Next")],
        [(.brightnessDown, "sun.min.fill", "Dimmer"), (.brightnessUp, "sun.max.fill", "Brighter"), (.spotlight, "magnifyingglass", "Spotlight")],
        [(.missionControl, "rectangle.3.group", "Mission Control"), (.showDesktop, "menubar.dock.rectangle", "Desktop"), (.sleepDisplay, "moon.fill", "Screen Off")],
    ]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(groups.indices, id: \.self) { g in
                        HStack(spacing: 10) {
                            ForEach(groups[g], id: \.0) { a, icon, title in
                                Button { client.run(a) } label: {
                                    VStack(spacing: 6) {
                                        Image(systemName: icon).font(.title3)
                                        Text(title).font(.caption2).lineLimit(1).minimumScaleFactor(0.7)
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 58)
                                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .listRowSeparator(.hidden)
                }

                Section {
                    Toggle(isOn: $client.curtainOn) {
                        Label("Privacy Curtain", systemImage: "eye.slash")
                    }
                } footer: {
                    Text("Blacks out your Mac's own screen so people near it can't see what you're doing. You still see everything here. It lifts automatically when you disconnect.")
                }

                Section("Apps") {
                    NavigationLink { AppLauncher(client: client) } label: { Label("Open an App on the Mac", systemImage: "square.grid.2x2") }
                    Button { client.run(.lock); dismiss() } label: { Label("Lock Mac", systemImage: "lock.fill") }
                }

                Section {
                    PhotosPicker(selection: $photos, maxSelectionCount: 20, matching: .any(of: [.images, .videos])) {
                        Label("Send Photos & Videos to Mac", systemImage: "photo.on.rectangle")
                    }
                    Button { importing = true } label: { Label("Send Files to Mac", systemImage: "doc.badge.arrow.up") }
                    NavigationLink { MacFilesView(client: client, path: "") } label: { Label("Get Files from Mac", systemImage: "folder") }
                    Button { client.sendClipboardToMac() } label: { Label("Send iPhone Clipboard to Mac", systemImage: "doc.on.clipboard") }
                } header: { Text("Files & Clipboard") } footer: {
                    Text("Things you send land in Downloads › From iPhone on your Mac.")
                }
            }
            .navigationTitle("Quick Actions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .onChange(of: photos) { _, items in
                guard !items.isEmpty else { return }
                photos = []
                dismiss()
                Task { await sendPhotos(items) }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                guard case let .success(urls) = result else { return }
                dismiss()
                Task { await sendFiles(urls) }
            }
        }
    }

    private func sendPhotos(_ items: [PhotosPickerItem]) async {
        for (i, item) in items.enumerated() {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
            let stamp = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)).replacingOccurrences(of: ":", with: ".")
            await client.upload(data, name: "iPhone \(stamp)\(items.count > 1 ? " \(i + 1)" : "").\(ext)")
        }
        client.show(items.count == 1 ? "Sent to your Mac" : "Sent \(items.count) items to your Mac")
    }

    private func sendFiles(_ urls: [URL]) async {
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { client.show("Couldn't read \(url.lastPathComponent)"); continue }
            await client.upload(data, name: url.lastPathComponent)
        }
    }
}

struct AppLauncher: View {
    @Bindable var client: Client
    @State private var search = ""
    @AppStorage("recentApps") private var recentRaw = ""
    @Environment(\.dismiss) private var dismiss

    private var recent: [String] { recentRaw.split(separator: "\n").map(String.init) }

    var body: some View {
        List {
            if search.isEmpty && !recent.isEmpty {
                Section("Recent") { ForEach(recent, id: \.self) { row($0) } }
            }
            Section(search.isEmpty ? "All Apps" : "Results") {
                if client.apps.isEmpty { ProgressView().frame(maxWidth: .infinity) }
                ForEach(client.apps.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }, id: \.self) { row($0) }
            }
        }
        .searchable(text: $search, prompt: "Search Mac apps")
        .navigationTitle("Open App")
        .onAppear { client.refreshApps() }
    }

    private func row(_ name: String) -> some View {
        Button {
            client.openApp(name)
            recentRaw = ([name] + recent.filter { $0 != name }).prefix(6).joined(separator: "\n")
        } label: { Label(name, systemImage: "app") }
    }
}

// MARK: - Files from the Mac

struct MacFilesView: View {
    @Bindable var client: Client
    let path: String

    var body: some View {
        List {
            if client.dirPath == path && !client.dirLoading && client.dirEntries.isEmpty {
                Text("This folder is empty, or your Mac hasn't allowed Portal Host to open it.").foregroundStyle(.secondary)
            }
            if client.dirPath == path {
                ForEach(client.dirEntries) { e in
                    if e.isDir {
                        NavigationLink { MacFilesView(client: client, path: path.isEmpty ? e.name : path + "/" + e.name) } label: {
                            Label(e.name, systemImage: "folder.fill")
                        }
                    } else {
                        Button { client.fetch(e.name) } label: {
                            HStack {
                                Label(e.name, systemImage: "doc").foregroundStyle(.primary)
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: e.size, countStyle: .file)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(path.isEmpty ? "Home" : (path as NSString).lastPathComponent)
        .onAppear { client.browse(path) }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// MARK: - What to show

struct SourcePicker: View {
    @Bindable var client: Client
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Screens") {
                    ForEach(client.displays, id: \.self) { d in
                        pick(.display(d.id), title: d.name, icon: "display", selected: client.streaming == .display(d.id))
                    }
                }
                Section {
                    if client.windows.isEmpty { Text("No windows found.").foregroundStyle(.secondary) }
                    ForEach(client.windows) { w in
                        pick(.window(w.id), title: w.title.isEmpty ? w.app : w.title, subtitle: w.title.isEmpty ? nil : w.app,
                             icon: "macwindow", selected: client.streaming == .window(w.id))
                    }
                } header: { Text("Single Window") } footer: {
                    Text("Showing one window makes it fill your iPhone and keeps everything else on the Mac private.")
                }
            }
            .navigationTitle("Show")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done") { dismiss() }
                Button { client.refreshWindows() } label: { Image(systemName: "arrow.clockwise") }
            }
            .onAppear { client.refreshWindows() }
        }
    }

    private func pick(_ t: Target, title: String, subtitle: String? = nil, icon: String, selected: Bool) -> some View {
        Button { client.target = t; client.screen.resetZoom(); dismiss() } label: {
            HStack {
                Image(systemName: icon).frame(width: 28)
                VStack(alignment: .leading) {
                    Text(title).foregroundStyle(.primary).lineLimit(1)
                    if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
                }
                Spacer()
                if selected { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
        }
    }
}

// MARK: - Overlays

struct NoticeBanner: View {
    let client: Client

    var body: some View {
        VStack(spacing: 8) {
            if let t = client.transfer {
                HStack(spacing: 10) {
                    Image(systemName: t.upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    VStack(alignment: .leading, spacing: 4) {
                        Text(t.name).font(.caption).lineLimit(1)
                        ProgressView(value: t.progress)
                    }
                }
                .padding(12).frame(maxWidth: 320)
                .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16))
            }
            if let n = client.notice {
                Text(n).font(.callout).multilineTextAlignment(.center)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .glassEffect(.regular, in: Capsule())
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: client.notice)
        .padding(.bottom, 24)
    }
}
