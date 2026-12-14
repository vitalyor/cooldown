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

/// What the filter does with a flow.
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
        classify(ip: ip, name: name, matcher: AIMatcher(list))
    }

    /// The same with the list's networks parsed beforehand (the filter, for every flow).
    public static func classify(ip: String, name: String?, matcher: AIMatcher) -> Destination? {
        let byName = name.flatMap(matcher.service(forName:))
        let bytes = CIDR.bytes(ip) ?? []
        if matcher.isFake(bytes) {
            guard let name else { return nil }
            return byName.map { Destination(.fakeip, $0) } ?? Destination(.other, name.isEmpty ? nil : name)
        }
        if let owner = matcher.service(forAddress: bytes) { return Destination(.realAI, owner) }
        if let byName { return Destination(.shared, byName) }
        if name == nil, matcher.isShared(bytes) { return nil }
        return Destination(.other)
    }

    /// The rule: every AI flow is held until a check of its exit that started after it arrived,
    /// and goes out only if the guard would let it. The route on the Mac decides nothing: a
    /// router that tunnels everything sends a real AI address out of Wi-Fi through its VPN
    /// (seen: "leaks" by the route whose exit was a known US address).
    /// QUIC (UDP) to AI is dropped: browsers fall back to TCP, whose name can be read.
    public static func plan(_ destination: Destination, udp: Bool) -> FilterPlan {
        if destination.kind == .other { return .allow }
        return udp ? .drop("quic") : .probe
    }

    /// The guard's own judgement of a check, plus "a new address waits for an answer" when the
    /// person asked for that and some addresses are known already.
    /// An address allowed "only now" for this service counts as known for it (as in the guard).
    public static func judge(_ exit: RouteExit?, _ config: FilterConfig, service: String? = nil) -> RouteVerdict {
        let verdict = RouteVerdict.judge(exit, forbidden: Set(config.forbidden), refused: Set(config.refused))
        if verdict == .ok, config.holdNew, !config.known.isEmpty, let exit, !config.known.contains(exit.ip),
           !(service.flatMap { config.allowedOnce?[$0] }?.contains(exit.ip) ?? false) { return .unknown }
        return verdict
    }

    /// The host whose exit the check asks for a flow: of the guard's own hosts for the service,
    /// the one nearest the flow's name (per-site VPN rules may route them apart). A service the
    /// guard does not know is asked along the flow's own name.
    public static func probeHost(service: String, name: String?) -> String {
        let name = (name ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        func under(_ domain: String) -> Bool { name == domain || name.hasSuffix("." + domain) }
        switch service {
        case "anthropic": return under("claude.ai") ? "claude.ai" : "api.anthropic.com"
        case "openai": return under("openai.com") ? "api.openai.com" : "chatgpt.com"
        // ponytail: behind a fake address Google is asked at youtube.com's, which per-site VPN rules
        // may send another way; at a real address it is asked there (`probeAddress`).
        case "google": return "www.youtube.com"
        default: return name
        }
    }

    /// The address to ask that host at: the flow's own, since a router may send a service's real
    /// address another way than its name (seen: ChatGPT's name through the VPN, its real address
    /// straight out). nil: by name, for a flow the app opened by name and for a fake address, which
    /// stands for one name only.
    public static func probeAddress(_ destination: Destination, ip: String) -> String? {
        destination.kind == .fakeip || CIDR.bytes(ip) == nil ? nil : ip
    }

    /// Before the app has handed over the guard's settings (the filter's first start): its
    /// default forbidden countries, nothing refused or known.
    public static let fallback = FilterConfig(forbidden: ["RU", "BY", "CN", "HK", "MO", "IR", "KP", "CU", "SY"], refused: [], known: [],
                                              holdNew: false, list: nil)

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

/// The routine allows (a quick check that said ok) summed per app, service and path for a
/// minute: one line in filter.log instead of dozens. Drops, other verdicts and slow checks keep
/// their own lines. Not thread-safe: the caller locks.
public struct FlowTally: Sendable {
    struct Key: Hashable, Sendable { var app: String, service: String, via: String }
    private var counts: [Key: (count: Int, slowest: Double)] = [:]
    private var since: Date?

    public init() {}

    /// A check this quick and fine is routine (a hold of up to half a second goes unnoticed).
    public static func routine(_ verdict: RouteVerdict, delay: TimeInterval) -> Bool { verdict == .ok && delay <= 0.5 }

    public mutating func add(app: String, service: String, via: String, delay: TimeInterval, now: Date) {
        if since == nil { since = now }
        let key = Key(app: app, service: service, via: via)
        let old = counts[key] ?? (0, 0)
        counts[key] = (old.count + 1, max(old.slowest, delay))
    }

    /// The lines for a minute gone by since the first flow counted (none before that).
    public mutating func flush(now: Date, every: TimeInterval = 60) -> [String] {
        guard let since, now.timeIntervalSince(since) >= every || now < since else { return [] }
        let lines = counts.sorted { ($0.key.app, $0.key.service, $0.key.via) < ($1.key.app, $1.key.service, $1.key.via) }.map { key, value in
            "filter: \(key.app) → \(key.service) via \(key.via): \(value.count) allowed in \(max(0, Int(now.timeIntervalSince(since).rounded()))) s, "
                + String(format: "slowest %.2f s", value.slowest)
        }
        counts = [:]
        self.since = nil
        return lines
    }
}
