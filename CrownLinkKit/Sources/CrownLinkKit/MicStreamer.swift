import AVFoundation
import Foundation

/// Sends the phone microphone to a computer, for one `mediaStart` of the Mic feature. The
/// runtime encodes the 48 kHz mono PCM with Opus.
public final class MicStreamer: @unchecked Sendable {
    public let start: MediaStart
    private let runtime: LLTSRuntime
    private let engine = AVAudioEngine()

    public init(runtime: LLTSRuntime, start: MediaStart) {
        self.runtime = runtime
        self.start = start
    }

    public func begin() async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw LLTSError(description: "CrownLink may not use the microphone. Allow it in Settings.")
        }
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playAndRecord, mode: .voiceChat, options: [.mixWithOthers, .allowBluetooth, .defaultToSpeaker])
        try audio.setActive(true)

        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat)
        else { throw LLTSError(description: "The microphone format cannot be converted") }
        let runtime = runtime, peer = start.peer, index = start.index
        input.installTap(onBus: 0, bufferSize: 960, format: inputFormat) { buffer, _ in
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * 48_000 / inputFormat.sampleRate) + 64
            guard let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
            var given = false
            var failure: NSError?
            _ = converter.convert(to: converted, error: &failure) { _, state in
                if given {
                    state.pointee = .noDataNow
                    return nil
                }
                given = true
                state.pointee = .haveData
                return buffer
            }
            guard failure == nil, let samples = converted.int16ChannelData?[0] else { return }
            try? runtime.pushAudio(peer: peer, index: index,
                                   samples: UnsafeBufferPointer(start: samples, count: Int(converted.frameLength)))
        }
        engine.prepare()
        try engine.start()
    }

    public func end() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
