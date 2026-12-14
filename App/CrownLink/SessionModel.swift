import FFSPKit
import Foundation
import Observation
import os
#if canImport(UIKit)
import UIKit
#endif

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
    /// Fraction done; nil while a step has no measurable progress (shown as a spinner).
    var progress: Double?
    var progressLabel = ""
    var progressDetail = ""
    /// Preparing, offering, sending or receiving a file.
    var busy = false
    /// Why the last transfer failed, shown under the progress bar.
    var transferError: String?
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
    private var transferStart: Date?
    /// Mirrors the on-screen log to the system log: `idevicesyslog | grep CrownLink` on Linux.
    private let logger = Logger(subsystem: "org.crownos.CrownLink", category: "session")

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
        finishTransfer()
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
        guard let engine, !busy else { return }
        transferError = nil
        setBusy(true)
        progress = 0
        progressLabel = "Preparing \(url.lastPathComponent)"
        progressDetail = "Opening the file"
        note("Preparing \(url.lastPathComponent)")
        Task {
            // Read the picked file in place: copying 1 GB into the app first took minutes with no
            // feedback. The security scope stays open until the send has finished.
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                try await engine.send(file: url)
            } catch {
                // A decline already set a clearer reason through .ended; keep that one.
                if transferError == nil { transferError = "Send failed: \(error)" }
                note("Send failed: \(error)")
                finishTransfer()
            }
        }
    }

    private func note(_ line: String) {
        log.append(line)
        logger.notice("\(line, privacy: .public)")
    }

    private func setBusy(_ on: Bool) {
        busy = on
        #if canImport(UIKit)
        // A locked screen suspends the app, which drops both lanes in the middle of a transfer.
        UIApplication.shared.isIdleTimerDisabled = on
        #endif
    }

    private func finishTransfer() {
        progress = nil; progressLabel = ""; progressDetail = ""; transferStart = nil
        setBusy(false)
    }

    private static func size(_ n: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file)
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
            note("New computer \(peer.hex.prefix(8)): compare the code before linking")
        case let .linkRefused(peer):
            phase = .idle
            note("Did not link with \(peer.hex.prefix(8))")
        case let .linked(peer, code, suite):
            phase = .linked
            peerId = peer
            verificationCode = String(format: "%06u", code)
            self.suite = suite
            let suiteName = suite == .aes256Gcm ? "AES-256-GCM" : "ChaCha20-Poly1305"
            note("Linked to \(peer.hex.prefix(8)), \(suiteName)")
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
            note("Lane \(lane) up over \(route)")
        case let .laneDown(lane, reason):
            lanes.removeAll { $0.id == lane }
            note("Lane \(lane) closed: \(reason)")
            if lanes.isEmpty {
                phase = .idle
                if busy { transferError = "Every lane closed during the transfer" }
                finishTransfer()
            }
        case let .incomingOffer(_, name, length):
            note("Receiving \(name) (\(ByteCountFormatter.string(fromByteCount: Int64(length), countStyle: .file)))")
        case let .preparing(name, bytes, total):
            progress = total == 0 ? 1 : Double(bytes) / Double(total)
            progressLabel = "Preparing \(name)"
            progressDetail = "Checksummed \(Self.size(bytes)) of \(Self.size(total))"
        case let .offered(_, name, length):
            progress = nil
            progressLabel = "Waiting for the computer to accept \(name)"
            progressDetail = "\(Self.size(length)). Answer the prompt in fileshare-linux."
            note("Offered \(name) (\(Self.size(length)))")
        case let .progress(_, outbound, bytes, total, perLane):
            if transferStart == nil { transferStart = Date(); transferError = nil; setBusy(true) }
            progress = total == 0 ? 1 : Double(bytes) / Double(total)
            progressLabel = outbound ? "Sending" : "Receiving"
            var detail = "\(Self.size(bytes)) of \(Self.size(total))"
            if let start = transferStart {
                let seconds = Date().timeIntervalSince(start)
                if seconds > 0.5 { detail += " · \(Self.size(UInt64(Double(bytes) / seconds)))/s" }
            }
            progressDetail = detail
            chunksPerLane = perLane
        case let .received(_, file):
            received.insert(file, at: 0)
            note("Saved \(file.lastPathComponent)")
            finishTransfer()
        case .sent:
            note("Sent")
            finishTransfer()
        case let .ended(_, reason):
            transferError = "Transfer ended: \(reason)"
            note("Transfer ended: \(reason)")
            finishTransfer()
        case let .failed(message):
            note(message)
        }
    }
}
