import Foundation
import AppKit
import ScreenCaptureKit
import VideoToolbox
import CoreMedia
import PortalKit

/// Captures a display or one window with ScreenCaptureKit and encodes it with
/// the hardware HEVC encoder in real-time, low-latency mode (no B-frames, no
/// lookahead). Same building blocks Apple's own Screen Sharing agent uses.
/// Optionally captures the Mac's sound too.
final class Streamer: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Config { var quality: Quality; var fps: Int; var audio: Bool; var target: Target }

    private(set) var width = 0
    private(set) var height = 0
    /// What's being shown, in global screen points (top-left origin): pointer
    /// positions from the phone are mapped into this rectangle.
    private(set) var captureRect = CGRect.zero
    private(set) var target: Target = .display(0)
    private(set) var windowID: CGWindowID?
    private var stream: SCStream?
    private var display: SCDisplay?
    private var session: VTCompressionSession?
    private let queue = DispatchQueue(label: "portal.capture", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "portal.audio", qos: .userInteractive)
    private var forceKeyframe = true
    private var lastBuffer: CMSampleBuffer?

    /// Called with each encoded packet. Return false when the network is
    /// backed up; the streamer then skips frames *before* encoding, so the
    /// HEVC reference chain stays intact and nothing needs a keyframe.
    var canSend: () -> Bool = { true }
    var onPacket: (VideoPacket) -> Void = { _ in }
    var onAudio: (Data) -> Void = { _ in }
    var onError: (Error) -> Void = { _ in }

    static func displays() async -> [DisplayInfo] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else { return [] }
        return content.displays.map { d in
            let name = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == d.displayID }?
                .localizedName ?? "Display \(d.displayID)"
            return DisplayInfo(id: d.displayID, name: CGDisplayIsMain(d.displayID) != 0 ? "\(name) (main)" : name)
        }
    }

    static func windows() async -> [WindowInfo] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true) else { return [] }
        let me = Bundle.main.bundleIdentifier
        return content.windows
            .filter { $0.windowLayer == 0 && $0.frame.width > 120 && $0.frame.height > 80 && $0.owningApplication?.bundleIdentifier != me }
            .compactMap { w in
                guard let app = w.owningApplication?.applicationName, !app.isEmpty else { return nil }
                return WindowInfo(id: w.windowID, app: app, title: w.title ?? "")
            }
    }

    func start(_ config: Config) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let me = await Self.ownApp()
        let filter: SCContentFilter
        var scale: CGFloat = 2

        switch config.target {
        case let .window(id):
            guard let w = content.windows.first(where: { $0.windowID == id }) else {
                throw NSError(domain: "Portal", code: 2, userInfo: [NSLocalizedDescriptionKey: "That window is no longer open"])
            }
            filter = SCContentFilter(desktopIndependentWindow: w)
            scale = CGFloat(filter.pointPixelScale)
            captureRect = w.frame
            windowID = id
            target = config.target
            // Bring it to the front so clicks land on it, not on whatever covers it.
            if let pid = w.owningApplication?.processID { NSRunningApplication(processIdentifier: pid)?.activate() }
        case let .display(id):
            let display = content.displays.first(where: { $0.displayID == id }) ?? content.displays.first(where: { CGDisplayIsMain($0.displayID) != 0 }) ?? content.displays.first
            guard let display else { throw NSError(domain: "Portal", code: 1, userInfo: [NSLocalizedDescriptionKey: "No display found"]) }
            // Our own windows (the privacy curtain) are left out of the picture.
            filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
            self.display = display
            scale = CGFloat(filter.pointPixelScale)
            captureRect = CGDisplayBounds(display.displayID)
            windowID = nil
            target = .display(display.displayID)
        }

        width = Int(captureRect.width * scale * config.quality.scale) & ~1
        height = Int(captureRect.height * scale * config.quality.scale) & ~1
        guard width >= 64, height >= 64 else { throw NSError(domain: "Portal", code: 3, userInfo: [NSLocalizedDescriptionKey: "That window is too small"]) }

        let sc = SCStreamConfiguration()
        sc.width = width
        sc.height = height
        sc.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        sc.colorSpaceName = CGColorSpace.sRGB
        sc.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.fps))
        sc.queueDepth = 3
        sc.showsCursor = true
        sc.capturesAudio = config.audio
        sc.sampleRate = Int(audioSampleRate)
        sc.channelCount = audioChannels
        sc.excludesCurrentProcessAudio = true

        try makeEncoder(config)
        let stream = SCStream(filter: filter, configuration: sc, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if config.audio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
        try await stream.startCapture()
        self.stream = stream
    }

    /// Portal Host itself, so its windows (the privacy curtain) can be left out.
    /// Asked with off-screen windows included: before the curtain is up the
    /// app has nothing on screen and would otherwise be missing from the list.
    static func ownApp() async -> [SCRunningApplication] {
        let all = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return all?.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier } ?? []
    }

    /// Re-applies the exclusion once the curtain windows exist (belt and braces:
    /// some macOS versions only exclude windows that existed when the filter was made).
    func refreshExclusions() async {
        guard let stream, let display, windowID == nil,
              let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else { return }
        let me = content.applications.filter { $0.bundleIdentifier == Bundle.main.bundleIdentifier }
        let filter = SCContentFilter(display: display, excludingApplications: me, exceptingWindows: [])
        try? await stream.updateContentFilter(filter)
        requestKeyframe()
    }

    /// Windows move; keep the pointer mapping in step (cheap, no capture restart).
    func refreshWindowFrame() -> CGSize? {
        guard let windowID,
              let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]])?.first,
              let b = info[kCGWindowBounds as String] as! CFDictionary?,
              let rect = CGRect(dictionaryRepresentation: b) else { return nil }
        let oldSize = captureRect.size
        captureRect = rect
        return rect.size == oldSize ? nil : rect.size
    }

    func stop() {
        stream?.stopCapture { _ in }
        stream = nil
        queue.async { [self] in
            if let session { VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(session) }
            session = nil
            lastBuffer = nil
        }
    }

    func requestKeyframe() {
        queue.async { [self] in
            forceKeyframe = true
            // The screen may be idle (ScreenCaptureKit sends nothing when
            // nothing changes), so re-encode the last frame right away.
            if let lastBuffer { encode(lastBuffer) }
        }
    }

    private func makeEncoder(_ config: Config) throws {
        let spec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        var s: VTCompressionSession?
        var status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_HEVC, encoderSpecification: spec as CFDictionary,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        if status != noErr {
            // Older encoders lack low-latency rate control for HEVC; fall back to the plain real-time path.
            status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_HEVC, encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        }
        guard status == noErr, let s else {
            throw NSError(domain: "Portal", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Couldn't start the video encoder (\(status))"])
        }
        let bitrate = min(80_000_000, Double(width * height * config.fps) * config.quality.bitsPerPixel)
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main_AutoLevel,
            kVTCompressionPropertyKey_ExpectedFrameRate: config.fps,
            kVTCompressionPropertyKey_AverageBitRate: Int(bitrate),
            kVTCompressionPropertyKey_MaxKeyFrameInterval: config.fps * 20,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 20,
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: true,
            kVTCompressionPropertyKey_MaxFrameDelayCount: 0,
        ]
        for (k, v) in props { VTSessionSetProperty(s, key: k, value: v as CFTypeRef) }
        VTCompressionSessionPrepareToEncodeFrames(s)
        session = s
        forceKeyframe = true
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid else { return }
        switch type {
        case .screen:
            guard isCompleteFrame(sb) else { return }
            lastBuffer = sb
            if !canSend() && !forceKeyframe { return }   // network busy: drop before encoding
            encode(sb)
        case .audio:
            if let pcm = Self.int16Interleaved(sb) { onAudio(pcm) }
        default: break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) { onError(error) }

    private func isCompleteFrame(_ sb: CMSampleBuffer) -> Bool {
        guard let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = att.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw) else { return false }
        return status == .complete
    }

    /// ScreenCaptureKit hands out Float32 (usually non-interleaved); the wire carries Int16 interleaved.
    static func int16Interleaved(_ sb: CMSampleBuffer) -> Data? {
        guard let fmt = sb.formatDescription, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt)?.pointee,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 else { return nil }
        let frames = CMSampleBufferGetNumSamples(sb)
        guard frames > 0 else { return nil }
        var blockOut: CMBlockBuffer?
        var sizeNeeded = 0
        CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: &sizeNeeded, bufferListOut: nil, bufferListSize: 0,
                                                                blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: nil)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: sizeNeeded, alignment: 16)
        defer { raw.deallocate() }
        let abl = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, bufferListSizeNeededOut: nil, bufferListOut: abl, bufferListSize: sizeNeeded,
                                                                      blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
                                                                      flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
                                                                      blockBufferOut: &blockOut) == noErr else { return nil }
        let buffers = UnsafeMutableAudioBufferListPointer(abl)
        let interleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let srcChannels = Int(asbd.mChannelsPerFrame)
        var out = [Int16](repeating: 0, count: frames * audioChannels)
        func clip(_ f: Float) -> Int16 { Int16(max(-1, min(1, f)) * 32767) }
        for ch in 0..<audioChannels {
            let src = min(ch, srcChannels - 1)
            for i in 0..<frames {
                let v: Float
                if interleaved {
                    v = buffers[0].mData!.assumingMemoryBound(to: Float.self)[i * srcChannels + src]
                } else {
                    v = buffers[min(src, buffers.count - 1)].mData!.assumingMemoryBound(to: Float.self)[i]
                }
                out[i * audioChannels + ch] = clip(v)
            }
        }
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private func encode(_ sb: CMSampleBuffer) {
        guard let session, let pixels = sb.imageBuffer else { return }
        var frameProps: CFDictionary?
        if forceKeyframe {
            frameProps = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            forceKeyframe = false
        }
        VTCompressionSessionEncodeFrame(session, imageBuffer: pixels, presentationTimeStamp: sb.presentationTimeStamp,
                                        duration: .invalid, frameProperties: frameProps, infoFlagsOut: nil) { [weak self] status, _, out in
            guard status == noErr, let out, let self else { return }
            self.emit(out)
        }
    }

    private func emit(_ sb: CMSampleBuffer) {
        guard let block = sb.dataBuffer, let fmt = sb.formatDescription else { return }
        let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]]
        let keyframe = !((att?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)

        var sets: [Data] = []
        if keyframe {
            var count = 0
            CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                      nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    sets.append(Data(bytes: ptr, count: size))
                }
            }
        }
        var data = Data(count: CMBlockBufferGetDataLength(block))
        data.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
        onPacket(VideoPacket(keyframe: keyframe, parameterSets: sets, sample: data))
    }
}
