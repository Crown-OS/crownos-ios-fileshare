import Foundation

/// A device that this phone is paired with, from a `devicesChanged` event.
public struct LLTSDevice: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let connected: Bool
    /// Features that this phone allows with the device.
    public let enabled: Set<String>
    /// Features that run now.
    public let active: Set<String>
}

/// The stream that a `mediaStart` event opens, and what to encode.
public struct MediaStart: Hashable, Sendable {
    public let peer: String
    public let feature: String
    public let encoder: Bool
    public let index: UInt8
    public let isVideo: Bool
    public let width: Int32
    public let height: Int32
    public let framesPerSecond: Double
    public let bitrateKbps: UInt32
    /// The raw request, for example to see which camera lens the computer asked for.
    public let request: String
}

public enum LLTSEvent: Sendable {
    case ready(deviceId: String, port: UInt16)
    case devices([LLTSDevice])
    case deviceConnected(peer: String, name: String?, connected: Bool)
    case pairingRequest(peer: String, name: String, code: String)
    case pairingResult(peer: String?, accepted: Bool)
    case advertisingChanged(beacons: [String])
    case remoteClipboard(peer: String, text: String)
    case mediaStart(MediaStart)
    case mediaStop(peer: String, feature: String, index: UInt8)
    case featureFailed(peer: String, feature: String, reason: String)
    case error(String)
    case other(String)

    init(json: String) {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let type = object["type"] as? String
        else {
            self = .error("an event that is not JSON: \(json)")
            return
        }
        let peer = object["peer"] as? String ?? ""
        let feature = object["feature"] as? String ?? ""
        switch type {
        case "ready":
            self = .ready(deviceId: object["deviceId"] as? String ?? "",
                          port: (object["port"] as? NSNumber)?.uint16Value ?? 47_470)
        case "devicesChanged":
            let list = object["devices"] as? [[String: Any]] ?? []
            self = .devices(list.compactMap { device in
                guard let id = device["id"] as? String else { return nil }
                return LLTSDevice(id: id,
                                  name: device["name"] as? String ?? String(id.prefix(8)),
                                  connected: device["connected"] as? Bool ?? false,
                                  enabled: Set(device["enabled"] as? [String] ?? []),
                                  active: Set(device["active"] as? [String] ?? []))
            })
        case "deviceConnected":
            self = .deviceConnected(peer: peer, name: object["name"] as? String,
                                    connected: object["connected"] as? Bool ?? false)
        case "pairingRequest":
            self = .pairingRequest(peer: peer, name: object["name"] as? String ?? "",
                                   code: object["code"] as? String ?? "")
        case "pairingResult":
            self = .pairingResult(peer: object["peer"] as? String,
                                  accepted: object["accepted"] as? Bool ?? false)
        case "advertisingChanged":
            self = .advertisingChanged(beacons: object["beacons"] as? [String] ?? [])
        case "remoteState":
            self = Self.remoteState(object, peer: peer)
        case "mediaStart":
            self = Self.mediaStart(object, peer: peer, feature: feature)
        case "mediaStop":
            let stream = object["stream"] as? [String: Any]
            self = .mediaStop(peer: peer, feature: feature,
                              index: (stream?["index"] as? NSNumber)?.uint8Value ?? 0)
        case "featureFailed":
            self = .featureFailed(peer: peer, feature: feature,
                                  reason: String(describing: object["reason"] ?? "unknown"))
        case "error":
            self = .error(object["message"] as? String ?? json)
        default:
            self = .other(type)
        }
    }

    private static func remoteState(_ object: [String: Any], peer: String) -> LLTSEvent {
        guard object["topic"] as? String == "Clipboard",
              let state = object["state"] as? [String: Any],
              (state["mime"] as? String ?? "text/plain").hasPrefix("text/"),
              let content = state["content"] as? [String: Any],
              let text = content["Inline"] as? String
        else { return .other("remoteState") }
        return .remoteClipboard(peer: peer, text: text)
    }

    private static func mediaStart(_ object: [String: Any], peer: String, feature: String) -> LLTSEvent {
        let stream = object["stream"] as? [String: Any] ?? [:]
        let params = object["params"] as? [String: Any] ?? [:]
        func number(_ key: String) -> NSNumber { params[key] as? NSNumber ?? 0 }
        // A request without options, such as the microphone's, is a bare JSON string.
        let request = object["request"]
            .flatMap { try? JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) }
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
        return .mediaStart(MediaStart(
            peer: peer,
            feature: feature,
            encoder: object["role"] as? String == "Encoder",
            index: (stream["index"] as? NSNumber)?.uint8Value ?? 0,
            isVideo: params["kind"] as? String == "video",
            width: number("width").int32Value,
            height: number("height").int32Value,
            framesPerSecond: number("fpsMhz").doubleValue / 1000,
            bitrateKbps: number("bitrateKbps").uint32Value,
            request: request))
    }
}
