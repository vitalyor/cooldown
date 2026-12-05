import CooldownFilterCore
import Darwin
import Foundation
import Network
import NetworkExtension
import os

/// The content filter. Only AI destinations (and the canary) reach it — its rules leave every
/// other flow to the system — and in stage 1 it lets every flow through at once: it works out
/// what it would have done (drop a leak at once, or hold the flow until a fresh check of the
/// exit) and writes that down with the delay the hold would have cost.
@objc(FilterDataProvider)
final class FilterDataProvider: NEFilterDataProvider {
    override func startFilter(completionHandler: @escaping (Error?) -> Void) {
        Watch.shared.provider = self
        Watch.shared.note("filter: started (watch only)")
        apply(Watch.settings(Watch.shared.list)) { error in
            if let error { Watch.shared.note("filter: rules not applied: \(error.localizedDescription)") }
            completionHandler(error)
        }
    }

    override func stopFilter(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        Watch.shared.note("filter: stopped (\(reason.rawValue))")
        completionHandler()
    }

    override func handleNewFlow(_ flow: NEFilterFlow) -> NEFilterNewFlowVerdict {
        guard let socket = flow as? NEFilterSocketFlow, socket.direction == .outbound,
              let endpoint = socket.remoteFlowEndpoint, let (ip, port) = Self.address(endpoint) else { return .allow() }
        if ip == FilterLink.canaryHost {
            Watch.shared.canarySeen()
            return .drop()
        }
        // Classified first: most flows on the shared fronts are not AI, and need nothing more.
        let seen = Seen(id: flow.identifier, at: Date(), token: flow.sourceAppAuditToken, ip: ip, port: port,
                        udp: socket.socketProtocol == IPPROTO_UDP, name: socket.remoteHostname)
        let destination = FilterDecision.classify(ip: ip, name: seen.name, matcher: Watch.shared.matcher)
        if destination == nil, seen.name == nil, !seen.udp {
            // A shared front or a fake address: the name in the TLS handshake decides.
            Watch.shared.waiting(seen)
            return .filterDataVerdict(withFilterInbound: false, peekInboundBytes: 0, filterOutbound: true, peekOutboundBytes: 4096)
        }
        if let destination, destination.kind != .other { Watch.shared.judge(seen, destination, name: seen.name) }
        return .allow()
    }

    override func handleOutboundData(from flow: NEFilterFlow, readBytesStartOffset offset: Int, readBytes: Data) -> NEFilterDataVerdict {
        if let seen = Watch.shared.peeked(flow.identifier) {
            let name = TLSHello.serverName(readBytes) ?? ""
            if let destination = FilterDecision.classify(ip: seen.ip, name: name, matcher: Watch.shared.matcher), destination.kind != .other {
                Watch.shared.judge(seen, destination, name: name)
            }
        }
        return .allow()
    }

    /// The flow's remote address as text, and its port.
    static func address(_ endpoint: Network.NWEndpoint) -> (ip: String, port: UInt16)? {
        guard case .hostPort(let host, let port) = endpoint else { return nil }
        switch host {
        case .ipv4(let address): return ("\(address)", port.rawValue)
        case .ipv6(let address): return ("\(address)", port.rawValue)
        case .name(let name, _): return (name, port.rawValue)
        @unknown default: return nil
        }
    }
}

/// The app a flow comes from (from its audit token), and whether it is one of the VPN guard's
/// own curl checks (Cooldown's child), which the filter leaves alone.
struct Source {
    var name = "?"
    var ownCheck = false

    init(_ token: Data?) {
        guard let token, token.count >= 32 else { return }
        let pid = token.withUnsafeBytes { $0.load(fromByteOffset: 20, as: pid_t.self) } // audit_token_t.val[5]
        guard pid > 0, pid != getpid() else { ownCheck = pid == getpid(); return }
        let path = Self.path(pid)
        name = FilterDecision.appName(path)
        if path == "/usr/bin/curl" {
            var info = proc_bsdinfo()
            if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) > 0 {
                ownCheck = Self.path(pid_t(info.pbi_ppid)).hasSuffix("/Cooldown.app/Contents/MacOS/Cooldown")
            }
        }
    }

    static func path(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
    }
}

struct Seen {
    var id: UUID
    var at: Date
    /// The app's audit token: which app it is is worked out only for AI flows.
    var token: Data?
    var ip: String
    var port: UInt16
    var udp: Bool
    var name: String?
}

/// The filter's state, on one serial queue: the list in use, the guard's settings, the flows
/// waiting for their name, the checks, the log and the canary.
final class Watch: @unchecked Sendable {
    static let shared = Watch()
    let queue = DispatchQueue(label: "cooldown.filter.watch")
    private let lock = NSLock()
    private let logger = Logger(subsystem: "com.vitalyor.cooldown.filter", category: "flow")

    weak var provider: NEFilterDataProvider?
    private var current = AIList.base
    private var currentMatcher = AIMatcher(AIList.base)
    var list: AIList {
        lock.lock(); defer { lock.unlock() }
        return current
    }
    /// The list with its networks parsed (once per list change, not per flow).
    var matcher: AIMatcher {
        lock.lock(); defer { lock.unlock() }
        return currentMatcher
    }
    private var config: FilterConfig?
    private var pending: [UUID: Seen] = [:]
    private var lines: [(Int, String)] = []
    private var last = 0
    private var canary: Date?
    private let started = Date()
    private var batches: [String: ProbeBatcher<RouteExit?>] = [:]
    /// Route lookups and app names, off the flow callbacks.
    private let lookups = DispatchQueue(label: "cooldown.filter.lookups", qos: .utility)
    private var tallied = FlowTally()

    // MARK: Flows (called on the provider's queue; quick, the work goes to `queue`)

    func waiting(_ seen: Seen) {
        lock.lock()
        // ponytail: a flow that closes before sending anything leaves its entry; a cap keeps that bounded.
        if pending.count > 4096 { pending.removeAll() }
        pending[seen.id] = seen
        lock.unlock()
    }

    func peeked(_ id: UUID) -> Seen? {
        lock.lock(); defer { lock.unlock() }
        return pending.removeValue(forKey: id)
    }

    func canarySeen() {
        lock.lock(); canary = Date(); lock.unlock()
    }

    /// An AI flow. Its app is named here, while the process surely runs (the guard's own curl
    /// checks are left alone); the route and the check go off the flow callback (in stage 1 they
    /// only feed the log).
    func judge(_ seen: Seen, _ destination: Destination, name: String?) {
        let source = Source(seen.token)
        if source.ownCheck { return }
        lookups.async { [self] in
            let config = lockedConfig()
            // The guard is off, paused or off for this agent: the filter lets it go too.
            if let service = destination.service, let config, !config.guards(service) {
                tally(source.name, service, "any route, guard off", delay: 0)
                return
            }
            let interface = RouteLookup.interface(for: seen.ip)
            let path = PathKind(interface: interface)
            let via = "\(interface ?? "?") \(path.rawValue)"
            let head = "filter: \(source.name) → \(name.map { $0.isEmpty ? "(no name)" : $0 } ?? "-") (\(seen.ip):\(seen.port) \(seen.udp ? "udp" : "tcp")) "
                + "\(destination.kind.rawValue) \(destination.service ?? "?") via \(via)"
            let plan = FilterDecision.plan(destination, path: path, udp: seen.udp)
            guard plan == .probe, let service = destination.service else {
                flow(head + ": would \(plan.text) at once")
                return
            }
            queue.async { [self] in
                let batcher = batches[service] ?? ProbeBatcher { done in Probe.run(service) { exit in self.queue.async { done(exit) } } }
                batches[service] = batcher
                let number = batcher.started + 1
                batcher.join { [self] exit in
                    let config = lockedConfig()
                    let verdict = FilterDecision.judge(exit, config ?? FilterConfig(forbidden: [], refused: [], known: [], holdNew: false, list: nil), service: service)
                    let delay = Date().timeIntervalSince(seen.at)
                    if config != nil, FlowTally.routine(verdict, delay: delay) {
                        tally(source.name, service, via, delay: delay)
                        return
                    }
                    let label = exit.map { exit -> String in
                        let known = config?.known.contains(exit.ip) == true ? "known"
                            : config?.allowedOnce?[service]?.contains(exit.ip) == true ? "allowed once" : "new"
                        return "\(exit.country)\(exit.colo.isEmpty ? "" : "/" + exit.colo) \(known)"
                    } ?? "no answer"
                    flow(head + ": check #\(number) \(label) \(verdict.rawValue)\(config == nil ? " (no settings from Cooldown yet)" : "")"
                         + " → would \(FilterDecision.after(verdict).text) after \(String(format: "%.2f", delay)) s")
                }
            }
        }
    }

    // MARK: Log and the app

    private let clock: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// A lifecycle line: to the system log and the app's activity log.
    func note(_ line: String) {
        logger.log("\(line, privacy: .public)")
        flow(line)
    }

    /// A line for the app's logs, stamped with the time it happened (the app fetches every 5 s).
    /// Flows only go here: dozens a minute would flood the system log.
    func flow(_ line: String) {
        lock.lock()
        append(line)
        lock.unlock()
    }

    /// Under the lock.
    private func append(_ line: String, at date: Date = Date()) {
        last += 1
        lines.append((last, clock.string(from: date) + " " + line))
        if lines.count > 1000 { lines.removeFirst(lines.count - 1000) }
    }

    private func tally(_ app: String, _ service: String, _ via: String, delay: TimeInterval) {
        lock.lock()
        let now = Date()
        tallied.add(app: app, service: service, via: via, delay: delay, now: now)
        tallied.flush(now: now).forEach { append($0, at: now) }
        lock.unlock()
    }

    private func lockedConfig() -> FilterConfig? {
        lock.lock(); defer { lock.unlock() }
        return config
    }

    func configure(_ new: FilterConfig) {
        let update = new.list.flatMap { AIList.verify($0) }
        let merged = AIList.base.adding(update)
        lock.lock()
        config = new
        let changed = merged != current
        current = merged
        if changed { currentMatcher = AIMatcher(merged) }
        lock.unlock()
        guard changed, let provider else { return }
        note("filter: list \(merged.seq) in use")
        provider.apply(Self.settings(merged)) { [self] error in
            if let error { note("filter: rules not applied: \(error.localizedDescription)") }
        }
    }

    func report(after seq: Int) -> FilterReport {
        lock.lock(); defer { lock.unlock() }
        // The minute's routine allows, once it is over (the app asks every 5 s).
        let now = Date()
        tallied.flush(now: now).forEach { append($0, at: now) }
        return FilterReport(lines: lines.filter { $0.0 > seq }.map(\.1), last: last, canary: canary, listSeq: current.seq,
                            started: started, configured: config != nil)
    }

    /// Only AI destinations and the canary go to the filter; everything else is allowed by the
    /// system without asking it. Names match their subdomains; only TCP 443 by name (a name rule
    /// on any port would also catch the DNS queries for it).
    static func settings(_ list: AIList) -> NEFilterSettings {
        var rules: [NEFilterRule] = []
        for text in list.networks.values.joined() + list.shared + list.fake + ["\(FilterLink.canaryHost)/32"] {
            guard let cidr = CIDR(text) else { continue }
            let rule = NENetworkRule(destinationNetworkEndpoint: .hostPort(host: Network.NWEndpoint.Host(cidr.address), port: 0), prefix: cidr.prefix, protocol: .any)
            rules.append(NEFilterRule(networkRule: rule, action: .filterData))
        }
        for domain in Set(list.domains.values.joined()) {
            let rule = NENetworkRule(destinationHostEndpoint: .hostPort(host: Network.NWEndpoint.Host(domain), port: 443), protocol: .TCP)
            rules.append(NEFilterRule(networkRule: rule, action: .filterData))
        }
        return NEFilterSettings(rules: rules, defaultAction: .allow)
    }
}

/// The exit check, as the VPN guard makes it: Cloudflare's trace on the service's own host, or
/// Google's view of the address. The filter does not see its own connections, so a check here
/// takes the same path as the flows it is for.
enum Probe {
    /// One try more when the first gets no answer: a TLS handshake through the VPN now and then
    /// stalls for seconds (seen on ~5 % of checks) while the route itself is fine; one lost answer
    /// must not drop a burst of the agent's connections.
    static func run(_ service: String, _ done: @escaping (RouteExit?) -> Void) {
        once(service) { exit in exit != nil ? done(exit) : once(service, done) }
    }

    private static func once(_ service: String, _ done: @escaping (RouteExit?) -> Void) {
        // ponytail: Google is asked at youtube.com, not along googleapis' own address (the guard's
        // curl --connect-to); under per-site VPN rules that may be another route. Fine for watching.
        let google = service == "google"
        let host = ["anthropic": "api.anthropic.com", "openai": "chatgpt.com"][service] ?? "api.anthropic.com"
        guard let url = URL(string: google ? "https://www.youtube.com/sw.js_data" : "https://\(host)/cdn-cgi/trace") else { return done(nil) }
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 3
        config.timeoutIntervalForResource = 4
        config.waitsForConnectivity = false
        config.connectionProxyDictionary = [:] // the direct route, like the agents' own requests
        config.httpAdditionalHeaders = ["User-Agent": "curl/8.7.1", "Accept": "*/*"]
        let session = URLSession(configuration: config)
        session.dataTask(with: url) { data, response, _ in
            session.finishTasksAndInvalidate()
            guard let data, (response as? HTTPURLResponse)?.statusCode == 200 else { return done(nil) }
            let text = String(decoding: data, as: UTF8.self)
            done(google ? RouteExit.parseGoogle(text) : RouteExit.parse(text))
        }.resume()
    }
}
