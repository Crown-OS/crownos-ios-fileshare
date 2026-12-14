import CrownLinkKit
import Foundation
import Network
import Observation
import os
import UIKit

/// CrownLink's llts side: clipboard sharing, and the iPhone as a camera and microphone for a
/// CrownOS computer. It runs while the app is open.
@MainActor
@Observable
final class LinkModel {
    struct PairingQuestion: Equatable {
        let peer: String
        let name: String
        let code: String
    }

    /// The features that a newly paired computer gets, until the person changes them.
    static let sharedFeatures = ["Clipboard", "Camera", "Mic"]

    var status = "Starting"
    var deviceId = ""
    var devices: [LLTSDevice] = []
    var pairing: PairingQuestion?
    var notice: String?
    var lastError: String?
    /// What streams to a computer now, for the screen.
    var live: [String] = []

    private var runtime: LLTSRuntime?
    private let bonjour = LLTSBonjour()
    private let pathMonitor = NWPathMonitor()
    private var port: UInt16 = 47_470
    private var cameras: [String: CameraStreamer] = [:]
    private var mics: [String: MicStreamer] = [:]
    private let logger = Logger(subsystem: "org.crownos.CrownLink", category: "link")

    func start() {
        guard runtime == nil else { return }
        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            let config: [String: Any] = [
                "name": UIDevice.current.name,
                "model": "iPhone",
                "class": "Phone",
                "videoCodecs": ["H264"],
                "audioCodecs": ["Opus"],
                "features": Self.sharedFeatures,
            ]
            let json = String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
            let runtime = try LLTSRuntime(configJSON: json, filesDirectory: support.appendingPathComponent("llts"))
            self.runtime = runtime
            Task { for await event in runtime.events { self.apply(event) } }
        } catch {
            status = "CrownLink could not start: \(error)"
        }
    }

    // MARK: Actions

    /// Sends text to the computers that share the clipboard.
    func sendClipboard(_ text: String) {
        let document: [String: Any] = ["mime": "text/plain", "content": ["Inline": text]]
        attempt("Could not send the clipboard") {
            let json = String(decoding: try JSONSerialization.data(withJSONObject: document), as: UTF8.self)
            try runtime?.publishState(topic: "Clipboard", json: json)
            notice = "Sent the clipboard (\(text.count) characters)"
        }
    }

    func pair(with uri: String) {
        let uri = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !uri.isEmpty else { return }
        attempt("Could not pair") {
            try runtime?.scanQR(uri)
            notice = "Pairing…"
        }
    }

    func answerPairing(_ accept: Bool) {
        guard let question = pairing else { return }
        pairing = nil
        attempt("Could not answer the pairing") {
            try runtime?.confirmPairing(peer: question.peer, accept: accept)
        }
    }

    func setFeature(_ feature: String, of device: LLTSDevice, enabled: Bool) {
        attempt("Could not change \(feature)") {
            try runtime?.setFeature(peer: device.id, feature, enabled: enabled)
        }
    }

    func stopStreams() {
        for camera in cameras.values { try? runtime?.stopFeature(peer: camera.start.peer, "Camera") }
        for mic in mics.values { try? runtime?.stopFeature(peer: mic.start.peer, "Mic") }
    }

    func forget(_ device: LLTSDevice) {
        attempt("Could not forget \(device.name)") { try runtime?.forget(peer: device.id) }
    }

    // MARK: Events

    private func apply(_ event: LLTSEvent) {
        switch event {
        case let .ready(id, port):
            deviceId = id
            self.port = port
            status = "Ready on port \(port)"
            startDiscovery()
        case let .devices(list):
            devices = list
            list.forEach(shareDefaultFeatures)
        case let .deviceConnected(peer, name, connected):
            notice = "\(name ?? String(peer.prefix(8))) \(connected ? "connected" : "disconnected")"
        case let .pairingRequest(peer, name, code):
            pairing = PairingQuestion(peer: peer, name: name, code: code)
        case let .pairingResult(_, accepted):
            notice = accepted ? "Paired" : "Pairing did not complete"
        case let .advertisingChanged(beacons):
            bonjour.advertise(beacons: beacons, port: port)
        case let .remoteClipboard(peer, text):
            UIPasteboard.general.string = text
            notice = "Clipboard from \(name(of: peer))"
        case let .mediaStart(start):
            begin(start)
        case let .mediaStop(peer, _, index):
            end(key(peer, index))
        case let .featureFailed(peer, feature, reason):
            lastError = "\(feature) with \(name(of: peer)) failed: \(reason)"
        case let .error(message):
            lastError = message
            logger.error("\(message, privacy: .public)")
        case .other:
            break
        }
    }

    private func startDiscovery() {
        bonjour.onSighting = { [weak self] sighting in
            self?.attempt("Discovery failed") {
                try self?.runtime?.presence(beacon: sighting.beacon, addresses: sighting.addresses, seen: sighting.seen)
            }
        }
        bonjour.start()
        pathMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.reportAddresses() }
        }
        pathMonitor.start(queue: .main)
        reportAddresses()
    }

    private func reportAddresses() {
        attempt("Could not read the network") {
            try runtime?.networkChanged(addresses: LocalAddresses.ipv4())
        }
    }

    /// A computer is new to this phone: share the clipboard, the camera and the microphone with
    /// it once. After that the toggles decide.
    private func shareDefaultFeatures(_ device: LLTSDevice) {
        let key = "llts.shared.\(device.id)"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        for feature in Self.sharedFeatures where !device.enabled.contains(feature) {
            setFeature(feature, of: device, enabled: true)
        }
    }

    // MARK: Camera and microphone

    private func begin(_ start: MediaStart) {
        guard let runtime, start.encoder else { return }
        let id = key(start.peer, start.index)
        let label = "\(start.feature == "Mic" ? "Microphone" : "Camera") to \(name(of: start.peer))"
        Task {
            do {
                if start.isVideo {
                    let camera = CameraStreamer(runtime: runtime, start: start)
                    cameras[id] = camera
                    try await camera.begin()
                } else {
                    let mic = MicStreamer(runtime: runtime, start: start)
                    mics[id] = mic
                    try await mic.begin()
                }
                live.append(label)
                keepAwake()
            } catch {
                lastError = "\(label): \(error)"
                end(id)
                try? runtime.stopFeature(peer: start.peer, start.feature)
            }
        }
    }

    private func end(_ id: String) {
        if let camera = cameras.removeValue(forKey: id) {
            camera.end()
            live.removeAll { $0.hasPrefix("Camera to") && $0.hasSuffix(name(of: camera.start.peer)) }
        }
        if let mic = mics.removeValue(forKey: id) {
            mic.end()
            live.removeAll { $0.hasPrefix("Microphone to") && $0.hasSuffix(name(of: mic.start.peer)) }
        }
        keepAwake()
    }

    /// iOS stops the camera when the screen locks, so the screen stays on while a stream runs.
    private func keepAwake() {
        UIApplication.shared.isIdleTimerDisabled = !cameras.isEmpty || !mics.isEmpty
    }

    // MARK: Helpers

    private func key(_ peer: String, _ index: UInt8) -> String { "\(peer)/\(index)" }

    func name(of peer: String) -> String {
        devices.first { $0.id == peer }?.name ?? String(peer.prefix(8))
    }

    private func attempt(_ what: String, _ body: () throws -> Void) {
        do {
            try body()
        } catch {
            lastError = "\(what): \(error)"
            logger.error("\(what, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }
}
