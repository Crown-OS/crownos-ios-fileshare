// Local network discovery (mDNS / DNS-SD) with Network.framework.
//
// While fileshare-linux waits for a phone on Wi-Fi, it publishes "_crowncrate._tcp" records:
// one for each paired device, which only that device can recognise, and one with the TXT key
// pair=1 for a device that is not paired yet. Each record has the beacon (d=) and the port (p=).
// The phone connects to the service endpoint itself, so it never needs the computer's address.

#if canImport(Network)
import Foundation
import Network

public struct LocalComputer: Sendable, Identifiable {
    /// The DNS-SD instance name. It comes from the ephemeral id, so it changes every 15 minutes.
    public var id: String { serviceName }
    public var serviceName: String
    public var endpoint: NWEndpoint
    public var advertisement: Discovery.Advertisement
    public var port: UInt16
    /// The record for a device that is not paired yet.
    public var opensPairing: Bool
    /// Device id of the paired computer this record belongs to, if any.
    public var pairedDevice: [UInt8]?
}

public final class LocalNetworkBrowser: @unchecked Sendable {
    private let browser: NWBrowser
    /// (device id, link secret) for every computer paired before.
    private let linkSecrets: [([UInt8], [UInt8])]
    /// Called with every record that is useful to this phone, each time the set changes.
    public var onChange: (@Sendable ([LocalComputer]) -> Void)?
    public var onFailure: (@Sendable (String) -> Void)?

    public init(linkSecrets: [([UInt8], [UInt8])]) {
        self.linkSecrets = linkSecrets
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        browser = NWBrowser(for: .bonjourWithTXTRecord(type: Discovery.bonjourType, domain: nil), using: parameters)
    }

    public func start() {
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            self.onChange?(results.compactMap(self.computer(from:)).sorted { $0.serviceName < $1.serviceName })
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case let .failed(error) = state { self?.onFailure?("\(error)") }
        }
        browser.start(queue: DispatchQueue(label: "ffsp.mdns"))
    }

    public func stop() { browser.cancel() }

    /// Keeps a record only if this phone can use it: a paired computer's own record, or a
    /// pairing record. The other link records belong to other devices.
    private func computer(from result: NWBrowser.Result) -> LocalComputer? {
        guard case let .service(name, _, _, _) = result.endpoint,
              case let .bonjour(txt) = result.metadata,
              let (advertisement, port) = Discovery.parseTXT(txt.dictionary) else { return nil }
        let paired = linkSecrets.first { advertisement.matches(linkSecret: $0.1) }?.0
        let opensPairing = txt.dictionary["pair"] == "1"
        guard paired != nil || opensPairing else { return nil }
        return LocalComputer(serviceName: name, endpoint: result.endpoint, advertisement: advertisement,
                             port: port, opensPairing: opensPairing, pairedDevice: paired)
    }
}
#endif
