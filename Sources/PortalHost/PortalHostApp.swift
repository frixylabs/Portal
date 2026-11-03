import SwiftUI
import CoreImage.CIFilterBuiltins
import ServiceManagement
import UserNotifications
import PortalKit

@main
struct PortalHostApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = HostModel.shared

    var body: some Scene {
        MenuBarExtra(isInserted: Bindable(model).showIcon) {
            HostPanel(model: model)
        } label: {
            Image(systemName: model.connected ? "iphone.radiowaves.left.and.right" : "iphone.gen3")
        }
        .menuBarExtraStyle(.window)
    }
}

/// Opening Portal Host again (Spotlight, Finder, Launchpad) while it's
/// running with a hidden icon brings the icon back.
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let disconnect = UNNotificationAction(identifier: "disconnect", title: "Disconnect", options: [.destructive])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "connected", actions: [disconnect], intentIdentifiers: []),
            UNNotificationCategory(identifier: "file", actions: [], intentIdentifiers: []),
        ])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    // Show alerts even though Portal Host is (technically) the active app.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let path = response.notification.request.content.userInfo["file"] as? String
        let action = response.actionIdentifier
        await MainActor.run {
            if action == "disconnect" { HostModel.shared.disconnect() }
            else if let path { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        MainActor.assumeIsolated { HostModel.shared.showIcon = true }
        return false
    }
}

@Observable @MainActor
final class HostModel {
    static let shared = HostModel()
    var showIcon = UserDefaults.standard.object(forKey: "showMenuBarIcon") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showIcon, forKey: "showMenuBarIcon") }
    }
    var status = "Starting…"
    var connected = false
    var pairing: Pairing
    var showQR = false
    var screenOK = CGPreflightScreenCaptureAccess()
    var inputOK = InputInjector.isTrusted
    var openAtLogin = SMAppService.mainApp.status == .enabled
    var remoteAddress = tailscaleAddress()
    private let server = Server()

    init() {
        if let saved = Keychain.load() {
            pairing = saved
        } else {
            pairing = .random(name: Host.current().localizedName ?? "My Mac")
            Keychain.save(pairing)
        }
        server.onChange = { [weak self] s, c in self?.status = s; self?.connected = c }
        server.onPhone = { device in
            Self.notify(category: "connected", title: "\(device) is using this Mac",
                        body: "Portal is showing your screen and accepting its clicks and typing.")
        }
        server.onFileReceived = { url in
            Self.notify(category: "file", title: "Received from iPhone", body: url.lastPathComponent, info: ["file": url.path])
        }
        // Ask for folder access now, while you're at the Mac, not later when you're away.
        try? FileManager.default.createDirectory(at: MacFiles.inbox, withIntermediateDirectories: true)
        if !UserDefaults.standard.bool(forKey: "askedFolders") {
            UserDefaults.standard.set(true, forKey: "askedFolders")
            for f in ["Desktop", "Documents"] { _ = MacFiles.list(f) }
        }
        server.start(pairing)
        if !screenOK { CGRequestScreenCaptureAccess() }
        if !inputOK { InputInjector.promptForTrust() }
    }

    func refreshPermissions() {
        screenOK = CGPreflightScreenCaptureAccess()
        inputOK = InputInjector.isTrusted
        remoteAddress = tailscaleAddress()
    }

    func resetPairing() {
        pairing = .random(name: Host.current().localizedName ?? "My Mac")
        Keychain.save(pairing)
        server.start(pairing)
        showQR = true
    }

    func disconnect() { server.disconnect() }

    private static func notify(category: String, title: String, body: String, info: [String: String] = [:]) {
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.categoryIdentifier = category; c.userInfo = info
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    /// Pairing link with the current Tailscale address baked in (not stored).
    var pairingLink: String {
        var p = pairing
        p.remote = tailscaleAddress()
        return p.link
    }

    func setOpenAtLogin(_ on: Bool) {
        do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister() } catch {}
        openAtLogin = SMAppService.mainApp.status == .enabled
    }
}

struct HostPanel: View {
    @Bindable var model: HostModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle().fill(model.connected ? .green : .secondary).frame(width: 8, height: 8)
                Text(model.status).font(.callout)
                Spacer()
                if model.connected { Button("Disconnect") { model.disconnect() }.controlSize(.small) }
            }

            if !model.screenOK || !model.inputOK {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Portal needs permission").font(.headline)
                    permission("Screen Recording", ok: model.screenOK,
                               url: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                    permission("Accessibility (to control the mouse & keyboard)", ok: model.inputOK,
                               url: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                    Text("After allowing Screen Recording, quit and reopen Portal.").font(.caption).foregroundStyle(.secondary)
                }
            }

            awayRow

            Divider()

            if model.showQR {
                VStack(spacing: 8) {
                    Text("Scan with Portal on your iPhone").font(.headline)
                    if let img = qr(model.pairingLink) {
                        Image(nsImage: img).interpolation(.none).resizable().frame(width: 200, height: 200)
                            .padding(8).background(.white, in: RoundedRectangle(cornerRadius: 10))
                    }
                    Text("This code is your secret key. Anyone who scans it can control this Mac.")
                        .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    HStack {
                        Button("Copy Pairing Link") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(model.pairingLink, forType: .string)
                        }
                        Button("Hide") { model.showQR = false }
                    }
                }.frame(maxWidth: .infinity)
            } else {
                Button("Pair iPhone…") { model.showQR = true }
            }

            Toggle("Open at Login", isOn: Binding(get: { model.openAtLogin }, set: { model.setOpenAtLogin($0) }))
            VStack(alignment: .leading, spacing: 2) {
                Button("Hide Menu Bar Icon") { model.showIcon = false }
                Text("Portal keeps running. To get the icon back, open Portal Host again from Spotlight or Applications.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("New Key (unpair all)") { model.resetPairing() }
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear { model.refreshPermissions() }
    }

    private var awayRow: some View {
        HStack(alignment: .top) {
            Image(systemName: model.remoteAddress == nil ? "globe" : "globe.badge.chevron.backward")
                .foregroundStyle(model.remoteAddress == nil ? Color.secondary : Color.green)
            VStack(alignment: .leading, spacing: 2) {
                if let addr = model.remoteAddress {
                    Text("Away from home: ready").font(.caption.weight(.semibold))
                    Text("Via Tailscale (\(addr)). Your iPhone learns this automatically.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Away from home: off").font(.caption.weight(.semibold))
                    Text("Install Tailscale on this Mac and your iPhone (same account) to connect from any network.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if model.remoteAddress == nil {
                Button("Get") { NSWorkspace.shared.open(URL(string: "https://tailscale.com/download")!) }.controlSize(.small)
            }
        }
    }

    private func permission(_ name: String, ok: Bool, url: String) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? .green : .orange)
            Text(name).font(.caption)
            Spacer()
            if !ok { Button("Open") { NSWorkspace.shared.open(URL(string: url)!) }.controlSize(.small) }
        }
    }

    private func qr(_ s: String) -> NSImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(s.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: out.extent.width, height: out.extent.height))
    }
}

enum Keychain {
    static let service = "app.portal.host.pairing"

    static func load() -> Pairing? {
        let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                                  kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(Pairing.self, from: d)
    }

    static func save(_ p: Pairing) {
        let base: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
        SecItemDelete(base as CFDictionary)
        var add = base
        add[kSecValueData] = try! JSONEncoder().encode(p)
        add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }
}
