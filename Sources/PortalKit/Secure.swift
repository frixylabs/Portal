import Foundation
import Network
import Security

/// What the iPhone learns from the Mac's QR code: who the Mac is and the
/// 256-bit secret both sides use as a TLS pre-shared key. Nobody without the
/// secret can complete the TLS handshake, so they can't see or control anything.
public struct Pairing: Codable, Equatable, Sendable {
    public var hostID: String
    public var name: String
    public var key: Data
    /// The Mac's Tailscale address when the code was shown, for use away from home.
    public var remote: String?

    public init(hostID: String, name: String, key: Data, remote: String? = nil) {
        self.hostID = hostID; self.name = name; self.key = key; self.remote = remote
    }

    public static func random(name: String) -> Pairing {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Pairing(hostID: UUID().uuidString, name: name, key: Data(bytes))
    }

    public var link: String {
        var c = URLComponents()
        c.scheme = "portal"; c.host = "pair"
        c.queryItems = [
            .init(name: "id", value: hostID),
            .init(name: "n", value: name),
            .init(name: "k", value: key.base64URL),
        ] + (remote.map { [.init(name: "r", value: $0)] } ?? [])
        return c.string!
    }

    public init?(link: String) {
        guard let c = URLComponents(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
              c.scheme == "portal", c.host == "pair",
              let id = c.queryItems?.first(where: { $0.name == "id" })?.value,
              let n = c.queryItems?.first(where: { $0.name == "n" })?.value,
              let k = c.queryItems?.first(where: { $0.name == "k" })?.value,
              let key = Data(base64URL: k), key.count == 32 else { return nil }
        self.init(hostID: id, name: n, key: key, remote: c.queryItems?.first(where: { $0.name == "r" })?.value)
    }
}

extension Data {
    public var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    public init?(base64URL s: String) {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        self.init(base64Encoded: b)
    }
}

/// TCP + TLS with the pairing secret as pre-shared key, tuned for low latency:
/// no Nagle delay, Wi-Fi video priority, and peer-to-peer Wi-Fi (AWDL) allowed
/// so the phone and Mac can talk directly even without a router.
public func portalParameters(_ pairing: Pairing) -> NWParameters {
    let tls = NWProtocolTLS.Options()
    let sec = tls.securityProtocolOptions
    let key = pairing.key.withUnsafeBytes { DispatchData(bytes: $0) }
    let identity = Data(pairing.hostID.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
    sec_protocol_options_add_pre_shared_key(sec, key as __DispatchData, identity as __DispatchData)
    sec_protocol_options_append_tls_ciphersuite(sec, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
    sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
    sec_protocol_options_set_max_tls_protocol_version(sec, .TLSv12)

    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 5
    tcp.connectionTimeout = 6

    let params = NWParameters(tls: tls, tcp: tcp)
    params.includePeerToPeer = true
    params.serviceClass = .interactiveVideo
    return params
}

/// Reads framed messages off an NWConnection, one at a time.
public final class FramedReader {
    let connection: NWConnection
    let onMessage: (WireType, Data) -> Void
    let onClose: (Error?) -> Void

    public init(_ connection: NWConnection, onMessage: @escaping (WireType, Data) -> Void, onClose: @escaping (Error?) -> Void) {
        self.connection = connection; self.onMessage = onMessage; self.onClose = onClose
    }

    public func start() { readHeader() }

    private func readHeader() {
        connection.receive(minimumIncompleteLength: wireHeaderSize, maximumLength: wireHeaderSize) { [self] data, _, done, error in
            guard let data, data.count == wireHeaderSize, error == nil else { return onClose(error) }
            let (type, len) = parseHeader(data)
            guard len <= 32 << 20 else { connection.cancel(); return onClose(nil) }
            if len == 0 { deliver(type, Data()); return readHeader() }
            connection.receive(minimumIncompleteLength: len, maximumLength: len) { [self] body, _, _, error in
                guard let body, body.count == len, error == nil else { return onClose(error) }
                deliver(type, body)
                readHeader()
            }
            _ = done
        }
    }

    private func deliver(_ type: WireType?, _ body: Data) {
        if let type { onMessage(type, body) }
    }
}
