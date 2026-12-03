import Foundation

/// What kind of address an AI flow goes to.
public enum DestinationClass: String, Sendable {
    /// A fake address from the router or a VPN app: the flow is carried by the VPN, whose exit
    /// only a check from outside can tell.
    case fakeip
    /// An address the AI service owns (Anthropic's networks).
    case realAI = "real-ai"
    /// A front shared with other sites (Cloudflare, Google), known as AI by the flow's name.
    case shared
    /// Not AI: let go.
    case other
}

public struct Destination: Equatable, Sendable {
    public var kind: DestinationClass
    public var service: String?
    public init(_ kind: DestinationClass, _ service: String? = nil) { self.kind = kind; self.service = service }
}

/// Which way a flow leaves the Mac, from the routing table.
public enum PathKind: String, Sendable {
    /// A VPN tunnel on this Mac (utun, ipsec, ppp…).
    case tunnel
    /// Wi-Fi, Ethernet, a phone's hotspot: straight to the router.
    case physical
    case loopback
    case unknown

    public init(interface: String?) {
        guard let name = interface else { self = .unknown; return }
        if name.hasPrefix("lo") { self = .loopback }
        else if ["utun", "ipsec", "ppp", "tun", "tap", "wg", "gif", "zt"].contains(where: name.hasPrefix) { self = .tunnel }
        else { self = .physical }
    }
}

/// What the filter does with a flow (stage 1 only writes it down).
public enum FilterPlan: Equatable, Sendable {
    case allow
    /// Dropped before it leaves; the reason goes to the log.
    case drop(String)
    /// Paused until a check of the exit that started after the flow arrived has finished.
    case probe

    public var text: String {
        switch self {
        case .allow: return "allow"
        case .drop(let reason): return "drop (\(reason))"
        case .probe: return "check exit"
        }
    }
}

public enum FilterDecision {
    /// Where a flow goes. `name` is the app's own name for the host, or the name in its TLS
    /// handshake; nil when neither is known yet: then the answer is nil, and the flow's first
    /// bytes are to be read for the name.
    public static func classify(ip: String, name: String?, list: AIList) -> Destination? {
        let byName = name.flatMap(list.service(forName:))
        if list.isFake(ip) {
            guard let name else { return nil }
            return byName.map { Destination(.fakeip, $0) } ?? Destination(.other, name.isEmpty ? nil : name)
        }
        if let owner = list.service(forAddress: ip) { return Destination(.realAI, owner) }
        if let byName { return Destination(.shared, byName) }
        if name == nil, list.isShared(ip) { return nil }
        return Destination(.other)
    }

    /// The rule: an AI flow must go to a fake address (the router's VPN carries it) or through a
    /// tunnel on this Mac. A real AI address straight out of Wi-Fi or Ethernet is a leak, known
    /// before the first packet. Everything that may go out is held for a fresh check of its
    /// exit, which no address on the Mac can show (the router's VPN may switch servers).
    /// QUIC (UDP) to AI is dropped: browsers fall back to TCP, whose name can be read.
    public static func plan(_ destination: Destination, path: PathKind, udp: Bool) -> FilterPlan {
        switch destination.kind {
        case .other: return .allow
        case .fakeip: return udp ? .drop("quic") : .probe
        case .realAI, .shared:
            switch path {
            case .tunnel: return udp ? .drop("quic") : .probe
            case .physical: return .drop("leak: real address outside the VPN")
            case .loopback, .unknown: return .drop("no route")
            }
        }
    }

    /// The guard's own judgement of a check, plus "a new address waits for an answer" when the
    /// person asked for that and some addresses are known already.
    public static func judge(_ exit: RouteExit?, _ config: FilterConfig) -> RouteVerdict {
        let verdict = RouteVerdict.judge(exit, forbidden: Set(config.forbidden), refused: Set(config.refused))
        if verdict == .ok, config.holdNew, !config.known.isEmpty, let exit, !config.known.contains(exit.ip) { return .unknown }
        return verdict
    }

    public static func after(_ verdict: RouteVerdict) -> FilterPlan { verdict == .ok ? .allow : .drop(verdict.rawValue) }

    /// The app a process belongs to, for the log: "/Applications/Claude.app/…/Claude Helper" → "Claude";
    /// "~/.local/share/claude/versions/2.1.335" (Claude Code names its binary after its version) → "claude".
    public static func appName(_ path: String) -> String {
        let parts = path.split(separator: "/")
        if let app = parts.first(where: { $0.hasSuffix(".app") }) { return String(app.dropLast(4)) }
        let named = parts.reversed().first { !($0.first?.isNumber ?? true) && $0 != "versions" && $0 != "bin" }
        return named.map(String.init) ?? parts.last.map(String.init) ?? "?"
    }
}

/// Zero-window checks: a flow waits for a check that started after it arrived; flows arriving
/// together share one (a burst costs one check; flows arriving while one runs wait for the next).
/// Not thread-safe: call `join` and finish `run` on one serial queue.
public final class ProbeBatcher<Result> {
    private let run: (@escaping (Result) -> Void) -> Void
    private var running = false
    private var next: [(Result) -> Void] = []
    /// Checks started, for the log.
    public private(set) var started = 0

    public init(_ run: @escaping (@escaping (Result) -> Void) -> Void) { self.run = run }

    public func join(_ done: @escaping (Result) -> Void) {
        next.append(done)
        if !running { start() }
    }

    private func start() {
        running = true
        started += 1
        let batch = next
        next = []
        run { [self] result in
            running = false
            if !next.isEmpty { start() }
            batch.forEach { $0(result) }
        }
    }
}
