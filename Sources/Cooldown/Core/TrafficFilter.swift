import AppKit
import CooldownFilterCore
import Foundation
import Network
import NetworkExtension
import SystemExtensions

// MARK: Traffic filter (stage 1: watching)
//
// The VPN guard asks every few seconds where requests leave; between two checks a dropped VPN
// can let a request out. The traffic filter closes that window: a Network Extension content
// filter (a system extension inside Cooldown.app) sees every new flow to an AI service before
// its first packet. A real AI address going out of Wi-Fi or Ethernet is a leak; anything else is
// held until a check of the exit that started after the flow arrived. Stage 1 only watches: it
// lets every flow through and writes into the activity log what it would have done and the
// delay it would have cost. Blocking comes once that log has been read for a while.
//
// The extension is in the app only when the build had Apple's provisioning profiles (build.sh).
// Turning it on takes the person's approval twice (the extension, then "filter network content");
// turning it off disables the filter at once and leaves the extension installed until removed.

@MainActor
final class TrafficFilter: NSObject, ObservableObject {
    static let shared = TrafficFilter()

    enum Status: Equatable {
        /// This build carries no extension (no provisioning profiles when it was built).
        case missing
        case off
        /// Waiting for macOS (its own dialog, or the extension being loaded).
        case starting
        /// macOS waits for the person in System Settings → Login Items & Extensions.
        case needsApproval
        case on
        case failed(String)
    }

    enum Health: Equatable {
        case unknown
        /// The canary came through the filter at this time.
        case ok(Date)
        /// Flows no longer reach the filter, or it does not answer Cooldown.
        case silent
    }

    @Published private(set) var status: Status = .missing
    @Published private(set) var health: Health = .unknown
    /// Other network extensions that are on (Little Snitch, VPN apps, proxies).
    @Published private(set) var others: [String] = []

    private var connection: NSXPCConnection?
    private var timer: Timer?
    private var lastLine = 0
    private var pushed: FilterConfig?
    private var canarySent: Date?
    private var lastAnswer = Date()
    private var listFetched = Date.distantPast
    private var deactivating = false
    private var activationChecked = false

    var bundle: Bundle? {
        let folder = Bundle.main.bundleURL.appendingPathComponent("Contents/Library/SystemExtensions")
        let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil))?
            .first { $0.pathExtension == "systemextension" }
        return found.flatMap(Bundle.init(url:))
    }

    /// The link's name in the extension inside this app; the running extension may still be an
    /// older one (its replacement not done, or put off to a restart), under its own name: the
    /// build number after the base name, or the base name alone before 1.4.8-beta.11.
    private var machNames: [String] {
        guard let current = (bundle?.object(forInfoDictionaryKey: "NetworkExtension") as? [String: Any])?["NEMachServiceName"] as? String else { return [] }
        let build = (bundle?.object(forInfoDictionaryKey: "CFBundleVersion") as? String).map { "." + $0 } ?? ""
        let base = build.isEmpty || !current.hasSuffix(build) ? current : String(current.dropLast(build.count))
        return [current] + (Self.replacedBuild.map { [base + "." + $0] } ?? []) + (base == current ? [] : [base])
    }
    /// Tried in turn while the link fails.
    private var nameIndex = 0
    private var linkAnswered = false
    private var machName: String? { machNames.isEmpty ? nil : machNames[nameIndex % machNames.count] }
    /// The build of the extension macOS was asked to replace (it runs until the replacement is done).
    nonisolated(unsafe) static var replacedBuild: String?

    // MARK: On and off

    func start() {
        guard let identifier = bundle?.bundleIdentifier else { status = .missing; return }
        status = .off
        Task { others = await Self.otherExtensions(except: identifier) }
        Task { await refresh() }
    }

    func setEnabled(_ on: Bool) {
        guard let identifier = bundle?.bundleIdentifier else { return }
        if on {
            status = .starting
            deactivating = false
            AgentActivity.trace("filter: activation asked")
            let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: identifier, queue: .main)
            request.delegate = self
            OSSystemExtensionManager.shared.submitRequest(request)
        } else {
            Task { await disable() }
        }
    }

    /// Removes the extension from macOS (asks for an administrator's approval).
    func remove() {
        guard let identifier = bundle?.bundleIdentifier else { return }
        deactivating = true
        Task {
            await disable()
            let request = OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: identifier, queue: .main)
            request.delegate = self
            OSSystemExtensionManager.shared.submitRequest(request)
        }
    }

    private func enable() async {
        let manager = NEFilterManager.shared()
        do {
            try await manager.loadFromPreferences()
            if manager.providerConfiguration == nil {
                let config = NEFilterProviderConfiguration()
                config.filterSockets = true
                config.filterPackets = false
                manager.providerConfiguration = config
            }
            manager.localizedDescription = "Cooldown"
            manager.isEnabled = true
            try await manager.saveToPreferences()
            AgentActivity.trace("filter: on")
            status = .on
            poll()
        } catch {
            fail(error)
        }
    }

    private func disable() async {
        stopPolling()
        let manager = NEFilterManager.shared()
        do {
            try await manager.loadFromPreferences()
            if manager.isEnabled {
                manager.isEnabled = false
                try await manager.saveToPreferences()
            }
            AgentActivity.trace("filter: off")
            status = bundle == nil ? .missing : .off
        } catch {
            fail(error)
        }
    }

    /// What macOS says now: the filter may have been switched off in System Settings.
    func refresh() async {
        guard bundle != nil, status != .starting, status != .needsApproval else { return }
        let manager = NEFilterManager.shared()
        guard (try? await manager.loadFromPreferences()) != nil else { return }
        let on = manager.isEnabled && manager.providerConfiguration != nil
        if on, status != .on {
            status = .on
            poll()
            // After an update the extension inside the app may be newer than the running one: macOS
            // replaces it on an activation request (nothing to approve again for the same team).
            if let identifier = bundle?.bundleIdentifier, !activationChecked {
                activationChecked = true
                let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: identifier, queue: .main)
                request.delegate = self
                OSSystemExtensionManager.shared.submitRequest(request)
            }
        }
        if !on, status == .on { status = .off; stopPolling(); AgentActivity.trace("filter: switched off outside Cooldown") }
    }

    private func fail(_ error: Error) {
        AgentActivity.trace("filter: failed: \(error.localizedDescription)")
        status = .failed(error.localizedDescription)
    }

    // MARK: Watching the filter

    /// Every 5 s: the filter's new log lines into the activity log, the guard's settings to the
    /// filter when they changed; every minute the canary, macOS's view, and the list update.
    private func poll() {
        guard timer == nil else { return }
        lastAnswer = Date()
        pollStarted = Date()
        canaryMisses = 0
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            Task { @MainActor in await TrafficFilter.shared.tick() }
        }
        Task { await tick() }
    }

    private func stopPolling() {
        timer?.invalidate()
        timer = nil
        connection?.invalidate()
        connection = nil
        pushed = nil
        health = .unknown
        ToastController.shared.dismiss(key: "filter-health")
    }

    private func tick() async {
        // Off (or failed) by another way: no more polling, no card about a filter that is not on.
        guard status == .on else { stopPolling(); return }
        if Date().timeIntervalSince(listFetched) > 6 * 3600 { listFetched = Date(); await fetchList() }
        guard let report = await report() else {
            // No answer: the filter may have been switched off in System Settings (then the link
            // fails for good). macOS is asked before calling the filter silent.
            await refresh(every: 30)
            guard status == .on else { return }
            if Date().timeIntervalSince(lastAnswer) > 30, settled { judge(.silent) }
            return
        }
        lastAnswer = Date()
        // Flows into filter.log, in one write per tick; the filter's own events into the activity
        // log. Lines come stamped by the extension.
        var flows = ""
        for line in report.lines {
            let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
            let stamped = parts.count == 2 && parts[0].first?.isNumber == true
            let text = stamped ? parts[1] : line
            if text.contains(" → ") {
                flows += (stamped ? line : Date().ISO8601Format() + " " + line) + "\n"
            } else {
                AgentActivity.trace(text)
            }
        }
        // ponytail: two files of 16 MB, a few days at the busiest; enough for a week of watching.
        if !flows.isEmpty { LogFile.append(flows, to: "filter", limit: 16 << 20) }
        lastLine = report.last
        let config = Self.config()
        if !report.configured || pushed != config, await push(config) { pushed = config }
        // The canary: sent once a minute; seen within 15 s, or the filter no longer sees flows.
        if let sent = canarySent {
            if let seen = report.canary, seen >= sent { judge(.ok(seen)); canarySent = nil; canaryMisses = 0 }
            else if Date().timeIntervalSince(sent) > 15 {
                canarySent = nil
                canaryMisses += 1
                await refresh(every: 30)
                // Two misses in a row, and not in the first minutes: one late canary is not a
                // dead filter.
                if status == .on, canaryMisses >= 2, settled { judge(.silent) }
            }
        } else if Date().timeIntervalSince(lastCanary) > 60 {
            lastCanary = Date()
            canarySent = Date()
            Self.sendCanary()
            await refresh(every: 0)
        }
    }

    private var lastCanary = Date.distantPast
    /// When watching began (Cooldown started, or the filter was just turned on or replaced by an
    /// update): macOS may take a minute or more to start the new extension and pass it flows.
    private var pollStarted = Date.distantPast
    private var canaryMisses = 0
    private var settled: Bool { Date().timeIntervalSince(pollStarted) > 120 }
    private var lastRefresh = Date.distantPast

    /// `refresh()`, at most once per `every` seconds. Switched off meanwhile: polling stops and
    /// the "not answering" card goes (see `refresh`).
    private func refresh(every: TimeInterval) async {
        guard Date().timeIntervalSince(lastRefresh) >= every || lastRefresh > Date() else { return }
        lastRefresh = Date()
        await refresh()
    }

    private func judge(_ new: Health) {
        let was = health
        health = new
        if new == .silent, was != .silent {
            AgentActivity.trace("filter: not answering")
            ToastController.shared.show(ToastContent(key: "filter-health", kind: .warning, provider: nil, title: L("Сетевой фильтр Cooldown не отвечает"),
                                                     body: L("Из-за него Claude, ChatGPT и Gemini могут не выходить в сеть. Если интернет пропал, выключите фильтр."),
                                                     actions: [.filterOff, .openSettings(.vpn)], life: .sticky))
        } else if case .ok = new, was == .silent {
            AgentActivity.trace("filter: answering again")
            ToastController.shared.dismiss(key: "filter-health")
        }
    }

    /// A connection to the canary address (it goes nowhere; the filter drops it once noted).
    nonisolated static func sendCanary() {
        guard let port = Network.NWEndpoint.Port(rawValue: FilterLink.canaryPort) else { return }
        let connection = NWConnection(host: Network.NWEndpoint.Host(FilterLink.canaryHost), port: port, using: .tcp)
        connection.start(queue: .global(qos: .utility))
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { connection.cancel() }
    }

    /// The guard's settings and state, so the filter judges as the guard does: addresses allowed
    /// "only now", the guard off, paused or off for one agent.
    static func config() -> FilterConfig {
        let paused = Settings.guardPausedUntil.flatMap { $0 > Date() ? $0 : nil }
        return FilterConfig(forbidden: Settings.guardForbidden.sorted(), refused: Settings.guardRefused,
                            known: Set(Settings.guardExits.values.flatMap(\.keys)).sorted(), holdNew: Settings.guardHoldNew,
                            list: Settings.filterList, allowedOnce: RouteGuard.shared.allowedOnce, guardOn: Settings.guardEnabled,
                            pausedUntil: paused, off: Settings.guardOff.sorted())
    }

    // MARK: The link

    private func service(_ failed: @escaping @Sendable () -> Void) -> FilterService? {
        if connection == nil, let name = machName, let identifier = bundle?.bundleIdentifier {
            let link = NSXPCConnection(machServiceName: name, options: .privileged)
            link.remoteObjectInterface = NSXPCInterface(with: FilterService.self)
            link.setCodeSigningRequirement(FilterLink.requirement(identifier))
            let drop: @Sendable () -> Void = { DispatchQueue.main.async { MainActor.assumeIsolated {
                let filter = TrafficFilter.shared
                filter.connection = nil
                // A link that never answered (no such service): the next try asks under the next name.
                if !filter.linkAnswered { filter.nameIndex += 1 }
            } } }
            link.invalidationHandler = drop
            link.interruptionHandler = drop
            link.resume()
            connection = link
            linkAnswered = false
        }
        return connection?.remoteObjectProxyWithErrorHandler { _ in failed() } as? FilterService
    }

    private func report() async -> FilterReport? {
        let after = lastLine
        let data: Data? = await withCheckedContinuation { continuation in
            let once = OnceGate()
            let finish: @Sendable (Data?) -> Void = { data in once.run { continuation.resume(returning: data) } }
            guard let service = service({ finish(nil) }) else { return finish(nil) }
            service.report(after: after) { finish($0) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { finish(nil) }
        }
        if data != nil { linkAnswered = true }
        return data.flatMap { try? JSONDecoder().decode(FilterReport.self, from: $0) }
    }

    private func push(_ config: FilterConfig) async -> Bool {
        guard let data = try? JSONEncoder().encode(config) else { return false }
        return await withCheckedContinuation { continuation in
            let once = OnceGate()
            let finish: @Sendable (Bool) -> Void = { ok in once.run { continuation.resume(returning: ok) } }
            guard let service = service({ finish(false) }) else { return finish(false) }
            service.configure(data) { finish($0) }
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { finish(false) }
        }
    }

    /// The signed list update, if a newer one is published.
    private func fetchList() async {
        var request = URLRequest(url: AIList.updateURL)
        request.timeoutInterval = 8
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200, let list = AIList.verify(data) else { return }
        let current = Settings.filterList.flatMap { AIList.verify($0) }?.seq ?? 0
        guard list.seq > current else { return }
        Settings.filterList = data
        AgentActivity.trace("filter: list \(list.seq) fetched")
    }

    // MARK: Other filters

    /// Network extensions that are on, other than Cooldown's (from `systemextensionsctl list`).
    nonisolated static func otherExtensions(except identifier: String?) async -> [String] {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/systemextensionsctl")
            process.arguments = ["list"]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return [] }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return otherExtensions(String(decoding: data, as: UTF8.self), except: identifier)
        }.value
    }

    nonisolated static func otherExtensions(_ text: String, except identifier: String?) -> [String] {
        var section = ""
        var names: [String] = []
        for line in text.split(separator: "\n") {
            if line.hasPrefix("---") { section = String(line); continue }
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard section.contains("network_extension"), columns.count >= 6, columns[5].contains("activated enabled") else { continue }
            let id = columns[3].split(separator: " ").first.map(String.init) ?? columns[3]
            guard id != identifier else { continue }
            let name = columns[4].replacingOccurrences(of: " Network Extension", with: "")
            // A generic name ("extension"): the meaningful part of the bundle id (….ProxyBridge.extension → ProxyBridge).
            let fromID = id.split(separator: ".").last { !["extension", "networkextension", "filter", "provider", "systemextension"].contains($0.lowercased()) }
            names.append(name.isEmpty || name.lowercased() == "extension" ? fromID.map(String.init) ?? id : name)
        }
        return names
    }
}

extension TrafficFilter: OSSystemExtensionRequestDelegate {
    nonisolated func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                             withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        TrafficFilter.replacedBuild = existing.bundleVersion
        return .replace
    }

    nonisolated func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        DispatchQueue.main.async { MainActor.assumeIsolated {
            AgentActivity.trace("filter: waiting for approval in System Settings")
            TrafficFilter.shared.status = .needsApproval
        } }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        DispatchQueue.main.async { MainActor.assumeIsolated {
            let filter = TrafficFilter.shared
            if filter.deactivating {
                filter.deactivating = false
                AgentActivity.trace("filter: extension removed")
                filter.status = .off
            } else if filter.status == .on {
                AgentActivity.trace("filter: extension up to date")
                // A replaced extension starts again: the same grace as at start-up.
                filter.pollStarted = Date()
                filter.canaryMisses = 0
            } else {
                AgentActivity.trace("filter: extension active")
                filter.status = .starting
                Task { await filter.enable() }
            }
        } }
    }

    nonisolated func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        DispatchQueue.main.async { MainActor.assumeIsolated { TrafficFilter.shared.fail(error) } }
    }
}
