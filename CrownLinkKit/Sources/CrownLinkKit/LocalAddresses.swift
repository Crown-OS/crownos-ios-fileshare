import Foundation

/// The phone's own IPv4 addresses, read with getifaddrs. NWPathMonitor does not list the
/// hotspot bridge (bridge100, 172.20.10.1) that the USB tether uses, getifaddrs does.
public enum LocalAddresses {
    public static func ipv4() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var found: [String] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET)
            else { continue }
            var ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &ip, &text, socklen_t(INET_ADDRSTRLEN)) != nil {
                found.append(String(cString: text))
            }
        }
        return Array(Set(found)).sorted()
    }
}
