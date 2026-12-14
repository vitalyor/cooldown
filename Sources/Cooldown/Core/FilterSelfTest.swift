import CooldownFilterCore
import CryptoKit
import Foundation

/// The traffic filter's rules, checked by `Cooldown --selftest`: what kind of address a flow goes
/// to, which way it leaves, and what the filter would do with it.
enum FilterSelfTest {
    static func run() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ name: String) { if !condition { failures.append("filter: " + name) } }
        let list = AIList.base

        // Addresses.
        expect(CIDR("160.79.104.0/21")?.contains("160.79.111.255") == true && CIDR("160.79.104.0/21")?.contains("160.79.112.0") == false, "IPv4 network")
        expect(CIDR("2607:6bc0::/48")?.contains("2607:6bc0:0:1::5") == true && CIDR("2607:6bc0::/48")?.contains("2607:6bc1::5") == false, "IPv6 network")
        expect(CIDR("198.18.0.0/15")?.contains("::ffff:198.19.1.1") == true, "IPv4-mapped address")
        expect(CIDR("1.2.3.4") == nil && CIDR("1.2.3.4/33") == nil && CIDR("nonsense/8") == nil, "bad networks refused")

        // Destination classes.
        let classify = { (ip: String, name: String?) in FilterDecision.classify(ip: ip, name: name, list: list) }
        expect(classify("160.79.104.10", nil) == Destination(.realAI, "anthropic"), "Anthropic's own address")
        expect(classify("198.18.0.65", nil) == nil, "a fake address waits for its name")
        expect(classify("198.18.0.65", "chatgpt.com") == Destination(.fakeip, "openai"), "a fake address named by TLS")
        expect(classify("198.18.0.65", "www.youtube.com")?.kind == .other, "a fake address that is not AI")
        expect(classify("198.18.0.65", "")?.kind == .other, "a fake address without a name")
        expect(classify("104.18.32.47", nil) == nil, "a shared front waits for its name")
        expect(classify("104.18.32.47", "chatgpt.com") == Destination(.shared, "openai"), "OpenAI on a shared front")
        expect(classify("8.6.112.1", nil) == nil && classify("8.6.112.1", "codex-cloud-backend.chatgpt.com") == Destination(.shared, "openai"),
               "Codex's backend on Cloudflare's other networks")
        expect(classify("142.250.74.10", "cloudcode-pa.googleapis.com") == Destination(.shared, "google"), "Antigravity on Google's front")
        expect(classify("142.250.74.10", "www.google.com")?.kind == .other, "Google search is not AI")
        expect(classify("93.184.216.34", nil)?.kind == .other, "an ordinary address")
        expect(classify("93.184.216.34", "API.Anthropic.com.") == Destination(.shared, "anthropic"), "an AI name anywhere counts")
        expect(classify("93.184.216.34", "notanthropic.com")?.kind == .other, "a look-alike name is not AI")

        // Paths.
        expect(PathKind(interface: "utun4") == .tunnel && PathKind(interface: "ipsec0") == .tunnel && PathKind(interface: "en0") == .physical
               && PathKind(interface: "lo0") == .loopback && PathKind(interface: nil) == .unknown, "interfaces")
        expect(RouteLookup.interface(for: "127.0.0.1") == "lo0", "route lookup (RTM_GET)")
        expect(RouteLookup.interface(for: "not an address") == nil, "route lookup of nonsense")

        // What would be done.
        let real = Destination(.realAI, "anthropic"), fake = Destination(.fakeip, "openai"), shared = Destination(.shared, "openai")
        expect(FilterDecision.plan(real, udp: false) == .probe && FilterDecision.plan(shared, udp: false) == .probe
               && FilterDecision.plan(fake, udp: false) == .probe, "every AI flow waits for a check of its exit")
        expect(FilterDecision.plan(fake, udp: true) == .drop("quic") && FilterDecision.plan(real, udp: true) == .drop("quic"), "QUIC dropped")
        expect(FilterDecision.plan(Destination(.other), udp: false) == .allow, "not AI: allowed")
        expect(FilterDecision.after(FilterDecision.judge(nil, FilterDecision.fallback)) != .allow, "no answer from the check: dropped")
        expect(FilterDecision.fallback.forbidden.joined(separator: " ") == Settings.guardForbiddenDefault, "the filter's fallback forbids what the guard does")
        expect(FilterDecision.probeHost(service: "anthropic", name: "claude.ai.") == "claude.ai"
               && FilterDecision.probeHost(service: "anthropic", name: "api.anthropic.com") == "api.anthropic.com"
               && FilterDecision.probeHost(service: "anthropic", name: nil) == "api.anthropic.com"
               && FilterDecision.probeHost(service: "openai", name: "api.openai.com") == "api.openai.com"
               && FilterDecision.probeHost(service: "openai", name: "chatgpt.com") == "chatgpt.com"
               && FilterDecision.probeHost(service: "google", name: "cloudcode-pa.googleapis.com") == "www.youtube.com"
               && FilterDecision.probeHost(service: "newai", name: "api.newai.dev") == "api.newai.dev",
               "each flow is checked along the guard's host nearest its name")
        let guardHosts = Set(GuardService.allCases.filter { $0 != .google }.flatMap(\.hosts))
        expect(Set(["anthropic", "openai"].flatMap { service in [nil, "claude.ai", "api.openai.com", "x.chatgpt.com"].map { FilterDecision.probeHost(service: service, name: $0) } })
               .isSubset(of: guardHosts), "the filter checks only hosts the guard checks")
        // … and at the flow's own address: the name may go through the VPN and the real address not.
        expect(FilterDecision.probeAddress(Destination(.realAI, "anthropic"), ip: "160.79.104.10") == "160.79.104.10"
               && FilterDecision.probeAddress(Destination(.shared, "openai"), ip: "104.18.32.47") == "104.18.32.47"
               && FilterDecision.probeAddress(Destination(.shared, "openai"), ip: "2606:4700::1") == "2606:4700::1", "a real address is asked itself")
        expect(FilterDecision.probeAddress(Destination(.fakeip, "openai"), ip: "198.18.0.3") == nil
               && FilterDecision.probeAddress(Destination(.shared, "openai"), ip: "chatgpt.com") == nil, "a fake address or a bare name is asked by name")
        let trace = "HTTP/1.1 200 OK\r\nServer: cloudflare\r\n\r\nfl=1\nip=95.0.0.1\ncolo=DME\nloc=RU\n"
        expect(ExitProbe.body(Data(trace.utf8)).flatMap(RouteExit.parse) == RouteExit(ip: "95.0.0.1", country: "RU", colo: "DME"), "a trace read at an address")
        expect(ExitProbe.body(Data(trace.replacingOccurrences(of: "200 OK", with: "403 Forbidden").utf8)) == nil
               && ExitProbe.body(Data("HTTP/1.1 200 OK\r\nServer: x".utf8)) == nil, "a refusal or a cut answer says nothing")

        // The check's verdict, as the VPN guard judges it.
        let us = RouteExit(ip: "84.32.53.42", country: "US", colo: "ORD")
        let config = FilterConfig(forbidden: ["RU", "BY"], refused: ["88.216.210.99"], known: ["84.32.53.42"], holdNew: true, list: nil)
        expect(FilterDecision.judge(us, config) == .ok, "a known exit")
        expect(FilterDecision.judge(RouteExit(ip: "5.5.5.5", country: "RU", colo: ""), config) == .forbidden, "a forbidden country")
        expect(FilterDecision.judge(RouteExit(ip: "88.216.210.99", country: "US", colo: ""), config) == .refused, "a refused exit")
        expect(FilterDecision.judge(RouteExit(ip: "7.7.7.7", country: "US", colo: ""), config) == .unknown, "a new exit waits for an answer")
        var relaxed = config
        relaxed.holdNew = false
        expect(FilterDecision.judge(RouteExit(ip: "7.7.7.7", country: "US", colo: ""), relaxed) == .ok, "a new exit, not held")
        expect(FilterDecision.judge(nil, config) == .unchecked && FilterDecision.after(.unchecked) == .drop("unchecked"), "no answer: dropped")
        expect(FilterDecision.after(.ok) == .allow, "a good exit: allowed")

        // What the guard tells the filter: "only now" addresses, the guard off, paused or off for one agent.
        do {
            var once = config
            once.allowedOnce = ["anthropic": ["7.7.7.7"]]
            let seven = RouteExit(ip: "7.7.7.7", country: "US", colo: "")
            expect(FilterDecision.judge(seven, once, service: "anthropic") == .ok && FilterDecision.judge(seven, once, service: "openai") == .unknown
                   && FilterDecision.judge(seven, once) == .unknown, "allowed once: for its own service only")
            let now = Date()
            expect(config.guards("anthropic", now: now), "no word from the app: guarded")
            var state = config
            state.guardOn = false
            expect(!state.guards("anthropic", now: now), "guard off: not guarded")
            state.guardOn = true
            state.pausedUntil = now.addingTimeInterval(60)
            expect(!state.guards("anthropic", now: now) && state.guards("anthropic", now: now.addingTimeInterval(61)), "paused, and the pause ends by itself")
            state.pausedUntil = nil
            state.off = ["google"]
            expect(state.guards("anthropic", now: now) && !state.guards("google", now: now), "off for one agent")
            // Older apps and extensions: the new fields are optional both ways.
            struct Old: Codable, Equatable { var forbidden: [String]; var refused: [String]; var known: [String]; var holdNew: Bool; var list: Data? }
            let old = Old(forbidden: ["RU"], refused: [], known: ["1.1.1.1"], holdNew: true, list: nil)
            let fromOld = try? JSONDecoder().decode(FilterConfig.self, from: JSONEncoder().encode(old))
            expect(fromOld?.known == ["1.1.1.1"] && fromOld?.guards("openai") == true && fromOld?.allowedOnce == nil, "a config from an older app")
            let toOld = try? JSONDecoder().decode(Old.self, from: JSONEncoder().encode(state))
            expect(toOld?.forbidden == state.forbidden && toOld?.known == state.known, "a config for an older extension")
            let back = try? JSONDecoder().decode(FilterConfig.self, from: JSONEncoder().encode(once))
            expect(back == once, "a config round trip")
        }

        // The list's networks parsed once answer as the list does.
        do {
            let matcher = AIMatcher(list)
            for (ip, name) in [("160.79.104.10", nil), ("198.18.0.65", "chatgpt.com"), ("198.18.0.65", nil), ("104.18.32.47", nil),
                               ("142.250.74.10", "cloudcode-pa.googleapis.com"), ("93.184.216.34", nil), ("2607:6bc0::7", nil),
                               ("::ffff:198.19.1.1", "claude.ai"), ("not an address", nil)] as [(String, String?)] {
                let slow = FilterDecision.classify(ip: ip, name: name, list: list)
                expect(FilterDecision.classify(ip: ip, name: name, matcher: matcher) == slow, "parsed list: \(ip)")
            }
            expect(CIDR("10.0.0.0/8")?.contains(bytes: [10, 1, 2, 3]) == true && CIDR("10.0.0.0/8")?.contains(bytes: [10, 1]) == false, "networks by bytes")
        }

        // filter.log: routine allows summed per minute, the rest line by line.
        do {
            expect(FlowTally.routine(.ok, delay: 0.3) && !FlowTally.routine(.ok, delay: 0.7) && !FlowTally.routine(.unknown, delay: 0.1), "routine allows")
            var tally = FlowTally()
            let start = Date()
            tally.add(app: "claude", service: "anthropic", via: "utun4 tunnel", delay: 0.2, now: start)
            tally.add(app: "claude", service: "anthropic", via: "utun4 tunnel", delay: 0.4, now: start.addingTimeInterval(5))
            tally.add(app: "Codex", service: "openai", via: "en0 physical", delay: 0.1, now: start.addingTimeInterval(9))
            expect(tally.flush(now: start.addingTimeInterval(30)).isEmpty, "a minute not over: nothing yet")
            let lines = tally.flush(now: start.addingTimeInterval(61))
            expect(lines.count == 2 && lines[0].hasPrefix("filter: Codex → openai via en0 physical: 1 allowed")
                   && lines[1].contains("claude → anthropic via utun4 tunnel: 2 allowed") && lines[1].hasSuffix("slowest 0.40 s"), "a minute summed: \(lines)")
            expect(tally.flush(now: start.addingTimeInterval(200)).isEmpty, "nothing counted: nothing said")
        }

        // Route lookups: one per /24 or /64.
        expect(RouteLookup.cacheKey("160.79.104.10") == "160.79.104/24" && RouteLookup.cacheKey("160.79.104.200") == RouteLookup.cacheKey("160.79.104.10")
               && RouteLookup.cacheKey("2607:6bc0:0:1::5") == "26076bc000000001/64" && RouteLookup.cacheKey("nonsense") == nil, "route cache keys")
        expect(RouteLookup.interface(for: "127.0.0.2") == "lo0" && RouteLookup.interface(for: "127.0.0.1") == "lo0", "route lookup, cached")
        expect(RouteLookup.interface(for: "::1") == "lo0", "route lookup over IPv6")

        // Zero window: a flow waits for a check that started after it arrived; a burst shares one.
        do {
            var finish: [(Int) -> Void] = []
            let batcher = ProbeBatcher<Int> { finish.append($0) }
            var got: [String: Int] = [:]
            batcher.join { got["a"] = $0 }
            batcher.join { got["b"] = $0 } // arrived while the first check runs: waits for the next
            batcher.join { got["c"] = $0 }
            expect(finish.count == 1 && batcher.started == 1, "one check at a time")
            finish[0](1)
            expect(got == ["a": 1] && finish.count == 2, "late flows get a check of their own")
            finish[1](2)
            expect(got == ["a": 1, "b": 2, "c": 2] && batcher.started == 2, "flows arriving together share one check")
        }

        // The name in a TLS ClientHello.
        func hello(_ name: String) -> Data {
            let host = Array(name.utf8)
            let sni: [UInt8] = [0, 0] + be(host.count + 5) + be(host.count + 3) + [0] + be(host.count) + host
            let other: [UInt8] = [0, 10, 0, 2, 0, 29]
            let extensions = other + sni
            var body: [UInt8] = [3, 3] + [UInt8](repeating: 7, count: 32) + [0] + [0, 2, 0x13, 1] + [1, 0]
            body += be(extensions.count) + extensions
            let handshake: [UInt8] = [1, 0] + be(body.count) + body
            return Data([22, 3, 1] + be(handshake.count) + handshake)
        }
        expect(TLSHello.serverName(hello("chatgpt.com")) == "chatgpt.com", "TLS name read")
        expect(TLSHello.serverName(hello("chatgpt.com").prefix(40)) == nil, "a cut ClientHello gives no name")
        expect(TLSHello.serverName(Data("GET / HTTP/1.1\r\n".utf8)) == nil, "not TLS")

        // The signed list: only a signed filter list counts, and it can only add.
        do {
            let key = Curve25519.Signing.PrivateKey()
            let pub = key.publicKey.rawRepresentation.base64EncodedString()
            func signed(_ list: AIList) -> Data {
                let payload = try! JSONEncoder().encode(list)
                let sig = try! key.signature(for: payload)
                return try! JSONEncoder().encode(["payload": payload.base64EncodedString(), "sig": sig.base64EncodedString()])
            }
            var update = AIList(seq: 2, kind: AIList.kindName, networks: ["openai": ["23.102.140.0/24"]], domains: ["mistral": ["mistral.ai"]],
                                shared: [], fake: [])
            expect(AIList.verify(signed(update), key: pub) == update, "a signed list read")
            expect(AIList.verify(signed(update)) == nil, "a list signed by another key refused")
            var tampered = try! JSONDecoder().decode([String: String].self, from: signed(update))
            tampered["payload"] = try! JSONEncoder().encode(AIList(seq: 3, kind: AIList.kindName, networks: [:], domains: [:], shared: [], fake: [])).base64EncodedString()
            expect(AIList.verify(try! JSONEncoder().encode(tampered), key: pub) == nil, "a changed list refused")
            update.kind = "nodes"
            expect(AIList.verify(signed(update), key: pub) == nil, "another kind of signed list refused")
            update.kind = AIList.kindName
            update.shared = ["not a network"]
            expect(AIList.verify(signed(update), key: pub) == nil, "a list with a bad network refused")
            update.shared = []
            let merged = list.adding(update)
            expect(merged.service(forName: "mistral.ai") == "mistral" && merged.service(forAddress: "23.102.140.5") == "openai"
                   && merged.service(forAddress: "160.79.104.10") == "anthropic" && merged.isFake("198.18.0.1") && merged.seq == 2, "an update only adds")
            expect(list.adding(AIList(seq: 9, kind: AIList.kindName, networks: [:], domains: [:], shared: [], fake: [])).isFake("198.18.0.1"),
                   "an empty update removes nothing")
        }

        // App names in the log.
        expect(FilterDecision.appName("/Applications/Claude.app/Contents/Frameworks/Claude Helper.app/Contents/MacOS/Claude Helper") == "Claude"
               && FilterDecision.appName("/Users/x/.local/share/claude/versions/2.1.335") == "claude"
               && FilterDecision.appName("/opt/homebrew/bin/codex") == "codex" && FilterDecision.appName("/usr/bin/curl") == "curl", "app names")

        // Other network extensions (Little Snitch and the like).
        let listed = """
        3 extension(s)
        --- com.apple.system_extension.network_extension (Go to 'System Settings > General > Login Items & Extensions > Network Extensions' to modify these system extension(s))
        enabled\tactive\tteamID\tbundleID (version)\tname\t[state]
        *\t*\tL4HJT32Z59\tcom.interceptsuite.ProxyBridge.extension (4.0.0/1)\textension\t[activated enabled]
        *\t*\tMLZF7K7B5R\tat.obdev.littlesnitch.networkextension (6.5/7303)\tLittle Snitch Network Extension\t[activated enabled]
        *\t*\tPB68QTT4YR\tcom.vitalyor.cooldown.filter (1.4.8/106.1)\tCooldown Filter\t[activated enabled]
        \t*\tXXXXXXXXXX\tcom.example.old (1/1)\tOld\t[terminated waiting to uninstall on reboot]
        --- com.apple.system_extension.cmio (Go to 'System Settings > General > Login Items & Extensions > Camera Extensions' to modify these system extension(s))
        \t*\t2MMRE5MTB8\tcom.obsproject.obs-studio.mac-camera-extension (33.0.1/40954849292)\tOBS Virtual Camera\t[activated enabled]
        """
        expect(TrafficFilter.otherExtensions(listed, except: "com.vitalyor.cooldown.filter") == ["ProxyBridge", "Little Snitch"],
               "other network extensions found")
        return failures
    }

    private static func be(_ n: Int) -> [UInt8] { [UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)] }
}
