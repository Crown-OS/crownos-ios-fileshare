import FFSPKit
import Foundation
import Observation

@MainActor
@Observable
final class SessionModel {
    struct LaneRow: Identifiable, Hashable {
        var id: UInt16
        var medium: Medium
        var route: LaneRoute
    }

    enum Phase: Equatable { case idle, connecting, confirming, linked, failed(String) }

    struct OfferQuestion: Equatable { var name: String; var length: UInt64 }

    var host = UserDefaults.standard.string(forKey: "lastHost") ?? "192.168.1.20"
    var port = "7423"
    var phase: Phase = .idle
    var verificationCode: String?
    var suite: CipherSuite?
    var lanes: [LaneRow] = []
    var progress: Double?
    var progressLabel = ""
    var chunksPerLane: [UInt16: Int] = [:]
    var received: [URL] = []
    var log: [String] = []
    var beacons: [BeaconSighting] = []
    /// Computers that announce themselves on this Wi-Fi network.
    var nearby: [LocalComputer] = []
    var paired: [PairedComputer] = PeerStore.pairedComputers()
    /// An incoming file waiting for the person's yes or no.
    var offer: OfferQuestion?

    private var engine: PeerEngine?
    private var scanner: BeaconScanner?
    private var browser: LocalNetworkBrowser?
    private var peerId: [UInt8]?
    private var offerAnswer: CheckedContinuation<Bool, Never>?
    /// The remembered computer being dialed, whose key must not have changed.
    private var dialing: PairedComputer?

    let inbox: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    var canConnect: Bool {
        switch phase {
        case .idle, .failed: true
        case .connecting, .confirming, .linked: false
        }
    }

    func connect() {
        guard let p = UInt16(port) else { phase = .failed("Port must be a number"); return }
        UserDefaults.standard.set(host, forKey: "lastHost")
        let host = host
        start { engine in try await engine.connect(host: host, port: p, route: .wifi) }
    }

    /// Connects to a computer that local network discovery found. A paired one must keep its key.
    func dial(_ computer: LocalComputer) {
        port = String(computer.port)
        dialing = computer.pairedDevice.flatMap { id in paired.first { $0.deviceId == id } }
        start { engine in try await engine.connect(to: computer) }
    }

    /// A name for a computer in the list: its paired name, or its kind and a short id.
    func title(for computer: LocalComputer) -> String {
        if let id = computer.pairedDevice, let known = paired.first(where: { $0.deviceId == id }) { return known.name }
        let kind = switch computer.advertisement.deviceClass {
        case .laptop: "laptop"
        case .desktop: "desktop"
        case .phone: "phone"
        case .tablet: "tablet"
        case nil: "computer"
        }
        return "CrownOS \(kind) \(computer.advertisement.ephemeralId.hex.prefix(4))"
    }

    private func start(_ open: @escaping @Sendable (PeerEngine) async throws -> Void) {
        phase = .connecting
        lanes = []; verificationCode = nil
        let expected = dialing?.deviceId
        dialing = nil
        Task {
            do {
                var config = PeerEngine.Configuration(staticKey: try PeerStore.staticKey(), inbox: inbox)
                config.suite = .detectFromPeer
                config.knownPeers = PeerStore.pairedComputers().map(\.deviceId)
                config.expectedPeer = expected
                config.acceptOffer = { [weak self] name, length in
                    await self?.askToAccept(name: name, length: length) ?? false
                }
                let engine = PeerEngine(configuration: config)
                self.engine = engine
                Task { for await e in engine.events { self.apply(e) } }
                try await open(engine)
            } catch {
                phase = .failed("\(error)")
            }
        }
    }

    func disconnect() {
        let e = engine
        Task { await e?.disconnect() }
        engine = nil; phase = .idle; lanes = []; verificationCode = nil
        answerOffer(false)
    }

    /// The person compared the code on the computer: true if it matched.
    func confirmLink(_ matches: Bool) {
        let e = engine
        Task { await e?.confirmLink(matches) }
        if !matches { engine = nil; phase = .idle; lanes = []; verificationCode = nil }
    }

    func answerOffer(_ accept: Bool) {
        offer = nil
        offerAnswer?.resume(returning: accept)
        offerAnswer = nil
    }

    private func askToAccept(name: String, length: UInt64) async -> Bool {
        answerOffer(false) // a newer offer replaces an unanswered one
        return await withCheckedContinuation { continuation in
            offerAnswer = continuation
            offer = OfferQuestion(name: name, length: length)
        }
    }

    func send(_ url: URL) {
        guard let engine else { return }
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            // Copy out of the picker's sandbox so the file stays readable for the whole transfer.
            let local = FileManager.default.temporaryDirectory.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: local)
            do {
                try FileManager.default.copyItem(at: url, to: local)
                try await engine.send(file: local)
            } catch {
                log.append("Send failed: \(error)")
            }
        }
    }

    func startScanning() {
        let secrets = paired.map { ($0.deviceId, $0.linkSecret) }
        scanner?.stop()
        let scanner = BeaconScanner(linkSecrets: secrets)
        scanner.onSighting = { s in
            Task { @MainActor in
                self.beacons.removeAll { $0.peripheral == s.peripheral }
                self.beacons.append(s)
            }
        }
        self.scanner = scanner

        browser?.stop()
        let browser = LocalNetworkBrowser(linkSecrets: secrets)
        browser.onChange = { found in
            Task { @MainActor in self.nearby = found }
        }
        browser.onFailure = { reason in
            Task { @MainActor in self.log.append("Local network discovery stopped: \(reason)") }
        }
        browser.start()
        self.browser = browser
    }

    func dial(_ computer: PairedComputer) {
        host = computer.lastHost; port = String(computer.lastPort)
        dialing = computer
        connect()
    }

    private func apply(_ event: PeerEvent) {
        switch event {
        case let .linkRequested(peer, code, _):
            phase = .confirming
            peerId = peer
            verificationCode = String(format: "%06u", code)
            log.append("New computer \(peer.hex.prefix(8)): compare the code before linking")
        case let .linkRefused(peer):
            phase = .idle
            log.append("Did not link with \(peer.hex.prefix(8))")
        case let .linked(peer, code, suite):
            phase = .linked
            peerId = peer
            verificationCode = String(format: "%06u", code)
            self.suite = suite
            let suiteName = suite == .aes256Gcm ? "AES-256-GCM" : "ChaCha20-Poly1305"
            log.append("Linked to \(peer.hex.prefix(8)), \(suiteName)")
            Task {
                let secret = await self.engine?.linkSecret
                if let reached = await self.engine?.remoteHost { self.host = reached }
                if let secret {
                    let name = paired.first { $0.deviceId == peer }?.name ?? host
                    try? PeerStore.remember(PairedComputer(deviceId: peer, linkSecret: secret, lastHost: host,
                                                           lastPort: UInt16(port) ?? FFSP.defaultPort, name: name))
                    paired = PeerStore.pairedComputers()
                    startScanning()
                }
            }
        case let .laneUp(lane, medium, route):
            lanes.append(LaneRow(id: lane, medium: medium, route: route))
            log.append("Lane \(lane) up over \(route)")
        case let .laneDown(lane, reason):
            lanes.removeAll { $0.id == lane }
            log.append("Lane \(lane) closed: \(reason)")
            if lanes.isEmpty { phase = .idle }
        case let .incomingOffer(_, name, length):
            log.append("Receiving \(name) (\(ByteCountFormatter.string(fromByteCount: Int64(length), countStyle: .file)))")
        case let .progress(_, outbound, bytes, total, perLane):
            progress = total == 0 ? 1 : Double(bytes) / Double(total)
            progressLabel = outbound ? "Sending" : "Receiving"
            chunksPerLane = perLane
        case let .received(_, file):
            received.insert(file, at: 0); progress = nil
            log.append("Saved \(file.lastPathComponent)")
        case .sent:
            progress = nil; log.append("Sent")
        case let .ended(_, reason):
            progress = nil; log.append("Transfer ended: \(reason)")
        case let .failed(message):
            log.append(message)
        }
    }
}
