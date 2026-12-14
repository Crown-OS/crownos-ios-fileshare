import Foundation

/// The mDNS half of llts discovery: `_llts._udp` services with the beacon in TXT key "b" (hex)
/// and the llts port in "p", the same records crownlink-linux announces and browses.
/// Use it from the main thread: NetService calls back on the run loop that started it.
public final class LLTSBonjour: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    public typealias Sighting = (beacon: [UInt8], addresses: [String], seen: Bool)

    /// A computer's beacon was seen at these "ip:port" addresses, or went away.
    public var onSighting: ((Sighting) -> Void)?

    private static let type = "_llts._udp."
    private let browser = NetServiceBrowser()
    private var resolving: [NetService] = []
    private var sightings: [String: Sighting] = [:]
    private var published: [NetService] = []

    public func start() {
        browser.delegate = self
        browser.searchForServices(ofType: Self.type, inDomain: "local.")
    }

    public func stop() {
        browser.stop()
        unpublish()
    }

    /// Announces this phone's beacons (hex, from an `advertisingChanged` event) on `port`.
    public func advertise(beacons: [String], port: UInt16) {
        unpublish()
        published = beacons.map { beacon in
            let service = NetService(domain: "local.", type: Self.type,
                                     name: "crownlink-\(beacon.prefix(12))", port: Int32(port))
            service.setTXTRecord(NetService.data(fromTXTRecord: [
                "b": Data(beacon.utf8),
                "p": Data(String(port).utf8),
            ]))
            service.publish()
            return service
        }
    }

    private func unpublish() {
        published.forEach { $0.stop() }
        published = []
    }

    // MARK: NetServiceBrowserDelegate

    public func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard !published.contains(where: { $0.name == service.name }) else { return }
        service.delegate = self
        resolving.append(service)
        service.resolve(withTimeout: 5)
    }

    public func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard let last = sightings.removeValue(forKey: service.name) else { return }
        onSighting?((last.beacon, last.addresses, false))
    }

    // MARK: NetServiceDelegate

    public func netServiceDidResolveAddress(_ service: NetService) {
        resolving.removeAll { $0 === service }
        guard let txt = service.txtRecordData() else { return }
        let record = NetService.dictionary(fromTXTRecord: txt)
        guard let hex = record["b"].map({ String(decoding: $0, as: UTF8.self) }),
              let beacon = Self.bytes(hex: hex)
        else { return }
        let port = record["p"].flatMap { UInt16(String(decoding: $0, as: UTF8.self)) } ?? UInt16(service.port)
        let addresses = (service.addresses ?? []).compactMap { Self.ipv4(socketAddress: $0) }.map { "\($0):\(port)" }
        guard !addresses.isEmpty else { return }
        let sighting: Sighting = (beacon, addresses, true)
        sightings[service.name] = sighting
        onSighting?(sighting)
    }

    public func netService(_ service: NetService, didNotResolve errorDict: [String: NSNumber]) {
        resolving.removeAll { $0 === service }
    }

    // MARK: Helpers

    static func bytes(hex: String) -> [UInt8]? {
        let digits = Array(hex.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        out.reserveCapacity(digits.count / 2)
        var index = 0
        while index < digits.count {
            guard let byte = UInt8(String(decoding: digits[index ..< index + 2], as: UTF8.self), radix: 16) else { return nil }
            out.append(byte)
            index += 2
        }
        return out
    }

    /// IPv4 only: a link-local IPv6 address needs a scope that the llts address parser refuses.
    static func ipv4(socketAddress data: Data) -> String? {
        data.withUnsafeBytes { raw -> String? in
            guard raw.count >= MemoryLayout<sockaddr_in>.size,
                  raw.loadUnaligned(as: sockaddr.self).sa_family == sa_family_t(AF_INET)
            else { return nil }
            var address = raw.loadUnaligned(as: sockaddr_in.self).sin_addr
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &address, &text, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
            return String(cString: text)
        }
    }
}
