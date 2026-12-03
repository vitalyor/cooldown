import Darwin
import Foundation

/// Which interface the kernel would send a packet to an address through (`route -n get`), asked
/// over the routing socket with RTM_GET.
public enum RouteLookup {
    public static func interface(for ip: String) -> String? {
        var destination = [UInt8]()
        var v4 = sockaddr_in(), v6 = sockaddr_in6()
        if inet_pton(AF_INET, ip, &v4.sin_addr) == 1 {
            v4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            v4.sin_family = sa_family_t(AF_INET)
            destination = withUnsafeBytes(of: &v4) { Array($0) }
        } else if inet_pton(AF_INET6, ip, &v6.sin6_addr) == 1 {
            v6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            v6.sin6_family = sa_family_t(AF_INET6)
            destination = withUnsafeBytes(of: &v6) { Array($0) }
        } else { return nil }
        // Asking for RTA_IFP as well makes the kernel name the interface in the answer.
        var link = sockaddr_dl()
        link.sdl_len = UInt8(MemoryLayout<sockaddr_dl>.size)
        link.sdl_family = sa_family_t(AF_LINK)
        let ifp = withUnsafeBytes(of: &link) { Array($0) }

        let fd = socket(PF_ROUTE, SOCK_RAW, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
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
        guard message.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == message.count else { return nil }

        var buffer = [UInt8](repeating: 0, count: 2048)
        for _ in 0..<20 {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            guard count >= MemoryLayout<rt_msghdr>.size else { return nil }
            let reply = buffer.withUnsafeBytes { $0.loadUnaligned(as: rt_msghdr.self) }
            guard reply.rtm_seq == seq, reply.rtm_pid == getpid(), reply.rtm_type == UInt8(RTM_GET) else { continue }
            guard reply.rtm_errno == 0, reply.rtm_index > 0 else { return nil }
            var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE) + 1)
            return if_indextoname(UInt32(reply.rtm_index), &name) != nil ? String(cString: name) : nil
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
