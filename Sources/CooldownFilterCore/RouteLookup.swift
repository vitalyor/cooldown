import Darwin
import Foundation

/// Which interface the kernel would send a packet to an address through (`route -n get`), asked
/// over the routing socket with RTM_GET.
public enum RouteLookup {
    /// Cached per /24 (IPv4) or /64 (IPv6) for 2 s: a burst of flows to one service asks the
    /// kernel once. ponytail: a VPN routing single addresses apart inside one /24 would be missed
    /// for those 2 s; fine while the answer only goes to the log.
    public static func interface(for ip: String, now: Date = Date()) -> String? {
        guard let key = cacheKey(ip) else { return nil }
        lock.lock()
        if let hit = cache[key], now >= hit.at, now.timeIntervalSince(hit.at) < 2 { lock.unlock(); return hit.name }
        lock.unlock()
        guard let answer = ask(ip) else { return nil } // no answer in time: not cached
        lock.lock()
        if cache.count > 512 { cache.removeAll() }
        cache[key] = (answer, now)
        lock.unlock()
        return answer
    }

    /// "160.79.104.0/24" style keys: the first 3 bytes of IPv4, the first 8 of IPv6.
    public static func cacheKey(_ ip: String) -> String? {
        guard let bytes = CIDR.bytes(ip) else { return nil }
        if bytes.count == 4 { return bytes.prefix(3).map(String.init).joined(separator: ".") + "/24" }
        return bytes.prefix(8).map { String(format: "%02x", $0) }.joined() + "/64"
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: (name: String?, at: Date)] = [:]

    /// The kernel's answer (`.some(nil)`: no route), or nil when none came within a quarter second.
    static func ask(_ ip: String) -> String?? {
        var destination = [UInt8]()
        var family = AF_INET
        var v4 = sockaddr_in(), v6 = sockaddr_in6()
        if inet_pton(AF_INET, ip, &v4.sin_addr) == 1 {
            v4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            v4.sin_family = sa_family_t(AF_INET)
            destination = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, ip, &v6.sin6_addr) == 1 {
            family = AF_INET6
            v6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            v6.sin6_family = sa_family_t(AF_INET6)
            destination = withUnsafeBytes(of: &v6) { Array($0) }
        } else { return nil }
        // Asking for RTA_IFP as well makes the kernel name the interface in the answer.
        var link = sockaddr_dl()
        link.sdl_len = UInt8(MemoryLayout<sockaddr_dl>.size)
        link.sdl_family = sa_family_t(AF_LINK)
        let ifp = withUnsafeBytes(of: &link) { Array($0) }

        // One address family: the socket then hears only that family's routing chatter, far
        // less to read past before the answer.
        let fd = socket(PF_ROUTE, SOCK_RAW, family)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 0, tv_usec: 50_000)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let seq = Int32.random(in: 1...Int32.max)
        var header = rt_msghdr()
        header.rtm_version = UInt8(RTM_VERSION)
        header.rtm_type = UInt8(RTM_GET)
        header.rtm_flags = RTF_UP | RTF_HOST
        header.rtm_addrs = RTA_DST | RTA_IFP
        header.rtm_pid = getpid()
        header.rtm_seq = seq
        // sockaddr_in (16), sockaddr_in6 (28) and sockaddr_dl (20) are already 4-byte aligned.
        header.rtm_msglen = UInt16(MemoryLayout<rt_msghdr>.size + destination.count + ifp.count)
        let message = withUnsafeBytes(of: &header) { Array($0) } + destination + ifp
        guard message.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == message.count else {
            // The kernel refuses at once when it has no route at all.
            return errno == ESRCH ? .some(nil) : nil
        }

        // Other messages may come first (a busy network): read past them until ours, for a
        // quarter second at most.
        let deadline = Date().addingTimeInterval(0.25)
        var buffer = [UInt8](repeating: 0, count: 2048)
        while Date() < deadline {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { continue }
                return nil
            }
            guard count >= MemoryLayout<rt_msghdr>.size else { continue }
            let reply = buffer.withUnsafeBytes { $0.loadUnaligned(as: rt_msghdr.self) }
            guard reply.rtm_seq == seq, reply.rtm_pid == getpid(), reply.rtm_type == UInt8(RTM_GET) else { continue }
            guard reply.rtm_errno == 0, reply.rtm_index > 0 else { return .some(nil) }
            var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
            return .some(if_indextoname(UInt32(reply.rtm_index), &name) != nil ? String(cString: name) : nil)
        }
        return nil
    }
}

/// The server name in a TLS ClientHello (the first bytes a client sends), if there is one.
public enum TLSHello {
    public static func serverName(_ data: Data) -> String? {
        let b = [UInt8](data.prefix(16384))
        var i = 0
        func take(_ n: Int) -> ArraySlice<UInt8>? {
            guard n >= 0, i + n <= b.count else { return nil }
            defer { i += n }
            return b[i..<i + n]
        }
        func number(_ n: Int) -> Int? { take(n)?.reduce(0) { $0 << 8 | Int($1) } }
        // Record: handshake (22); handshake: ClientHello (1).
        guard take(1) == [22], take(2) != nil, number(2) != nil, take(1) == [1], number(3) != nil,
              take(2) != nil, take(32) != nil, let session = number(1), take(session) != nil,
              let suites = number(2), take(suites) != nil, let methods = number(1), take(methods) != nil,
              let extensionsLength = number(2) else { return nil }
        let end = min(b.count, i + extensionsLength)
        while i + 4 <= end {
            guard let type = number(2), let length = number(2) else { return nil }
            guard type == 0 else { _ = take(length); continue }
            // server_name: list length, then entries of type (0 = host name), length, name.
            guard number(2) != nil, take(1) == [0], let nameLength = number(2), let name = take(nameLength) else { return nil }
            return String(bytes: name, encoding: .ascii)
        }
        return nil
    }
}
