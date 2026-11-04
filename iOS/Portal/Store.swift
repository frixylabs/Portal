import SwiftUI
import StoreKit

/// One-time purchase that removes the 5-minute session limit.
@Observable @MainActor
final class Store {
    static let shared = Store()
    static let unlockID = "com.frixky.portal.unlock"
    /// How long a session lasts before the unlock is needed.
    #if PORTAL_PREVIEW_TRIAL
    static let freeSession: TimeInterval = 30
    #else
    static let freeSession: TimeInterval = 5 * 60
    #endif

    private(set) var unlocked = false
    private(set) var product: Product?
    private(set) var busy = false
    var message: String?
    @ObservationIgnored private var updates: Task<Void, Never>?

    private init() {
        #if PORTAL_OWNER
        unlocked = true
        #endif
        updates = Task { [weak self] in
            for await result in Transaction.updates {
                if case let .verified(t) = result { await t.finish(); await self?.refresh() }
            }
        }
        Task { await refresh(); await loadProduct() }
    }

    func loadProduct() async {
        product = try? await Product.products(for: [Self.unlockID]).first
    }

    func refresh() async {
        #if PORTAL_OWNER
        return
        #else
        var owned = false
        for await result in Transaction.currentEntitlements {
            if case let .verified(t) = result, t.productID == Self.unlockID, t.revocationDate == nil { owned = true }
        }
        unlocked = owned
        #endif
    }

    func buy() async {
        if product == nil { await loadProduct() }
        guard let product else { message = "The App Store isn't reachable right now. Try again in a moment."; return }
        busy = true; defer { busy = false }
        do {
            switch try await product.purchase() {
            case let .success(.verified(t)):
                await t.finish()
                await refresh()
            case .success(.unverified):
                message = "The purchase couldn't be verified."
            case .pending:
                message = "Your purchase is waiting for approval."
            default: break
            }
        } catch {
            message = error.localizedDescription
        }
    }

    func restore() async {
        busy = true; defer { busy = false }
        try? await AppStore.sync()
        await refresh()
        if !unlocked { message = "No previous purchase found for this Apple Account." }
    }
}

/// Shown when a free session ends (and from Settings).
struct PaywallView: View {
    @Bindable var store = Store.shared
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 20) {
            Image(uiImage: UIImage(named: "Logo") ?? UIImage())
                .resizable().frame(width: 84, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 19))
            Text(store.unlocked ? "Portal is unlocked" : "Your free session is over")
                .font(.title2.bold()).multilineTextAlignment(.center)
            if !store.unlocked {
                Text("Free sessions last 5 minutes. Unlock Portal once to use your Mac for as long as you like, on any of your iPhones.")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 10) {
                    perk("infinity", "Unlimited session length")
                    perk("speaker.wave.2.fill", "Sound, files, clipboard and quick actions")
                    perk("eye.slash.fill", "Privacy Curtain and Face ID lock")
                    perk("checkmark.seal.fill", "One payment, no subscription")
                }
                .padding().frame(maxWidth: .infinity, alignment: .leading)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))

                Button { Task { await store.buy() } } label: {
                    Group {
                        if store.busy { ProgressView() }
                        else { Text(store.product.map { "Unlock for \($0.displayPrice)" } ?? "Unlock Portal") }
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent).disabled(store.busy)

                Button("Restore Purchase") { Task { await store.restore() } }.disabled(store.busy)
            }
            if let m = store.message { Text(m).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center) }
            Button(store.unlocked ? "Continue" : "Not Now") { onClose() }.padding(.top, 4)
        }
        .padding(28)
        .frame(maxWidth: 440)
        .task { if store.product == nil { await store.loadProduct() } }
        .onChange(of: store.unlocked) { _, now in if now { onClose() } }
    }

    private func perk(_ icon: String, _ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: icon).foregroundStyle(.tint) }
    }
}
