import CLLTS
import Foundation

public struct LLTSError: Error, CustomStringConvertible {
    public let description: String
}

/// One running llts runtime: the same runtime as the Android app, through its C surface.
/// The calls are safe from any thread. Events arrive in order on `events`.
public final class LLTSRuntime: @unchecked Sendable {
    public let events: AsyncStream<LLTSEvent>
    private let handle: Int64

    /// `configJSON` is a StartConfig, for example `{"name":"iPhone","videoCodecs":["H264"]}`.
    /// The runtime keeps its identity and the paired devices in `filesDirectory`.
    public init(configJSON: String, filesDirectory: URL) throws {
        try FileManager.default.createDirectory(at: filesDirectory, withIntermediateDirectories: true)
        let handle = llts_start(configJSON, filesDirectory.path)
        guard handle != 0 else { throw Self.lastError() }
        self.handle = handle
        let (events, continuation) = AsyncStream<LLTSEvent>.makeStream()
        self.events = events
        let reader = Thread {
            while let raw = llts_next_event(handle) {
                let json = String(cString: raw)
                llts_string_free(raw)
                continuation.yield(LLTSEvent(json: json))
            }
            continuation.finish()
        }
        reader.name = "llts-events"
        reader.start()
    }

    deinit { stop() }

    public func stop() {
        _ = llts_stop(handle)
    }

    // MARK: Pairing

    public func scanQR(_ uri: String) throws { try check(llts_scan_qr(handle, uri)) }
    public func pairNearby(_ address: String) throws { try check(llts_pair_nearby(handle, address)) }
    public func confirmPairing(peer: String, accept: Bool) throws {
        try check(llts_confirm_pairing(handle, peer, accept))
    }
    public func forget(peer: String) throws { try check(llts_forget(handle, peer)) }

    // MARK: Features and state

    /// Allows or forbids a feature (a `Feature` name such as "Clipboard") with a peer.
    public func setFeature(peer: String, _ feature: String, enabled: Bool) throws {
        try check(llts_set_feature(handle, peer, feature, enabled))
    }
    public func stopFeature(peer: String, _ feature: String) throws {
        try check(llts_stop_feature(handle, peer, feature))
    }
    public func publishState(topic: String, json: String) throws {
        try check(llts_publish_state_json(handle, topic, json))
    }

    // MARK: Discovery

    public func presence(beacon: [UInt8], addresses: [String], seen: Bool) throws {
        let json = try Self.jsonArray(addresses)
        try check(beacon.withUnsafeBufferPointer {
            llts_presence(handle, $0.baseAddress, $0.count, json, seen)
        })
    }
    public func networkChanged(addresses: [String]) throws {
        try check(llts_network_changed(handle, try Self.jsonArray(addresses)))
    }

    // MARK: Camera and microphone

    /// One Annex-B access unit. A keyframe has its SPS and PPS in front of it.
    public func pushVideo(peer: String, index: UInt8, unit: Data, presentedMicros: UInt64, keyframe: Bool) throws {
        try check(unit.withUnsafeBytes { bytes in
            llts_push_video(handle, peer, index, bytes.bindMemory(to: UInt8.self).baseAddress,
                            bytes.count, presentedMicros, keyframe)
        })
    }
    /// 48 kHz mono PCM, in bursts of any length.
    public func pushAudio(peer: String, index: UInt8, samples: UnsafeBufferPointer<Int16>) throws {
        try check(llts_push_audio(handle, peer, index, samples.baseAddress, samples.count))
    }
    /// True once for each keyframe that the computer asks for.
    public func takeKeyframeRequest(peer: String, index: UInt8) -> Bool {
        llts_take_keyframe_request(handle, peer, index) == 1
    }
    /// The bitrate the link carries now, or 0 when the stream is not running.
    public func videoBitrateKbps(peer: String, index: UInt8) -> UInt32 {
        llts_video_bitrate_kbps(handle, peer, index)
    }

    // MARK: Helpers

    private func check(_ status: Int32) throws {
        if status != LLTS_OK { throw Self.lastError() }
    }

    private static func lastError() -> LLTSError {
        guard let raw = llts_last_error() else { return LLTSError(description: "the llts call failed") }
        defer { llts_string_free(raw) }
        return LLTSError(description: String(cString: raw))
    }

    private static func jsonArray(_ strings: [String]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: strings), as: UTF8.self)
    }
}
