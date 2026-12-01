import Darwin
import Foundation

/// A PC that answered on the LAN.
struct FoundPC: Equatable {
    let address: String
    let name: String
    let version: UInt16
}

/// Finds the PCs running iScreen on the LAN, so the connection survives the router giving the PC a new
/// address (DHCP: on 18/11 it went from .57 to .59). Broadcasts a probe to the UDP video port; each PC
/// answers with its name, and the answer's source is its address. Format: see Discovery.cs.
enum Discovery {
    private static let magic = Array("iScreen".utf8)

    /// Blocking (up to `timeout`): call it off the main thread. `alsoAsk`: addresses to probe directly
    /// too, e.g. the one typed in the form (helps on networks that drop broadcasts).
    static func find(timeout: TimeInterval = 1.2, alsoAsk: [String] = []) -> [FoundPC] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        var wait = timeval(tv_sec: 0, tv_usec: 50_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))

        var targets = broadcastAddresses() + [in_addr(s_addr: 0xFFFF_FFFF)]
        for host in alsoAsk {
            var a = in_addr()
            if inet_pton(AF_INET, host, &a) == 1 { targets.append(a) }
        }
        let probe = [Proto.udpDiscover] + magic
        var sendAt: [TimeInterval] = [0, 0.3, 0.7] // three tries: UDP may drop one
        var found: [FoundPC] = []
        var buffer = [UInt8](repeating: 0, count: 512)
        let start = Date()
        var deadline = timeout

        while Date().timeIntervalSince(start) < deadline {
            if let next = sendAt.first, Date().timeIntervalSince(start) >= next {
                sendAt.removeFirst()
                for target in targets { sendProbe(probe, to: target, fd: fd) }
            }
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { sa in
                sa.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    buffer.withUnsafeMutableBytes { recvfrom(fd, $0.baseAddress, $0.count, 0, sa, &length) }
                }
            }
            guard n > 0, let pc = parse(Array(buffer[0..<n]), from: from.sin_addr) else { continue }
            if !found.contains(where: { $0.address == pc.address }) {
                found.append(pc)
                // Leave a moment for other PCs to answer, then stop: no need to wait the full timeout.
                deadline = min(deadline, Date().timeIntervalSince(start) + 0.15)
            }
        }
        return found
    }

    /// Which PC to connect to. `typed`: the address in the form (may be stale, or empty);
    /// `rememberedName`: the PC this Mac connected to last time. Nil = keep the typed address.
    static func choose(_ found: [FoundPC], typed: String, rememberedName: String) -> FoundPC? {
        if let same = found.first(where: { $0.address == typed }) { return same }
        if !rememberedName.isEmpty,
           let named = found.first(where: { $0.name.caseInsensitiveCompare(rememberedName) == .orderedSame }) {
            return named
        }
        // Another PC than the one we know: only when we know none, or nothing was typed.
        if typed.isEmpty || rememberedName.isEmpty, found.count == 1 { return found[0] }
        return typed.isEmpty ? found.first : nil
    }

    static func parse(_ p: [UInt8], from: in_addr) -> FoundPC? {
        let header = 1 + magic.count
        guard p.count >= header + 5, p[0] == Proto.udpDiscoverAnswer, Array(p[1..<header]) == magic else { return nil }
        var r = ByteReader(Array(p[header...]))
        let version = r.u16()
        _ = r.u16() // control port: always Proto.controlPort for now
        let name = r.raw(Int(r.u8()))
        guard !r.overflow else { return nil }
        return FoundPC(address: string(from), name: String(decoding: name, as: UTF8.self), version: version)
    }

    private static func sendProbe(_ probe: [UInt8], to address: in_addr, fd: Int32) {
        var to = sockaddr_in()
        to.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        to.sin_family = sa_family_t(AF_INET)
        to.sin_port = Proto.videoPort.bigEndian
        to.sin_addr = address
        _ = withUnsafePointer(to: &to) { sa in
            sa.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                probe.withUnsafeBytes { sendto(fd, $0.baseAddress, $0.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
    }

    /// Directed broadcast (e.g. 192.168.1.255) of every IPv4 network that is up: 255.255.255.255
    /// alone only leaves through the primary interface.
    private static func broadcastAddresses() -> [in_addr] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var out: [in_addr] = []
        for ifa in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ifa.pointee.ifa_flags)
            guard let addr = ifa.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_BROADCAST != 0, flags & IFF_LOOPBACK == 0,
                  let broadcast = ifa.pointee.ifa_dstaddr else { continue } // ifa_broadaddr in C
            let b = broadcast.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            if b.s_addr != 0 { out.append(b) }
        }
        return out
    }

    private static func string(_ address: in_addr) -> String {
        var a = address
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &a, &text, socklen_t(INET_ADDRSTRLEN))
        return String(decoding: text.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
