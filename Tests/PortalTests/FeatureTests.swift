import Testing
import Foundation
import Network
@testable import PortalHost
import PortalKit

@Test func fileChunkRoundTrips() {
    let c = FileChunk(id: 7, name: "Résumé ✓.pdf", total: 300_000, offset: 65_536, data: Data((0..<1000).map { UInt8($0 & 0xff) }))
    let wire = c.encoded()
    let (type, len) = parseHeader(wire)
    #expect(type == .file && len == wire.count - wireHeaderSize)
    let back = FileChunk(wire.dropFirst(wireHeaderSize))
    #expect(back?.id == 7 && back?.name == "Résumé ✓.pdf" && back?.offset == 65_536 && back?.data == c.data)
    #expect(back?.isLast == false)
}

@Test func phoneCannotLeaveHomeFolder() {
    #expect(MacFiles.resolve("../../etc") == nil)
    #expect(MacFiles.resolve("Desktop/../../..") == nil)
    #expect(MacFiles.resolve("/etc/passwd")?.path.hasPrefix(MacFiles.home.path) ?? true)
    #expect(MacFiles.resolve("") != nil)
    #expect(MacFiles.list("../..").isEmpty)
}

@Test func safeNamesStayInOneFolder() {
    #expect(!safeFileName("../../x").contains("/"))
    #expect(safeFileName("..") == "File")
}

/// Real client ↔ real host: send a file up, and list a folder.
@Test func fileUploadAndListingOverTLS() async throws {
    let p = Pairing.random(name: "Test Mac")
    let server = Server()
    await MainActor.run { server.start(p, port: 47903, advertise: false) }
    defer { server.stop() }
    try await Task.sleep(for: .milliseconds(300))

    let name = "portal-test-\(UUID().uuidString.prefix(8)).txt"
    let payload = Data(repeating: 0x41, count: FileChunk.size + 1234)   // two chunks
    let q = DispatchQueue(label: "test.client2")
    let c = NWConnection(host: "127.0.0.1", port: 47903, using: portalParameters(p))

    let listing: [DirEntry]? = await withCheckedContinuation { cont in
        var done = false
        let finish: ([DirEntry]?) -> Void = { r in q.async { if !done { done = true; cont.resume(returning: r) } } }
        var reader: FramedReader?
        c.stateUpdateHandler = { st in
            guard case .ready = st else { if case .failed = st { finish(nil) }; return }
            reader = FramedReader(c, onMessage: { t, d in
                guard t == .control, case let .dir(_, entries)? = Control.decode(d) else { return }
                finish(entries)
            }, onClose: { _ in finish(nil) })
            reader?.start()
            var off = 0
            while off < payload.count {
                let end = min(off + FileChunk.size, payload.count)
                c.send(content: FileChunk(id: 1, name: name, total: UInt64(payload.count), offset: UInt64(off), data: payload.subdata(in: off..<end)).encoded(), completion: .idempotent)
                off = end
            }
            c.send(content: Control.listDir("Downloads/From iPhone").encoded(), completion: .idempotent)
        }
        c.start(queue: q)
        q.asyncAfter(deadline: .now() + 5) { finish(nil) }
    }
    c.cancel()
    let saved = MacFiles.inbox.appendingPathComponent(name)
    defer { try? FileManager.default.removeItem(at: saved) }
    #expect(listing?.contains { $0.name == name } == true)
    #expect((try? Data(contentsOf: saved)) == payload)
}
