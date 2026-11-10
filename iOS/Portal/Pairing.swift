import SwiftUI
import AVFoundation
import PortalKit

enum PairingStore {
    static let service = "app.portal.client.pairing"

    static func load() -> Pairing? {
        let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                                  kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(Pairing.self, from: d)
    }

    static func save(_ p: Pairing?) {
        let base: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
        SecItemDelete(base as CFDictionary)
        guard let p else { return }
        var add = base
        add[kSecValueData] = try! JSONEncoder().encode(p)
        add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly   // never leaves this phone
        SecItemAdd(add as CFDictionary, nil)
    }
}

struct PairView: View {
    var onPaired: (Pairing) -> Void
    @State private var scanning = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 22) {
            Spacer()
            Image(systemName: "macbook.and.iphone").font(.system(size: 64)).foregroundStyle(.tint)
            Text("Portal").font(.largeTitle.bold())
            Text("Your Mac, on your iPhone. Private, encrypted, direct.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                step(1, "Open **Portal Host** on your Mac.")
                step(2, "Click its menu-bar icon → **Pair iPhone…**")
                step(3, "Scan the code it shows.")
            }
            .padding().background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
            Spacer()
            if let error { Text(error).foregroundStyle(.red).font(.callout) }
            Button { scanning = true } label: {
                Label("Scan Pairing Code", systemImage: "qrcode.viewfinder").frame(maxWidth: .infinity).padding(.vertical, 6)
            }.buttonStyle(.borderedProminent)
            Button("Paste Pairing Link") {
                if let s = UIPasteboard.general.string, let p = Pairing(link: s) { onPaired(p) }
                else { error = "The clipboard doesn't contain a Portal pairing link." }
            }
        }
        .padding(24)
        .sheet(isPresented: $scanning) {
            ScannerView { code in
                scanning = false
                if let p = Pairing(link: code) { onPaired(p) } else { error = "That isn't a Portal pairing code." }
            }
            .ignoresSafeArea()
        }
    }

    private func step(_ n: Int, _ s: LocalizedStringKey) -> some View {
        HStack(alignment: .top) {
            Text("\(n)").font(.headline).frame(width: 24, height: 24).background(Circle().fill(.tint.opacity(0.2)))
            Text(s)
        }
    }
}

struct ScannerView: UIViewControllerRepresentable {
    var onCode: (String) -> Void
    func makeUIViewController(context: Context) -> ScannerController { ScannerController(onCode: onCode) }
    func updateUIViewController(_ vc: ScannerController, context: Context) {}
}

final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    private let session = AVCaptureSession()
    private let onCode: (String) -> Void
    private var done = false
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationWatch: NSKeyValueObservation?

    init(onCode: @escaping (String) -> Void) { self.onCode = onCode; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let cam = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: cam) else { return }
        session.addInput(input)
        let out = AVCaptureMetadataOutput()
        session.addOutput(out)
        out.setMetadataObjectsDelegate(self, queue: .main)
        out.metadataObjectTypes = [.qr]
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        // Keep the camera picture upright however the iPad (or iPhone) is held.
        let coordinator = AVCaptureDevice.RotationCoordinator(device: cam, previewLayer: preview)
        preview.connection?.videoRotationAngle = coordinator.videoRotationAngleForHorizonLevelPreview
        rotationWatch = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: .new) { [weak preview] c, _ in
            DispatchQueue.main.async { preview?.connection?.videoRotationAngle = c.videoRotationAngleForHorizonLevelPreview }
        }
        rotation = coordinator
        DispatchQueue.global(qos: .userInitiated).async { self.session.startRunning() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        view.layer.sublayers?.first?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        session.stopRunning()
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard !done, let s = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
        done = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        onCode(s)
    }
}
