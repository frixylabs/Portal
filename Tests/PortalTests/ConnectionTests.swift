import Testing
import Foundation
import Network
@testable import PortalHost
import PortalKit

/// Connects a real client to a real host over TLS-PSK on localhost.
private func roundTrip(server pairing: Pairing, client: Pairing, port: UInt16) async -> Control? {
    let server = Server()
    await MainActor.run { server.start(pairing, port: port, advertise: false) }
    defer { server.stop() }
    try? await Task.sleep(for: .milliseconds(300))

    return await withCheckedContinuation { (cont: CheckedContinuation<Control?, Never>) in
        let q = DispatchQueue(label: "test.client")
        let c = NWConnection(host: "127.0.0.1", port: .init(rawValue: port)!, using: portalParameters(client))
        var done = false
        let finish: (Control?) -> Void = { r in q.async { if !done { done = true; c.cancel(); cont.resume(returning: r) } } }
        var reader: FramedReader?
        c.stateUpdateHandler = { st in
            switch st {
            case .ready:
                reader = FramedReader(c, onMessage: { t, d in if t == .control { finish(Control.decode(d)) } },
                                      onClose: { _ in finish(nil) })
                reader?.start()
                c.send(content: Control.ping(t: 42).encoded(), completion: .idempotent)
            case .failed, .waiting: finish(nil)
            default: break
            }
        }
        c.start(queue: q)
        q.asyncAfter(deadline: .now() + 5) { finish(nil) }
        _ = reader
    }
}

@Test func pairedPhoneGetsAnswers() async {
    let p = Pairing.random(name: "Test Mac")
    let reply = await roundTrip(server: p, client: p, port: 47901)
    guard case let .pong(t)? = reply else { Issue.record("no pong, got \(String(describing: reply))"); return }
    #expect(t == 42)
}

@Test func wrongKeyIsRejected() async {
    let mac = Pairing.random(name: "Test Mac")
    var stranger = Pairing.random(name: "Test Mac")
    stranger.hostID = mac.hostID   // knows the ID, not the key
    let reply = await roundTrip(server: mac, client: stranger, port: 47902)
    #expect(reply == nil)
}

@Test func pairingLinkCarriesAwayAddress() {
    var p = Pairing.random(name: "Alex’s MacBook")
    p.remote = "100.64.0.1"
    let back = Pairing(link: p.link)
    #expect(back == p)
}
