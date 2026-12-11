import CooldownFilterCore
import Darwin
import Foundation
import Network
import NetworkExtension
import os

/// The content filter. Only AI destinations (and the canary) reach it — its rules leave every
/// other flow to the system. Each AI flow is paused until a check of the exit that started
/// after it arrived, then let go or dropped as the VPN guard would judge that exit; no answer
/// from the check drops it too. QUIC to AI is dropped at once. Until `Watch.enforcing` is on, it
/// all only goes to the log, and every flow goes at once.
@objc(FilterDataProvider)
final class FilterDataProvider: NEFilterDataProvider {
    override func startFilter(completionHandler: @escaping (Error?) -> Void) {
        Watch.shared.provider = self
        Watch.shared.note(Watch.enforcing ? "filter: started (blocking)" : "filter: started (watch only)")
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
        guard let seen = Seen(flow) else { return .allow() }
        if seen.ip == FilterLink.canaryHost {
            Watch.shared.canarySeen()
            return .drop()
        }
        // Classified first: most flows on the shared fronts are not AI, and need nothing more.
        let destination = FilterDecision.classify(ip: seen.ip, name: seen.name, matcher: Watch.shared.matcher)
        if destination == nil, seen.name == nil {
            // A shared front or a fake address: the name in the TLS handshake decides.
            if !seen.udp {
                return .filterDataVerdict(withFilterInbound: false, peekInboundBytes: 0, filterOutbound: true, peekOutboundBytes: 4096)
            }
            // QUIC to a fake address hides the name, so it may be AI: dropped while the guard is
            // on (browsers fall back to TCP). Not to a shared front: VPNs such as Cloudflare WARP
            // tunnel over UDP 443 to Cloudflare's addresses. ponytail: so QUIC from Chromium and
            // Electron apps (own DNS, no name) straight to Cloudflare or Google goes unchecked;
            // not logged, YouTube alone would flood the log.
            let fake = Watch.shared.matcher.isFake(CIDR.bytes(seen.ip) ?? [])
            return Watch.enforcing && fake && seen.port == 443 && Watch.shared.guarding ? .drop() : .allow()
        }
        guard let destination, destination.kind != .other else { return .allow() }
        switch Watch.shared.judge(seen, destination, name: seen.name) {
        case .allow: return .allow()
        case .drop: return .drop()
        case .hold: return .pause()
        }
    }

    override func handleOutboundData(from flow: NEFilterFlow, readBytesStartOffset offset: Int, readBytes: Data) -> NEFilterDataVerdict {
        guard var seen = Seen(flow) else { return .allow() }
        seen.peeked = true
        // ponytail: no name (an odd handshake, or ECH hiding it behind a public one) reads as not AI.
        let name = TLSHello.serverName(readBytes) ?? ""
        guard let destination = FilterDecision.classify(ip: seen.ip, name: name, matcher: Watch.shared.matcher),
              destination.kind != .other else { return .allow() }
        switch Watch.shared.judge(seen, destination, name: name) {
        case .allow: return .allow()
        case .drop: return .drop()
        case .hold: return .pause()
        }
    }

    /// A held flow let go or dropped. Paused from `handleNewFlow` it takes a new-flow verdict,
    /// from `handleOutboundData` a data verdict.
    func resume(_ seen: Seen, allow: Bool) {
        let verdict: NEFilterVerdict = seen.peeked ? (allow ? NEFilterDataVerdict.allow() : NEFilterDataVerdict.drop())
                                                   : (allow ? NEFilterNewFlowVerdict.allow() : NEFilterNewFlowVerdict.drop())
        resumeFlow(seen.flow, with: verdict)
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
/// own curl checks (Cooldown's child, or its agent hook's), which the filter leaves alone.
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
                let parent = pid_t(info.pbi_ppid)
                ownCheck = Self.path(parent).hasSuffix("/Cooldown.app/Contents/MacOS/Cooldown")
                    || Self.arguments(parent).contains("/Library/Application Support/Cooldown/hooks/")
            }
        }
    }

    /// The process's arguments, spaces between; empty if they cannot be read. KERN_PROCARGS2 is
    /// argc, the program's path, NUL padding, then argc arguments and the environment, which is
    /// left out (a shell started in the hooks folder has it in PWD).
    static func arguments(_ pid: pid_t) -> String {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return "" }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return "" }
        let argc = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        let parts = buffer.prefix(size).dropFirst(4).split(separator: 0, omittingEmptySubsequences: true)
        // The first part is the program's path, then the arguments.
        return parts.dropFirst().prefix(max(0, argc)).map { String(decoding: $0, as: UTF8.self) }.joined(separator: " ")
    }

    static func path(_ pid: pid_t) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
    }
}

struct Seen {
    var at: Date
    /// The app's audit token: which app it is is worked out only for AI flows.
    var token: Data?
    var ip: String
    var port: UInt16
    var udp: Bool
    var name: String?
    var flow: NEFilterFlow
    /// Its first bytes were read for the name: it is held and let go with a data verdict.
    var peeked = false

    init?(_ flow: NEFilterFlow) {
        guard let socket = flow as? NEFilterSocketFlow, socket.direction == .outbound,
              let endpoint = socket.remoteFlowEndpoint, let (ip, port) = FilterDataProvider.address(endpoint) else { return nil }
        (at, token, self.ip, self.port) = (Date(), flow.sourceAppAuditToken, ip, port)
        (udp, name, self.flow) = (socket.socketProtocol == IPPROTO_UDP, socket.remoteHostname, flow)
    }
}

/// What the flow callback answers.
enum Hold { case allow, drop, hold }

/// The filter's state, on one serial queue: the list in use, the guard's settings, the flows
/// waiting for their name, the checks, the log and the canary.
final class Watch: @unchecked Sendable {
    static let shared = Watch()
    let queue = DispatchQueue(label: "cooldown.filter.watch")
    private let lock = NSLock()
    private let logger = Logger(subsystem: "com.vitalyor.cooldown.filter", category: "flow")

    weak var provider: FilterDataProvider?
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
    private var lines: [(Int, String)] = []
    private var last = 0
    private var canary: Date?
    private let started = Date()
    private var batches: [String: ProbeBatcher<RouteExit?>] = [:]
    /// Route lookups and app names, off the flow callbacks.
    private let lookups = DispatchQueue(label: "cooldown.filter.lookups", qos: .utility)
    private var tallied = FlowTally()
    private static let savedConfig = "lastConfig"
    /// Blocking is off for now: every flow goes at once, and the log says what the filter would
    /// have done and after how long. ponytail: a week more of watching (Dec 11, 2026), then true.
    static let enforcing = false

    /// The guard's settings as last handed over: after a restart of the Mac the filter judges as
    /// before until Cooldown speaks again.
    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.savedConfig),
           let saved = try? JSONDecoder().decode(FilterConfig.self, from: data) { configure(saved) }
    }

    // MARK: Flows (called on the provider's queue; quick, the work goes to `queue`)

    /// The guard checks some service now (before the app's first word, taken as on).
    var guarding: Bool {
        guard let config = lockedConfig() else { return true }
        return ["anthropic", "openai", "google"].contains { config.guards($0) }
    }

    func canarySeen() {
        lock.lock(); canary = Date(); lock.unlock()
    }

    /// An AI flow, on the flow callback: its app is named here, while the process surely runs
    /// (the guard's own curl checks are let go). With the guard on for the service it is held
    /// for a check that starts after it arrived (flows arriving together share one); the check
    /// and the route for the log go off the callback.
    func judge(_ seen: Seen, _ destination: Destination, name: String?) -> Hold {
        let source = Source(seen.token)
        if source.ownCheck { return .allow }
        let config = lockedConfig()
        // The guard is off, paused or off for this agent: the filter lets it go too.
        if let service = destination.service, let config, !config.guards(service) {
            tally(source.name, service, "any route, guard off", delay: 0)
            return .allow
        }
        let head = "filter: \(source.name) → \(name.map { $0.isEmpty ? "(no name)" : $0 } ?? "-") (\(seen.ip):\(seen.port) \(seen.udp ? "udp" : "tcp")) "
            + "\(destination.kind.rawValue) \(destination.service ?? "?")"
        let plan = FilterDecision.plan(destination, udp: seen.udp)
        guard plan == .probe, let service = destination.service else {
            flow(head + ": \(Self.enforcing ? "" : "would ")\(plan.text) at once")
            if Self.enforcing, case .drop = plan { return .drop }
            return .allow
        }
        let host = FilterDecision.probeHost(service: service, name: name)
        // ponytail: a service from a list update, reached by address with no name, has nothing
        // to check along; let go rather than cut it off for good.
        if host.isEmpty {
            flow(head + ": no host to check → allowed")
            return .allow
        }
        queue.async { [self] in
            let batcher = batches[host] ?? ProbeBatcher { done in Probe.run(host) { exit in self.queue.async { done(exit) } } }
            batches[host] = batcher
            let number = batcher.started + 1
            batcher.join { [self] exit in
                let config = lockedConfig()
                let verdict = FilterDecision.judge(exit, config ?? FilterDecision.fallback, service: service)
                let allow = FilterDecision.after(verdict) == .allow
                // ponytail: resumed no sooner than 50 ms after the flow arrived, so never before its
                // callback has returned .pause() (with no network a check fails at once); a callback
                // slower than that would leave the flow paused.
                queue.asyncAfter(deadline: .now() + max(0, 0.05 - Date().timeIntervalSince(seen.at))) { [self] in
                    if Self.enforcing { provider?.resume(seen, allow: allow) }
                }
                let delay = Date().timeIntervalSince(seen.at)
                lookups.async { [self] in
                    let interface = RouteLookup.interface(for: seen.ip)
                    let via = "\(interface ?? "?") \(PathKind(interface: interface).rawValue)"
                    if config != nil, FlowTally.routine(verdict, delay: delay) {
                        tally(source.name, service, via, delay: delay)
                        return
                    }
                    let label = exit.map { exit -> String in
                        let known = config?.known.contains(exit.ip) == true ? "known"
                            : config?.allowedOnce?[service]?.contains(exit.ip) == true ? "allowed once" : "new"
                        return "\(exit.country)\(exit.colo.isEmpty ? "" : "/" + exit.colo) \(known)"
                    } ?? "no answer"
                    flow(head + " via \(via): check #\(number) \(label) \(verdict.rawValue)\(config == nil ? " (no settings from Cooldown yet)" : "")"
                         + " → \(Self.enforcing ? "" : "would ")\(allow ? "allow" : "drop") after \(String(format: "%.2f", delay)) s")
                }
            }
        }
        return Self.enforcing ? .hold : .allow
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
        let save = config != new
        config = new
        let changed = merged != current
        current = merged
        if changed { currentMatcher = AIMatcher(merged) }
        lock.unlock()
        var kept = new
        kept.allowedOnce = nil // "only now" lasts until Cooldown restarts, not past a restart of the Mac
        if save, let data = try? JSONEncoder().encode(kept) { UserDefaults.standard.set(data, forKey: Self.savedConfig) }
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
    static func run(_ host: String, _ done: @escaping (RouteExit?) -> Void) {
        once(host) { exit in exit != nil ? done(exit) : once(host, done) }
    }

    /// `host` from `FilterDecision.probeHost`: Cloudflare's trace there, or Google's view at YouTube.
    private static func once(_ host: String, _ done: @escaping (RouteExit?) -> Void) {
        let google = host == "www.youtube.com"
        guard !host.isEmpty, let url = URL(string: google ? "https://www.youtube.com/sw.js_data" : "https://\(host)/cdn-cgi/trace") else { return done(nil) }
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
