// TCP transport for lanes, on Network.framework.
//
// Every FFSP lane is one TCP connection carrying frames back to back (8-byte header, body, tag).
// The phone always dials: the first lane to fileshare-linux's Wi-Fi listener (port 7423), and any
// further lane to the "host:port" endpoint a LaneInvite names. Each connection is pinned to one
// kind of interface so the scheduler really stripes over two physical links:
//
//   Medium.wifiInfra     -> requiredInterfaceType = .wifi
//   Medium.usbAccessory  -> bound to the phone's Personal Hotspot address (USB tethering, ipheth on Linux)
//
// USB lane on iOS: with Personal Hotspot over USB the iPhone side of the link is the hotspot bridge
// (bridge100, 172.20.10.1/28). It is not .wiredEthernet, and NWPathMonitor does not list it in
// availableInterfaces (it is not a path to the internet), so pinning by interface type leaves the
// lane with no usable interface. Instead the USB lane is bound to the phone's own address on the
// subnet that holds the invite's host (found with getifaddrs); the kernel's subnet route then
// carries it over the cable. `InterfacePicker` is only a fallback when no such address exists.

#if canImport(Network)
import Foundation
import Network

public enum LaneRoute: Sendable, Equatable, CustomStringConvertible {
    case wifi
    case wired
    /// Let the system route (used by tests on the simulator / loopback).
    case any

    public var description: String {
        switch self {
        case .wifi: return "Wi-Fi"
        case .wired: return "USB"
        case .any: return "any interface"
        }
    }

    public init(medium: Medium) {
        switch medium {
        case .usbAccessory: self = .wired
        case .loopback: self = .any
        default: self = .wifi
        }
    }
}

/// Finds the interface for a route, including the USB-tether fallback described above.
public final class InterfacePicker: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "ffsp.interfaces")
    private let lock = NSLock()
    private var interfaces: [NWInterface] = []

    public init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.lock(); self.interfaces = path.availableInterfaces; self.lock.unlock()
        }
        monitor.start(queue: queue)
    }

    deinit { monitor.cancel() }

    public var available: [NWInterface] { lock.lock(); defer { lock.unlock() }; return interfaces }

    /// Wired-looking interface for USB tethering: a real .wiredEthernet first, then a bridge.
    public func wiredInterface() -> NWInterface? {
        let all = available
        if let wired = all.first(where: { $0.type == .wiredEthernet }) { return wired }
        return all.first { $0.name.hasPrefix("bridge") || ($0.type == .other && $0.name.hasPrefix("en")) }
    }
}

/// Local IPv4 addresses, read with getifaddrs (sees the hotspot bridge, unlike NWPathMonitor).
public enum LocalIPv4 {
    /// The up, non-loopback local interface whose IPv4 subnet contains `host`, and its address.
    public static func address(onSubnetOf host: String) -> (interface: String, address: String)? {
        var target = in_addr()
        guard inet_pton(AF_INET, host, &target) == 1 else { return nil }
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let ifa = entry.pointee
            guard let addr = ifa.ifa_addr, let mask = ifa.ifa_netmask,
                  addr.pointee.sa_family == sa_family_t(AF_INET),
                  ifa.ifa_flags & UInt32(IFF_UP) != 0,
                  ifa.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let a = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            guard m != 0, a & m == target.s_addr & m else { continue }
            var local = in_addr(s_addr: a)
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &local, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            return (String(cString: ifa.ifa_name), String(cString: buffer))
        }
        return nil
    }
}

public enum TransportError: Error, Sendable {
    case noInterface(LaneRoute)
    case failed(String)
    case closed
    case timedOut
}

/// One TCP connection, read as exact-length pieces and written in call order.
public final class FramedConnection: @unchecked Sendable {
    public let connection: NWConnection
    public let route: LaneRoute

    public convenience init(host: String, port: UInt16, route: LaneRoute, picker: InterfacePicker? = nil) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { throw TransportError.failed("bad port \(port)") }
        self.init(endpoint: .hostPort(host: NWEndpoint.Host(host), port: nwPort), route: route, picker: picker)
    }

    /// Opens to any endpoint, such as a service that local network discovery found.
    public init(endpoint: NWEndpoint, route: LaneRoute, picker: InterfacePicker? = nil) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.prohibitedInterfaceTypes = [.cellular] // never let a lane fall back to mobile data
        switch route {
        case .wifi:
            #if !targetEnvironment(simulator)
            params.requiredInterfaceType = .wifi // the simulator reports no Wi-Fi interface
            #endif
        case .wired:
            if case let .hostPort(.ipv4(host), _) = endpoint,
               let local = LocalIPv4.address(onSubnetOf: "\(host)".components(separatedBy: "%")[0]),
               let ip = IPv4Address(local.address) {
                // e.g. 172.20.10.1 on bridge100: the subnet route sends this over the USB cable.
                params.requiredLocalEndpoint = .hostPort(host: .ipv4(ip), port: .any)
            } else if let iface = picker?.wiredInterface() {
                params.requiredInterface = iface
            }
            // No interface-type pin: iOS does not type the hotspot bridge as wired, and a
            // .wiredEthernet requirement (or a .wifi prohibition) leaves the lane unsatisfiable.
        case .any:
            break
        }
        connection = NWConnection(to: endpoint, using: params)
        self.route = route
    }

    /// The address the connection reached, without the interface scope, once it is ready.
    public var remoteHost: String? {
        guard case let .hostPort(host, _) = connection.currentPath?.remoteEndpoint else { return nil }
        switch host {
        case let .ipv4(address): return "\(address)".components(separatedBy: "%")[0]
        case let .ipv6(address): return "\(address)".components(separatedBy: "%")[0]
        case let .name(name, _): return name
        @unknown default: return nil
        }
    }

    /// Parses "host:port" (IPv6 as "[addr]:port"), the LaneInvite endpoint format.
    public static func split(endpoint: String) -> (host: String, port: UInt16)? {
        guard let colon = endpoint.lastIndex(of: ":"), let port = UInt16(endpoint[endpoint.index(after: colon)...]) else { return nil }
        var host = String(endpoint[..<colon])
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return (host, port)
    }

    public func open(timeout: Duration = .seconds(10)) async throws {
        do { try await race(timeout) } catch { connection.cancel(); throw error }
    }

    private func race(_ timeout: Duration) async throws {
        let waitReason = Box<String>()
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    let once = OnceFlag()
                    self.connection.stateUpdateHandler = { state in
                        switch state {
                        case .ready: if once.claim() { cont.resume() }
                        case .failed(let e): if once.claim() { cont.resume(throwing: TransportError.failed("\(e)")) }
                        case .waiting(let e):
                            // Not fatal: iOS waits here while the Local Network prompt is up or a
                            // path is coming up. Keep the reason for the timeout's error.
                            waitReason.set("\(e)")
                        case .cancelled:
                            if once.claim() {
                                if let reason = waitReason.get() { cont.resume(throwing: TransportError.failed("waiting: \(reason)")) }
                                else { cont.resume(throwing: TransportError.closed) }
                            }
                        default: break
                        }
                    }
                    self.connection.start(queue: DispatchQueue(label: "ffsp.lane"))
                }
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                self.connection.cancel() // resumes the waiting child so the group can finish
                if let reason = waitReason.get() { throw TransportError.failed("waiting: \(reason)") }
                throw TransportError.timedOut
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    /// Enqueues synchronously (so frames hit the socket in call order), then waits for the send.
    public func send(_ bytes: [UInt8]) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: Data(bytes), completion: .contentProcessed { error in
                if let error { cont.resume(throwing: TransportError.failed("\(error)")) } else { cont.resume() }
            })
        }
    }

    public func receive(exactly n: Int) async throws -> [UInt8] {
        if n == 0 { return [] }
        var out: [UInt8] = []
        out.reserveCapacity(n)
        while out.count < n {
            let piece: [UInt8] = try await withCheckedThrowingContinuation { cont in
                connection.receive(minimumIncompleteLength: 1, maximumLength: n - out.count) { data, _, isComplete, error in
                    if let error { cont.resume(throwing: TransportError.failed("\(error)")) }
                    else if let data, !data.isEmpty { cont.resume(returning: [UInt8](data)) }
                    else if isComplete { cont.resume(throwing: TransportError.closed) }
                    else { cont.resume(returning: []) }
                }
            }
            out += piece
        }
        return out
    }

    /// Reads one frame: (header bytes, body+tag bytes).
    public func receiveFrame() async throws -> ([UInt8], [UInt8]) {
        let header = try await receive(exactly: FFSP.headerLength)
        let h = try FrameHeader(parsing: header)
        return (header, try await receive(exactly: h.trailingLength))
    }

    public func close() { connection.cancel() }
}

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T?
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
    func get() -> T? { lock.lock(); defer { lock.unlock() }; return value }
}

final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}
#endif
