import Foundation

/// Every message on the wire: [type: UInt8][length: UInt32 BE][payload].
/// Video, audio and file chunks are binary; everything else is a small JSON `Control` message.
public enum WireType: UInt8 {
    case video = 1
    case control = 2
    /// 48 kHz stereo, Int16 interleaved PCM.
    case audio = 3
    /// A `FileChunk`, either direction.
    case file = 4
}

public let wireHeaderSize = 5
public let portalPort: UInt16 = 47800
public let portalServiceType = "_portal._tcp"
public let audioSampleRate = 48_000.0
public let audioChannels = 2

public func frame(_ type: WireType, _ payload: Data) -> Data {
    var out = Data(capacity: payload.count + wireHeaderSize)
    out.append(type.rawValue)
    var len = UInt32(payload.count).bigEndian
    withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
    out.append(payload)
    return out
}

public func parseHeader(_ data: Data) -> (WireType?, Int) {
    let bytes = [UInt8](data.prefix(wireHeaderSize))
    let len = Int(bytes[1]) << 24 | Int(bytes[2]) << 16 | Int(bytes[3]) << 8 | Int(bytes[4])
    return (WireType(rawValue: bytes[0]), len)
}

// MARK: - Control messages

public enum Quality: String, Codable, CaseIterable, Sendable {
    case fast, balanced, sharp

    /// Fraction of the Mac display's native pixel size to stream.
    public var scale: Double {
        switch self { case .fast: 0.5; case .balanced: 0.75; case .sharp: 1.0 }
    }

    /// Bits per pixel per frame; multiplied out into a bitrate by the host.
    public var bitsPerPixel: Double {
        switch self { case .fast: 0.06; case .balanced: 0.08; case .sharp: 0.1 }
    }

    public var label: String {
        switch self { case .fast: "Fast"; case .balanced: "Balanced"; case .sharp: "Sharp" }
    }
}

public enum PointerKind: String, Codable, Sendable { case move, down, up }
public enum MouseButton: String, Codable, Sendable { case left, right }

/// What the Mac streams: a whole display (0 = main) or a single window.
public enum Target: Codable, Hashable, Sendable {
    case display(UInt32)
    case window(UInt32)
}

public struct DisplayInfo: Codable, Hashable, Sendable {
    public var id: UInt32
    public var name: String
    public init(id: UInt32, name: String) { self.id = id; self.name = name }
}

public struct WindowInfo: Codable, Hashable, Sendable, Identifiable {
    public var id: UInt32
    public var app: String
    public var title: String
    public init(id: UInt32, app: String, title: String) { self.id = id; self.app = app; self.title = title }
}

public struct DirEntry: Codable, Hashable, Sendable, Identifiable {
    public var name: String
    public var isDir: Bool
    public var size: Int64
    public var id: String { name }
    public init(name: String, isDir: Bool, size: Int64) { self.name = name; self.isDir = isDir; self.size = size }
}

public enum QuickAction: String, Codable, CaseIterable, Sendable {
    case lock, sleepDisplay
    case volumeDown, mute, volumeUp
    case brightnessDown, brightnessUp
    case previous, playPause, next
    case missionControl, showDesktop, spotlight
    case spaceLeft, spaceRight, appWindows, appsLauncher
}

public enum Control: Codable, Sendable {
    // host → client
    /// `remote` is the Mac's Tailscale address, if it has one, so the phone can
    /// reach it later from other networks.
    case hello(name: String, width: Int, height: Int, fps: Int, remote: String?, displays: [DisplayInfo], target: Target)
    case pong(t: Double)
    case denied(reason: String)
    case apps([String])
    case windows([WindowInfo])
    case dir(path: String, entries: [DirEntry])
    case notice(String)
    // either direction
    case clipboard(String)
    // client → host
    case config(quality: Quality, fps: Int, audio: Bool, target: Target, device: String)
    /// x, y are normalised 0...1 over what's being streamed.
    case pointer(kind: PointerKind, x: Double, y: Double, button: MouseButton)
    /// Pixel deltas, natural direction (positive dy scrolls content down).
    case scroll(dx: Double, dy: Double)
    /// Trackpad pinch. phase: 1 began, 2 changed, 4 ended; amount is the change since the last event.
    case magnify(phase: Int, amount: Double)
    /// macOS virtual key code; flags are CGEventFlags raw bits.
    case key(code: UInt16, down: Bool, flags: UInt64)
    case text(String)
    case ping(t: Double)
    case keyframe
    case action(QuickAction)
    case curtain(Bool)
    case openApp(String)
    case listApps
    case listWindows
    /// Path relative to the Mac user's home folder ("" = home).
    case listDir(String)
    case fetch(String)

    public func encoded() -> Data { frame(.control, try! JSONEncoder().encode(self)) }
    public static func decode(_ data: Data) -> Control? { try? JSONDecoder().decode(Control.self, from: data) }
}

// MARK: - File transfer
//
// [id: UInt32][total: UInt64][offset: UInt64][name length: UInt16][name UTF-8][bytes]
// Chunks of one file arrive in order; the file is complete when offset + bytes == total.

public struct FileChunk: Sendable {
    public static let size = 64 * 1024   // small, so video frames never wait long behind a chunk
    public var id: UInt32
    public var name: String
    public var total: UInt64
    public var offset: UInt64
    public var data: Data

    public init(id: UInt32, name: String, total: UInt64, offset: UInt64, data: Data) {
        self.id = id; self.name = name; self.total = total; self.offset = offset; self.data = data
    }

    public var isLast: Bool { offset + UInt64(data.count) >= total }

    public func encoded() -> Data {
        var p = Data(capacity: data.count + 32 + name.utf8.count)
        func put<T: FixedWidthInteger>(_ v: T) { var b = v.bigEndian; withUnsafeBytes(of: &b) { p.append(contentsOf: $0) } }
        let n = Data(name.utf8.prefix(1024))
        put(id); put(total); put(offset); put(UInt16(n.count))
        p.append(n); p.append(data)
        return frame(.file, p)
    }

    public init?(_ d: Data) {
        let b = [UInt8](d)
        guard b.count >= 22 else { return nil }
        func get(_ at: Int, _ n: Int) -> UInt64 { b[at..<at + n].reduce(0) { $0 << 8 | UInt64($1) } }
        id = UInt32(get(0, 4)); total = get(4, 8); offset = get(12, 8)
        let nlen = Int(get(20, 2))
        guard b.count >= 22 + nlen else { return nil }
        name = String(decoding: b[22..<22 + nlen], as: UTF8.self)
        data = Data(b[(22 + nlen)...])
    }
}

/// Makes a name safe to use as a single file name.
public func safeFileName(_ name: String) -> String {
    let cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
    return cleaned.isEmpty ? "File" : String(cleaned.prefix(200))
}

// MARK: - Video payload
//
// [flags: UInt8 (bit0 = keyframe)][param set count: UInt8]
// repeated: [len: UInt16 BE][HEVC VPS/SPS/PPS]
// [AVCC sample data: 4-byte length-prefixed NAL units]

public struct VideoPacket {
    public var keyframe: Bool
    public var parameterSets: [Data]
    public var sample: Data

    public init(keyframe: Bool, parameterSets: [Data], sample: Data) {
        self.keyframe = keyframe
        self.parameterSets = parameterSets
        self.sample = sample
    }

    public func encoded() -> Data {
        var p = Data(capacity: sample.count + 256)
        p.append(keyframe ? 1 : 0)
        p.append(UInt8(parameterSets.count))
        for ps in parameterSets {
            p.append(UInt8(ps.count >> 8)); p.append(UInt8(ps.count & 0xff))
            p.append(ps)
        }
        p.append(sample)
        return frame(.video, p)
    }

    public init?(_ d: Data) {
        let b = [UInt8](d)
        guard b.count >= 2 else { return nil }
        keyframe = b[0] & 1 == 1
        var i = 2
        var sets: [Data] = []
        for _ in 0..<Int(b[1]) {
            guard i + 2 <= b.count else { return nil }
            let n = Int(b[i]) << 8 | Int(b[i + 1]); i += 2
            guard i + n <= b.count else { return nil }
            sets.append(Data(b[i..<i + n])); i += n
        }
        parameterSets = sets
        sample = Data(b[i...])
    }
}
