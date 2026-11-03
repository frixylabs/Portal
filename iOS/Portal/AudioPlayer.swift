import AVFoundation
import PortalKit

/// Plays the Mac's sound as it arrives. Keeps at most ~120 ms queued: if the
/// network bunches packets up, old audio is dropped rather than letting the
/// sound drift behind the picture.
final class AudioPlayer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: audioSampleRate, channels: AVAudioChannelCount(audioChannels))!
    private let lock = NSLock()
    private var queuedFrames = 0
    private var running = false
    private let maxQueued = Int(audioSampleRate * 0.12)

    init() {
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    /// Int16 interleaved stereo from the wire.
    func play(_ pcm: Data) {
        let frames = pcm.count / (2 * audioChannels)
        guard frames > 0 else { return }
        lock.lock()
        let backlog = queuedFrames
        lock.unlock()
        if backlog > maxQueued { return }
        if !running { start() }
        guard running, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buf.frameLength = AVAudioFrameCount(frames)
        pcm.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for ch in 0..<audioChannels {
                let dst = buf.floatChannelData![ch]
                for i in 0..<frames { dst[i] = Float(src[i * audioChannels + ch]) / 32768 }
            }
        }
        lock.lock(); queuedFrames += frames; lock.unlock()
        node.scheduleBuffer(buf) { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.queuedFrames -= frames; self.lock.unlock()
        }
    }

    private func start() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setPreferredIOBufferDuration(0.005)
            try AVAudioSession.sharedInstance().setActive(true)
            try engine.start()
            node.play()
            running = true
        } catch {
            running = false
        }
    }

    func stop() {
        guard running else { return }
        node.stop(); engine.stop()
        lock.lock(); queuedFrames = 0; lock.unlock()
        running = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
