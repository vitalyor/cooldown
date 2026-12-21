import CooldownFilterCore
import AppKit
import Darwin

/// `Cooldown --guard-test <home> <dummy.app>`: the VPN guard end to end, with made-up answers to
/// "where do I come from". Its own settings and folder under <home> (never the real ones), no
/// cards, notifications or phone, no hooks in the real agents; it freezes only <dummy.app>, a
/// throwaway app bundle whose process stands in for Claude Desktop.
///
/// `Cooldown --guard-test-hold <home> <dummy.app>` freezes the dummy and waits to be killed: the
/// watcher must then let the dummy go on by itself.
///
/// `Cooldown --guard-hooks-test` installs and removes the guard's hooks in copies of the agents'
/// settings (CLAUDE_CONFIG_DIR and CODEX_HOME must point elsewhere, or it refuses).
@MainActor
enum GuardTest {
    static func setUp(home: String, dummy: String, extra: [String] = []) {
        let root = URL(fileURLWithPath: home).appendingPathComponent("Library/Application Support/Cooldown", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        Settings.testRoot = root
        let suite = "cooldown-guard-test-\(getpid())"
        Settings.testDefaults = UserDefaults(suiteName: suite)
        Settings.testDefaults?.removePersistentDomain(forName: suite)
        RouteGuard.quiet = true
        RouteGuard.installsHooks = false
        ProviderID.testShown = [.codex, .claude]
        // The dummy stands in for Claude Desktop; nothing else is ever frozen.
        Freezer.resolve = { ids in ids.contains("com.anthropic.claudefordesktop") ? [([dummy + "/"] + extra, "Dummy")] : [] }
    }

    /// `Cooldown --guard-first-test <home>`: a new install, from "not answered yet" to the first
    /// address. Made-up answers, its own folder, no app started, nothing frozen.
    static func firstRun(home: String) async -> [String] {
        setUp(home: home, dummy: "")
        Freezer.resolve = { _ in [] }
        var failures: [String] = []
        func expect(_ ok: Bool, _ name: String) { if !ok { failures.append(name) } }
        let guardian = RouteGuard.shared
        var answer = RouteExit(ip: "64.0.0.1", country: "US", colo: "ORD")
        RouteGuard.tracer = { _ in RouteTrace(direct: answer) }

        expect(RouteGuard.allows(.claude), "an install that is set up already: nothing is held")
        RouteGuard.holdsUntilDecision = true
        expect(!RouteGuard.allows(.claude) && !RouteGuard.allows(.codex), "not answered: Cooldown asks the services nothing")
        var threw = false
        do { try await RouteGuard.gate(.codex) } catch { threw = true }
        expect(threw, "not answered: its own requests are refused")

        Settings.set(true, forKey: SettingsKey.guardEnabled)
        Settings.set(true, forKey: SettingsKey.guardDecided)
        guardian.apply()
        await guardian.round()
        expect(!RouteGuard.allows(.claude) && guardian.pending.count == 2 && guardian.asksFirstExit, "first address: asked about, held meanwhile")
        expect(Settings.guardExits.values.allSatisfy(\.isEmpty), "first address: not learned by itself")
        expect((try? String(contentsOf: RouteGuard.dir.appendingPathComponent("known"), encoding: .utf8)) == "", "first address: the hooks take any address as new")

        guardian.answerExit(.refuse, key: guardian.pendingKey)
        await guardian.round()
        expect(!RouteGuard.allows(.claude) && guardian.pending.isEmpty, "\"not my VPN\": held")
        answer = RouteExit(ip: "64.0.0.2", country: "NL", colo: "AMS")
        await guardian.round()
        expect(guardian.pending.count == 2, "the VPN comes on: asked about its address")
        guardian.answerExit(.remember, key: guardian.pendingKey)
        await guardian.round()
        expect(RouteGuard.allows(.claude) && RouteGuard.allows(.codex) && !guardian.asksFirstExit, "\"my VPN\": let go")

        // (Not through GuardOnboarding.notNeeded: that takes the hooks out of the real agents.)
        Settings.set(false, forKey: SettingsKey.guardEnabled)
        guardian.apply()
        expect(RouteGuard.allows(.claude) && !Settings.guardUndecided, "\"no VPN\": nothing held")
        return failures
    }

    static func run(home: String, dummy: String) async -> [String] {
        setUp(home: home, dummy: dummy)
        var failures: [String] = []
        func expect(_ ok: Bool, _ name: String) { if !ok { failures.append(name) } }
        let guardian = RouteGuard.shared
        let us = RouteExit(ip: "64.0.0.1", country: "US", colo: "ORD")
        let us2 = RouteExit(ip: "64.0.0.2", country: "US", colo: "ORD")
        let ru = RouteExit(ip: "95.0.0.1", country: "RU", colo: "ARN")
        func direct(_ exit: RouteExit?) -> RouteTrace { RouteTrace(direct: exit) }
        var answers: [GuardService: RouteTrace] = [.anthropic: direct(us), .openai: direct(us)]
        var calls: [GuardService: Int] = [:]
        var delay: Duration = .zero
        let callsLock = NSLock()
        RouteGuard.tracer = { service in
            callsLock.withLock { calls[service, default: 0] += 1 }
            if delay > .zero { try? await Task.sleep(for: delay) }
            return answers[service] ?? RouteTrace()
        }
        let dummyPid = Freezer.processes(in: [[dummy + "/"]]).first
        expect(dummyPid != nil, "setup: the dummy app is running")
        func running() -> Bool { let s = dummyPid.map(state) ?? "?"; return s.hasPrefix("S") || s.hasPrefix("R") }
        func frozen() -> Bool { (dummyPid.map(state) ?? "").hasPrefix("T") }
        func hookState(_ service: String) -> String {
            (try? String(contentsOf: RouteGuard.dir.appendingPathComponent(service), encoding: .utf8))?.split(separator: " ").first.map(String.init) ?? ""
        }
        func hook(_ service: String, _ when: String, env: [String: String] = [:]) -> (Int32, String) {
            let process = Process()
            process.executableURL = AgentHooks.guardScript
            process.arguments = [service, when]
            process.environment = ["HOME": home, "PATH": "/usr/bin:/bin"].merging(env) { $1 }
            let out = Pipe()
            process.standardOutput = out
            process.standardError = out
            try? process.run()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        let on = RouteGuard.dir.appendingPathComponent("on")

        // 1. Off: nothing is held, nothing is asked.
        expect(RouteGuard.allows(.claude) && RouteGuard.allows(.codex) && RouteGuard.allows(.antigravity), "off: everything allowed")

        // 2. On, both routes through the US: all goes, hooks see "ok".
        Settings.set(true, forKey: SettingsKey.guardEnabled)
        guardian.apply()
        await guardian.round()
        expect(!RouteGuard.allows(.claude) && !RouteGuard.allows(.codex) && Settings.guardExits.values.allSatisfy(\.isEmpty), "first exit: asked about, held meanwhile")
        guardian.answerExit(.remember, key: guardian.pendingKey)
        await guardian.round()
        expect(RouteGuard.allows(.claude) && RouteGuard.allows(.codex), "US: everything allowed")
        expect(hookState("anthropic") == "ok" && hookState("openai") == "ok", "US: hooks told ok")
        expect((try? String(contentsOf: on, encoding: .utf8))?.contains(".app") == true, "US: hooks on, with Cooldown's path")
        expect(guardian.shown["route-guard"] == nil, "US: no warning card")
        expect(running(), "US: dummy app running")
        expect(hook("anthropic", "prompt").0 == 0, "US: hook lets the prompt out")
        expect(Settings.guardExits["anthropic"]?[us.ip] != nil, "US: first exit remembered")

        // 3. Only Anthropic leaks to Russia: only Claude stops; the card is about Claude only.
        answers[.anthropic] = direct(ru)
        await guardian.round()
        expect(!RouteGuard.allows(.claude), "Claude via RU: Claude held")
        expect(RouteGuard.allows(.codex), "Claude via RU: Codex goes on")
        expect(hookState("anthropic") == "block" && hookState("openai") == "ok", "Claude via RU: hook states")
        expect(frozen(), "Claude via RU: Claude's app frozen")
        let card = guardian.shown["route-guard"]
        expect(card.map { $0.title.contains("Claude") && !$0.title.contains("Codex") } ?? false, "Claude via RU: card names Claude only")
        let blocked = hook("anthropic", "prompt")
        expect(blocked.0 == 2 && blocked.1.contains("VPN"), "Claude via RU: hook holds the prompt with a message")
        let step = hook("anthropic", "step")
        expect(step.0 == 0 && step.1.contains("\"continue\":false"), "Claude via RU: hook stops work between steps")
        expect((try? JSONSerialization.jsonObject(with: Data(step.1.utf8))) != nil, "Claude via RU: the step answer is valid JSON")
        expect(hook("openai", "prompt").0 == 0, "Claude via RU: Codex hook still lets prompts out")
        var gateThrew = false
        do { try await RouteGuard.gate(.claude) } catch { gateThrew = true }
        expect(gateThrew, "Claude via RU: Cooldown's own requests to Claude refused")

        // 4. Both through Russia (the VPN is down): everything stops, one card for both.
        answers[.openai] = direct(ru)
        await guardian.round()
        expect(!RouteGuard.allows(.claude) && !RouteGuard.allows(.codex), "VPN down: all held")
        expect(guardian.shown["route-guard"].map { $0.body.contains("Claude") && $0.body.contains("Codex") } ?? false, "VPN down: one card names both")

        // 5. The VPN is back: everything goes on, the app thaws, "VPN is back".
        answers = [.anthropic: direct(us), .openai: direct(us)]
        await guardian.round()
        expect(RouteGuard.allows(.claude) && RouteGuard.allows(.codex), "VPN back: allowed again")
        expect(running(), "VPN back: app thawed")
        expect(guardian.shown["route-guard"] == nil && guardian.shown["route-ok"] != nil, "VPN back: warning gone, 'back' card shown")

        // 6. One lost answer holds requests but neither freezes nor warns; the second freezes
        //    quietly (a VPN stalling for a few seconds); the third warns.
        guardian.dismissForTest("route-ok")
        answers[.anthropic] = direct(nil)
        await guardian.round()
        expect(!RouteGuard.allows(.claude), "one lost answer: requests held")
        expect(running() && guardian.shown["route-guard"] == nil, "one lost answer: no freeze, no card")
        await guardian.round()
        expect(frozen() && guardian.shown["route-guard"] == nil, "two lost answers: frozen, no card yet")
        answers[.anthropic] = direct(us)
        await guardian.round()
        expect(running() && guardian.shown["route-guard"] == nil && guardian.shown["route-ok"] == nil, "a short stall: thawed, no cards at all")
        answers[.anthropic] = direct(nil)
        for _ in 0..<3 { await guardian.round() }
        expect(frozen(), "three lost answers: frozen")
        expect(guardian.shown["route-guard"]?.title.contains(L("Не удалось проверить маршрут к %@", "Claude")) ?? false, "three lost answers: 'could not check' card")
        answers[.anthropic] = direct(us)
        await guardian.round()
        expect(running(), "answers back: thawed")

        // 7. The router moves to another US server: a new address holds work until the person
        //    answers (a question, not an alarm); an old card's answer changes nothing.
        answers[.anthropic] = direct(us2)
        await guardian.round()
        expect(!RouteGuard.allows(.claude) && RouteGuard.allows(.codex), "new US exit: Claude held until answered, Codex goes on")
        expect(hookState("anthropic") == "new" && hook("anthropic", "prompt").0 == 2, "new US exit: the hook holds the prompt")
        expect(frozen(), "new US exit: Claude's app paused")
        expect(guardian.shown["route-guard"] == nil, "new US exit: no alarm card, only the question")
        expect(guardian.pending["anthropic|\(us2.ip)"]?.exit == us2 && guardian.shown["route-exit"] != nil, "new US exit: card asks")
        expect(guardian.shown["route-exit"]?.closable == false, "new US exit: the question cannot be closed without an answer")
        await guardian.round()
        expect(guardian.pending.count == 1, "new US exit: asked once, not every check")
        guardian.dismissForTest("route-exit")
        expect(!guardian.answerExit(.remember, key: "anthropic|9.9.9.9"), "old card: answer ignored")
        expect(guardian.pending["anthropic|\(us2.ip)"] != nil && guardian.shown["route-exit"] != nil, "old card: still waiting, card back")
        let phoneIDs = guardian.shown["route-exit"]?.actions.compactMap(PhoneLink.actionID) ?? []
        expect(phoneIDs.allSatisfy { $0.hasSuffix(guardian.pendingKey) }, "phone: buttons carry the card's addresses")
        // "Only now": work goes on at once, nothing remembered.
        guardian.answerExit(.once, key: guardian.pendingKey)
        await guardian.round()
        expect(RouteGuard.allows(.claude) && running() && hook("anthropic", "prompt").0 == 0, "once: allowed and thawed")
        expect(Settings.guardExits["anthropic"]?[us2.ip] == nil && guardian.pending.isEmpty, "once: not remembered, not asked again")
        // Another new address: held again; refused, forgotten, then remembered.
        let us3 = RouteExit(ip: "64.0.0.3", country: "US", colo: "ORD")
        answers[.anthropic] = direct(us3)
        await guardian.round()
        expect(!RouteGuard.allows(.claude) && guardian.pending["anthropic|\(us3.ip)"] != nil, "second new exit: held and asked")
        guardian.answerExit(.refuse, key: guardian.pendingKey)
        await guardian.round()
        expect(!RouteGuard.allows(.claude) && hook("anthropic", "prompt").0 == 2, "refused exit: held")
        guardian.forget(.anthropic, ip: us3.ip)
        await guardian.round()
        expect(!RouteGuard.allows(.claude) && guardian.pending["anthropic|\(us3.ip)"] != nil, "forgotten refusal: asked again, held meanwhile")
        guardian.answerExit(.remember, key: guardian.pendingKey)
        await guardian.round()
        expect(RouteGuard.allows(.claude) && running() && Settings.guardExits["anthropic"]?[us3.ip] != nil, "remembered exit: allowed, thawed and kept")
        // An address remembered for Claude is the same VPN for Codex: no question.
        answers[.openai] = direct(us3)
        await guardian.round()
        expect(RouteGuard.allows(.codex) && guardian.pending.isEmpty && Settings.guardExits["openai"]?[us3.ip] != nil, "known for another agent: no hold, no question")
        answers[.openai] = direct(us)
        // With the setting off, a new address only asks (the way it was).
        Settings.set(false, forKey: SettingsKey.guardHoldNew)
        let us4 = RouteExit(ip: "64.0.0.4", country: "US", colo: "ORD")
        answers[.anthropic] = direct(us4)
        await guardian.round()
        expect(RouteGuard.allows(.claude) && running() && guardian.pending["anthropic|\(us4.ip)"] != nil, "setting off: work goes on, a card asks")
        expect(guardian.shown["route-exit"]?.closable == true, "setting off: the card can be closed (nothing is held)")
        guardian.answerExit(.remember, key: guardian.pendingKey)
        Settings.set(true, forKey: SettingsKey.guardHoldNew)
        // us2 (allowed "only now" above) is one of the person's addresses for the steps below.
        var exits = Settings.guardExits
        exits["anthropic", default: [:]][us2.ip] = ""
        Settings.guardExits = exits
        guardian.writeHookFiles()
        answers[.anthropic] = direct(us2)
        await guardian.round()
        expect(RouteGuard.allows(.claude) && guardian.pending.isEmpty, "us2 known for the steps below")
        // 7b. The usual answer is a known address, but another answer (IPv6, the other host) comes
        //     from one Cooldown has never seen: Cooldown cannot tell it is the same server, so it
        //     holds and asks, once.
        let us5 = RouteExit(ip: "2001:db8::5", country: "US", colo: "ORD")
        answers[.anthropic] = RouteTrace(direct: us2, answers: [us2, us5])
        await guardian.round()
        expect(!RouteGuard.allows(.claude) && guardian.pending["anthropic|\(us5.ip)"] != nil && guardian.pending["anthropic|\(us2.ip)"] == nil,
               "a new address in a fallback answer: held and asked about that address alone")
        await guardian.round()
        expect(guardian.pending.count == 1, "fallback address: asked once")
        guardian.answerExit(.remember, key: guardian.pendingKey)
        await guardian.round()
        expect(RouteGuard.allows(.claude) && guardian.pending.isEmpty && Settings.guardExits["anthropic"]?[us5.ip] != nil,
               "fallback address remembered: allowed, not asked again")
        // A refused address in a fallback answer stops work at once, whatever the usual answer says.
        Settings.guardRefused = [us4.ip]
        answers[.anthropic] = RouteTrace(direct: RouteGuard.worst([us2, us4], forbidden: Settings.guardForbidden, refused: [us4.ip]), answers: [us2, us4])
        await guardian.round()
        expect(!RouteGuard.allows(.claude), "a refused address in a fallback answer: held")
        Settings.guardRefused = []
        answers[.anthropic] = direct(us2)
        await guardian.round()
        expect(RouteGuard.allows(.claude) && guardian.pending.isEmpty, "back to the usual address")

        // 8. A reading too old counts for nothing.
        if var old = RouteGuard.state.get(.openai) {
            old.at = Date().addingTimeInterval(-RouteGuard.freshFor - 5)
            RouteGuard.state.set(.openai, old)
        }
        expect(!RouteGuard.allows(.codex), "stale reading: held")
        await guardian.round()

        // 9. A network change: requests wait and the apps pause until the check, without a card.
        guardian.networkChanged()
        expect(!RouteGuard.allows(.claude), "network change: requests wait")
        expect(frozen() && guardian.shown["route-guard"] == nil, "network change: paused until checked, no card")
        // The real route: this Mac's own exit is not among the test's made-up addresses, so with new
        // addresses holding work the hook says "new"; with the setting off it lets the prompt out.
        let real = hook("anthropic", "prompt")
        expect((real.0 == 2 && real.1.contains("Cooldown")) || real.0 == 0, "network change: hook checks by itself (real route): \(real.0)")
        Settings.set(false, forKey: SettingsKey.guardHoldNew)
        guardian.writeHookFiles()
        expect(hook("anthropic", "prompt").0 == 0, "network change, new addresses not held: hook lets the real route out")
        Settings.set(true, forKey: SettingsKey.guardHoldNew)
        guardian.writeHookFiles()
        await guardian.round()
        expect(RouteGuard.allows(.claude) && running(), "network change: allowed and going on after the check")

        // 9b. No answer right after a change (the VPN still connecting): still paused, no alarm yet.
        guardian.networkChanged()
        answers[.anthropic] = direct(nil)
        await guardian.round()
        expect(frozen() && guardian.shown["route-guard"] == nil, "change, no answer: paused quietly")
        answers[.anthropic] = direct(us2)
        await guardian.round()
        expect(running(), "change, answer came: going on")

        // 9c. Going to sleep: nothing frozen (the app must answer the system), even if the network
        //     changes meanwhile; on waking, paused until the check, then going on.
        guardian.goingToSleep()
        guardian.networkChanged()
        expect(running() && guardian.shown["route-guard"] == nil, "sleep: nothing frozen, no card")
        guardian.woke()
        expect(frozen() && guardian.shown["route-guard"] == nil, "wake: paused until checked, no card")
        await guardian.round()
        expect(running(), "wake: going on after the check")

        // 10. The network changes during a check: the old results are dropped and it checks again.
        delay = .milliseconds(300)
        async let during: Void = guardian.round()
        try? await Task.sleep(for: .milliseconds(100))
        answers[.anthropic] = direct(ru)
        guardian.networkChanged()
        await during
        expect(!RouteGuard.allows(.claude) && frozen(), "change mid-check: the new route counts")
        delay = .zero
        answers[.anthropic] = direct(us2)
        await guardian.round()

        // 11. A system proxy: the app goes through it (fine), the terminal goes direct (RU).
        answers[.anthropic] = RouteTrace(direct: ru, viaProxy: us2, proxied: true)
        await guardian.round()
        expect(running(), "proxy: the app is not frozen")
        expect(!RouteGuard.allows(.claude) && hookState("anthropic") == "block", "proxy: terminal agents held")
        expect(guardian.shown["route-guard"] == nil && guardian.shown["route-cli"] != nil, "proxy: a quiet note, not an alarm")
        calls = [:]
        var refused = false
        do { try await RouteGuard.gate(.claude) } catch { refused = true }
        expect(refused && calls.isEmpty, "proxy: a refused own request starts no extra check")
        // Both exits new at once (router VPN and proxy): each asked about once.
        let d = RouteExit(ip: "64.0.0.7", country: "US", colo: "ORD"), p = RouteExit(ip: "64.0.0.8", country: "US", colo: "ORD")
        answers[.anthropic] = RouteTrace(direct: d, viaProxy: p, proxied: true)
        await guardian.round()
        await guardian.round()
        expect(guardian.pending.count == 2, "two new exits: both waiting, each once (\(guardian.pending.count))")
        guardian.answerExit(.remember, key: guardian.pendingKey)
        await guardian.round()
        expect(guardian.pending.isEmpty && RouteGuard.allows(.claude), "two new exits: one answer covers both")
        answers[.anthropic] = RouteTrace(direct: us2, viaProxy: ru, proxied: true)
        await guardian.round()
        expect(frozen(), "proxy itself leaking: the app is frozen")
        answers[.anthropic] = direct(us2)
        await guardian.round()

        // 12. A hidden agent is neither checked nor frozen nor counted.
        ProviderID.testShown = [.claude]
        calls = [:]
        answers[.openai] = direct(ru)
        await guardian.round()
        expect(calls[.openai] == nil, "hidden Codex: not checked")
        expect(guardian.shown["route-guard"] == nil && running(), "hidden Codex: no card, nothing frozen")
        ProviderID.testShown = [.codex, .claude]
        answers[.openai] = direct(us)
        await guardian.round()

        // 12a. The time zone card: once per country and zone, put off by "Отложить", none when turned off.
        let berlin = TimeZone(identifier: "Europe/Berlin")!
        Settings.guardTimeZoneWarned = []
        guardian.checkTimeZone(zone: berlin)
        expect(guardian.shown["route-tz"]?.actions.contains(.timeZoneSnooze(3600)) == true, "time zone: a card with 'put off'")
        guardian.dismissForTest("route-tz")
        guardian.checkTimeZone(zone: berlin)
        expect(guardian.shown["route-tz"] == nil, "time zone: not again for the same country and zone")
        guardian.snoozeTimeZone(3600)
        guardian.checkTimeZone(zone: berlin)
        expect(guardian.shown["route-tz"] == nil, "time zone: put off for an hour")
        Settings.guardTimeZoneSnoozed = Date().addingTimeInterval(-1)
        guardian.checkTimeZone(zone: berlin)
        expect(guardian.shown["route-tz"] != nil, "time zone: back once the hour is over")
        guardian.dismissForTest("route-tz")
        Settings.guardTimeZoneWarned = []
        Settings.set(false, forKey: SettingsKey.guardTimeZoneCard)
        guardian.checkTimeZone(zone: berlin)
        expect(guardian.shown["route-tz"] == nil && guardian.timeZoneNote != nil, "time zone: card off, the note in Settings stays")
        Settings.set(true, forKey: SettingsKey.guardTimeZoneCard)

        // 12b. Antigravity alone: Google's own route is checked, more rarely, and holds it alone.
        ProviderID.testShown = [.antigravity]
        calls = [:]
        answers[.google] = direct(us)
        await guardian.round()
        expect(calls[.google] == 1 && calls[.anthropic] == nil, "Antigravity alone: only Google checked")
        expect(RouteGuard.allows(.antigravity), "Antigravity alone, US: allowed")
        await guardian.round()
        expect(calls[.google] == 1, "Antigravity alone: Google not asked again within a minute")
        answers[.google] = direct(ru)
        guardian.forgetReadings()
        await guardian.round()
        expect(!RouteGuard.allows(.antigravity), "Google via RU: Antigravity held")
        let googleCard = guardian.shown["route-guard"]
        expect(googleCard.map { $0.body.contains("Antigravity") && !$0.body.contains("Codex") && !$0.body.contains("Claude Code") } ?? false,
               "Google via RU: card names Antigravity only, no hooks promised")
        answers[.google] = direct(us)
        guardian.forgetReadings()
        await guardian.round()
        expect(RouteGuard.allows(.antigravity) && guardian.shown["route-guard"] == nil, "Google back: allowed, card gone")
        ProviderID.testShown = [.codex, .claude]
        await guardian.round()

        // 12c. The guard switched off for one agent: not checked, allowed, its hook lets it through.
        guardian.setOff(.openai, true)
        calls = [:]
        answers[.openai] = direct(ru)
        await guardian.round()
        expect(calls[.openai] == nil && RouteGuard.allows(.codex), "one agent off: not checked, allowed")
        expect(hook("openai", "prompt").0 == 0, "one agent off: its hook lets prompts out")
        guardian.setOff(.openai, false)
        await guardian.round()
        expect(!RouteGuard.allows(.codex) && hook("openai", "prompt").0 == 2, "one agent on again: checked and held")
        answers[.openai] = direct(us)
        await guardian.round()

        // 13. Two checks at once: the second waits its turn instead of running alongside.
        calls = [:]
        delay = .milliseconds(300)
        async let first: Void = guardian.round()
        async let second: Void = guardian.round()
        _ = await (first, second)
        expect(calls[.anthropic] == 1 && calls[.openai] == 1, "two rounds at once: each service asked once")
        delay = .zero

        // 14. Paused: all goes, hooks off, nothing checked; resumed: on again.
        answers = [.anthropic: direct(ru), .openai: direct(ru)]
        await guardian.round()
        guardian.pause(3600)
        calls = [:]
        await guardian.round()
        expect(calls.isEmpty, "paused: nothing checked")
        expect(RouteGuard.allows(.claude) && RouteGuard.allows(.codex), "paused: allowed")
        expect(hook("anthropic", "prompt").0 == 0, "paused: hooks let prompts out")
        // Cooldown's path, the end of the pause, Cooldown's process.
        expect((try? String(contentsOf: on, encoding: .utf8))?.split(separator: "\n").count == 3, "paused: the end of the pause is written for the hooks")
        expect(running() && guardian.shown["route-guard"] == nil, "paused: thawed, no warning")
        guardian.pause(nil)
        await guardian.round()
        expect(!RouteGuard.allows(.claude) && hook("anthropic", "prompt").0 == 2 && frozen(), "resumed: held again")

        // 15. Turned off during an episode and on again: the warning comes back (no stale flags).
        Settings.set(false, forKey: SettingsKey.guardEnabled)
        guardian.apply()
        expect(running() && RouteGuard.allows(.claude), "off: thawed and allowed")
        Settings.set(true, forKey: SettingsKey.guardEnabled)
        guardian.apply()
        await guardian.round()
        expect(guardian.shown["route-guard"] != nil && frozen(), "on again: warned and frozen again")

        // 16. Turned off in the middle of a check: nothing happens afterwards (no freeze, no card).
        answers = [.anthropic: direct(us), .openai: direct(us)]
        await guardian.round()
        answers = [.anthropic: direct(RouteExit(ip: "64.0.0.9", country: "US", colo: "ORD")), .openai: direct(ru)]
        delay = .milliseconds(400)
        async let midway: Void = guardian.round()
        try? await Task.sleep(for: .milliseconds(100))
        Settings.set(false, forKey: SettingsKey.guardEnabled)
        guardian.apply()
        await midway
        delay = .zero
        expect(RouteGuard.allows(.claude) && RouteGuard.allows(.codex) && running(), "off mid-check: allowed, not frozen")
        expect(guardian.pending.isEmpty && guardian.shown["route-exit"] == nil, "off mid-check: no late exit card")
        expect(hook("anthropic", "prompt").0 == 0, "off mid-check: hook lets prompts out")

        // 17. Right after launch Cooldown's own request waits for the first check, then goes.
        answers = [.anthropic: direct(us), .openai: direct(us)]
        Settings.set(true, forKey: SettingsKey.guardEnabled)
        guardian.apply()
        await guardian.round()
        guardian.forgetReadings()
        delay = .milliseconds(300)
        let started = Date()
        var went = false
        do { try await RouteGuard.gate(.codex); went = true } catch {}
        expect(went && Date().timeIntervalSince(started) >= 0.25, "first launch: own request waited for the check, then went")
        delay = .zero

        // 18. The hook on its own: Cooldown deleted, or a proxy named in the terminal.
        try? "block \(Int(Date().timeIntervalSince1970))\n".write(to: RouteGuard.dir.appendingPathComponent("anthropic"), atomically: true, encoding: .utf8)
        try? "/Applications/Cooldown-deleted-\(getpid()).app\n".write(to: on, atomically: true, encoding: .utf8)
        expect(hook("anthropic", "prompt").0 == 0, "hook: Cooldown deleted, nothing held")
        guardian.writeHookFiles()
        let proxied = hook("anthropic", "prompt", env: ["HTTPS_PROXY": "http://127.0.0.1:9"])
        expect(proxied.0 == 2 && proxied.1.contains(L("Cooldown: не удалось проверить маршрут к %@. Запрос не отправлен — проверьте VPN и повторите.", "Claude")),
               "hook: a terminal proxy is checked by the hook itself")

        // 19. The real thing, over the network: both services answer with a country.
        let realA = await RouteGuard.trace(.anthropic), realO = await RouteGuard.trace(.openai), realG = await RouteGuard.trace(.google)
        expect(realA.direct?.country.count == 2 && realO.direct?.country.count == 2, "real check: both services answered")
        expect(realG.direct?.country.count == 2, "real check: Google answered")

        // 20. Turned off: thawed, hooks off, nothing held.
        Settings.set(false, forKey: SettingsKey.guardEnabled)
        guardian.apply()
        expect(RouteGuard.allows(.claude) && RouteGuard.allows(.codex) && running(), "off again: allowed, thawed")
        expect(hook("anthropic", "prompt").0 == 0, "off again: hook lets prompts out")
        return failures
    }

    /// Which processes are taken for an app: its own, what belongs to it, never Cooldown's own
    /// children or other programs the app started. `tree.app` runs `/bin/sleep` as a child.
    static func tree(home: String, dummy: String) -> [String] {
        setUp(home: home, dummy: dummy)
        var failures: [String] = []
        func expect(_ ok: Bool, _ name: String) { if !ok { failures.append(name) } }
        let bundleOnly = Freezer.processes(in: [[dummy + "/"]])
        let withSleep = Freezer.processes(in: [[dummy + "/", "/bin/sleep"]])
        expect(bundleOnly.count == 1, "tree: the app alone (\(bundleOnly.count))")
        expect(withSleep.count == 2, "tree: the app and its child from a folder that belongs to it (\(withSleep.count))")
        // A copy of the app started by Cooldown itself is never taken.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: dummy + "/Contents/MacOS/tree")
        try? child.run()
        usleep(300_000)
        let after = Freezer.processes(in: [[dummy + "/"]])
        expect(!after.contains(child.processIdentifier), "tree: Cooldown's own child left alone")
        child.terminate()
        return failures
    }

    /// `--guard-test-terminal <home> <dummy binary>`: a command-line agent in a terminal (the dummy
    /// copied as `claude`, run under `script` for a terminal of its own) is found and frozen; a
    /// program of another name in a terminal is not.
    static func terminal(home: String, dummy: String) -> [String] {
        setUp(home: home, dummy: home + "/none.app")
        var failures: [String] = []
        func expect(_ ok: Bool, _ name: String) { if !ok { failures.append(name) } }
        func spawn(_ name: String) -> Process {
            let copy = home + "/bin/" + name
            try? FileManager.default.createDirectory(atPath: home + "/bin", withIntermediateDirectories: true)
            try? FileManager.default.removeItem(atPath: copy)
            try? FileManager.default.copyItem(atPath: dummy, toPath: copy)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
            process.arguments = ["-q", "/dev/null", copy]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            try? process.run()
            return process
        }
        let agent = spawn("claude"), other = spawn("notanagent")
        usleep(500_000)
        func pids(_ name: String) -> [pid_t] {
            let task = Process(); let out = Pipe()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
            task.arguments = ["-f", "^" + home + "/bin/" + name] // the program itself, not `script` running it
            task.standardOutput = out
            try? task.run(); task.waitUntilExit()
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n").compactMap { pid_t($0) }
        }
        let agentPid = pids("claude").first, otherPid = pids("notanagent").first
        expect(agentPid != nil && otherPid != nil, "terminal: both programs running")
        // Both run under `script`, which this test started: Cooldown's own children are never
        // taken, so first that, then with the rule lifted for the test.
        expect(agentPid.map(Freezer.terminal([.anthropic]).pids.contains) == false, "terminal: what Cooldown started itself is never taken")
        Freezer.onlyUnderForTest = home + "/bin/"
        defer { Freezer.onlyUnderForTest = nil }
        let found = Freezer.terminal([.anthropic])
        expect(agentPid.map(found.pids.contains) == true, "terminal: the agent is found")
        expect(otherPid.map(found.pids.contains) == false, "terminal: another program is not")
        expect(agentPid.map(Freezer.terminal([.openai]).pids.contains) == false, "terminal: another service's agents only")
        Freezer.shared.set([], terminal: [.anthropic])
        expect(agentPid.map(state)?.hasPrefix("T") == true && otherPid.map(state)?.hasPrefix("T") == false, "terminal: only the agent frozen")
        Freezer.shared.thawAll()
        expect(agentPid.map(state)?.hasPrefix("T") == false, "terminal: let go")
        agent.terminate(); other.terminate()
        if let agentPid { kill(agentPid, SIGKILL) }
        if let otherPid { kill(otherPid, SIGKILL) }
        return failures
    }

    static func hooks() -> [String] {
        var failures: [String] = []
        func expect(_ ok: Bool, _ name: String) { if !ok { failures.append(name) } }
        let real = FileManager.default.homeDirectoryForCurrentUser
        func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
        guard resolved(ClaudePaths.home) != resolved(real.appendingPathComponent(".claude")),
              resolved(CodexPaths.home) != resolved(real.appendingPathComponent(".codex")),
              resolved(AntigravityGuard.configFolder) != resolved(real.appendingPathComponent(".gemini/config")) else {
            return ["refused: CLAUDE_CONFIG_DIR / CODEX_HOME / COOLDOWN_GEMINI_CONFIG point at the real folders"]
        }
        // The guard script goes to a scratch folder too, never the real Cooldown folder, and
        // settings to a scratch store.
        Settings.testRoot = ClaudePaths.home.deletingLastPathComponent().appendingPathComponent("cooldown-support")
        let suite = "cooldown-hooks-test-\(getpid())"
        Settings.testDefaults = UserDefaults(suiteName: suite)
        defer { Settings.testDefaults?.removePersistentDomain(forName: suite) }
        let files = [AgentHooks.Agent.claude: ClaudePaths.settings, .codex: CodexPaths.home.appendingPathComponent("hooks.json")]
        func json(_ url: URL) -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
        }
        func save(_ root: [String: Any], _ url: URL) {
            try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]).write(to: url)
        }
        func groups(_ root: [String: Any], _ event: String) -> [[String: Any]] {
            ((root["hooks"] as? [String: Any])?[event] as? [[String: Any]]) ?? []
        }
        func same(_ a: Any, _ b: Any) -> Bool {
            let x = try? JSONSerialization.data(withJSONObject: a, options: .sortedKeys)
            let y = try? JSONSerialization.data(withJSONObject: b, options: .sortedKeys)
            return x != nil && x == y
        }
        func isGuard(_ group: [String: Any]) -> Bool {
            ((group["hooks"] as? [[String: Any]]) ?? []).contains { ($0["command"] as? String)?.contains(AgentHooks.guardMarker) == true }
        }
        for (agent, url) in files {
            let before = json(url)
            let regular = AgentHooks.status(agent)
            do { try AgentHooks.installGuard(agent) } catch { failures.append("\(agent): install threw \(error)") }
            do { try AgentHooks.installGuard(agent) } catch { failures.append("\(agent): second install threw \(error)") }
            let after = json(url)
            for (event, value) in (before["hooks"] as? [String: Any]) ?? [:] {
                let old = (value as? [[String: Any]]) ?? []
                let new = groups(after, event)
                expect(new.count >= old.count && same(Array(new.prefix(old.count)), old), "\(agent): \(event) entries kept in place")
            }
            for event in agent == .claude ? ["UserPromptSubmit", "PostToolBatch"] : ["UserPromptSubmit"] {
                let added = groups(after, event).filter(isGuard)
                expect(added.count == 1, "\(agent): exactly one guard hook in \(event) after two installs (\(added.count))")
                expect(groups(after, event).last.map(isGuard) ?? false, "\(agent): guard hook last in \(event)")
            }
            expect(AgentHooks.status(agent) == regular, "\(agent): Cooldown's own hooks status unchanged")
            expect(AgentHooks.guardStatus(agent) != .off, "\(agent): guard hook seen as installed")
            if agent == .claude {
                let handler = groups(after, "UserPromptSubmit").last?["hooks"] as? [[String: Any]]
                expect((handler?.first?["onFailure"] as? String) == "block", "claude: guard hook blocks on failure")
            }
            if agent == .codex {
                // Another tool's hook added after the guard: removing the guard must not move it.
                var root = after
                var hooks = root["hooks"] as? [String: Any] ?? [:]
                let later: [String: Any] = ["hooks": [["type": "command", "command": "/bin/true later-tool"]]]
                hooks["UserPromptSubmit"] = groups(after, "UserPromptSubmit") + [later]
                root["hooks"] = hooks
                save(root, url)
                let positions = groups(root, "UserPromptSubmit").count
                try? AgentHooks.uninstallGuard(agent)
                expect(groups(json(url), "UserPromptSubmit").count == positions, "codex: a later hook keeps its place (and trust)")
                hooks["UserPromptSubmit"] = groups(after, "UserPromptSubmit")
                root["hooks"] = hooks
                save(root, url)
            }
            do { try AgentHooks.uninstallGuard(agent) } catch { failures.append("\(agent): uninstall threw \(error)") }
            expect(same(json(url), before), "\(agent): removing the guard restores the file exactly")
            expect(AgentHooks.guardStatus(agent) == .off, "\(agent): guard hook gone")
        }
        // The hook behind "Продлить" (keeping a session's cache warm): its own Stop entry, in the
        // background with a wake-up, once however often installed; removing it restores the file.
        if let claude = files[.claude] {
            let before = json(claude)
            do {
                try AgentHooks.installKeep()
                try AgentHooks.installKeep()
                let keep = groups(json(claude), "Stop").filter {
                    ((($0["hooks"] as? [[String: Any]]) ?? []).contains { ($0["command"] as? String)?.contains(AgentHooks.keepMarker) == true })
                }
                let handler = (keep.first?["hooks"] as? [[String: Any]])?.first
                expect(keep.count == 1 && handler?["asyncRewake"] as? Bool == true && handler?["async"] as? Bool == true,
                       "claude: one keep-warm hook, in the background with a wake-up")
                expect(AgentHooks.keepStatus() != .off && AgentHooks.status(.claude) == AgentHooks.status(.claude), "claude: keep-warm hook seen")
                try AgentHooks.uninstallKeep()
                expect(same(json(claude), before) && AgentHooks.keepStatus() == .off, "claude: removing the keep-warm hook restores the file exactly")
            } catch {
                failures.append("claude keep-warm hook: \(error)")
            }
            // The script itself: valid shell, and it leaves at once outside an interactive session.
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/bin/sh")
            check.arguments = ["-n", AgentHooks.keepScript.path]
            try? check.run(); check.waitUntilExit()
            expect(check.terminationStatus == 0, "keep-warm script: valid shell")
            let quick = Process()
            quick.executableURL = AgentHooks.keepScript
            quick.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin", "CLAUDE_CODE_SESSION_ATTENDED": "0"]
            quick.standardInput = FileHandle.nullDevice
            let started = Date()
            try? quick.run(); quick.waitUntilExit()
            expect(quick.terminationStatus == 0 && Date().timeIntervalSince(started) < 2, "keep-warm script: claude -p is never kept waiting")
        }
        // Cooldown's own hooks in Codex with another tool's after them: turning them off leaves a
        // do-nothing entry in place (Codex trusts by position), turning them on reuses that place.
        let codex = files[.codex]!
        let original = json(codex)
        do {
            try AgentHooks.install(.codex)
            let asking = groups(json(codex), "PermissionRequest")
            try AgentHooks.install(.codex)
            expect(asking.count - groups(original, "PermissionRequest").count == 2 && groups(json(codex), "PermissionRequest").count == asking.count,
                   "codex: one hook that reports a request and one that answers it, once each")
            var root = json(codex)
            var hooks = root["hooks"] as? [String: Any] ?? [:]
            let other: [String: Any] = ["hooks": [["type": "command", "command": "echo other-tool"]]]
            hooks["Stop"] = groups(root, "Stop") + [other]
            root["hooks"] = hooks
            save(root, codex)
            let count = groups(json(codex), "Stop").count
            try AgentHooks.uninstall(.codex)
            let after = groups(json(codex), "Stop")
            expect(after.count == count && same(after.last as Any, other), "codex hooks off: another tool's hook keeps its place")
            expect(AgentHooks.status(.codex) == .off, "codex hooks off: reported off")
            try AgentHooks.install(.codex)
            expect(groups(json(codex), "Stop").count == count, "codex hooks on again: the same place is reused")
            try AgentHooks.uninstall(.codex)
        } catch {
            failures.append("codex hooks: \(error)")
        }
        save(original, codex)
        // Antigravity: its own named entry in hooks.json, others left as they were.
        if let gemini = ProcessInfo.processInfo.environment["COOLDOWN_GEMINI_CONFIG"] {
            let file = URL(fileURLWithPath: gemini).appendingPathComponent("hooks.json")
            let other: [String: Any] = ["lint": ["PostToolUse": [["matcher": "*", "hooks": [["command": "./lint.sh"]]]]]]
            save(other, file)
            do {
                try AntigravityGuard.install()
                let root = json(file)
                expect(root["lint"] != nil && (root[AntigravityGuard.name] as? [String: Any])?["PreInvocation"] != nil, "antigravity: guard hook added beside others")
                expect(AntigravityGuard.status == .on, "antigravity: guard hook on")
                try AntigravityGuard.uninstall()
                expect(same(json(file), other), "antigravity: removing the guard restores the file exactly")
            } catch {
                failures.append("antigravity hooks: \(error)")
            }
        } else {
            failures.append("COOLDOWN_GEMINI_CONFIG not set: the Antigravity part was not run")
        }
        return failures
    }

    /// Freezes the dummy, says which process, and waits to be killed.
    static func hold(home: String, dummy: String) -> Never {
        setUp(home: home, dummy: dummy, extra: ["/bin/sleep"])
        Freezer.shared.set(["com.anthropic.claudefordesktop"])
        print("frozen \(Freezer.shared.frozen.map(String.init).joined(separator: " "))")
        fflush(stdout)
        while true { sleep(60) }
    }

    /// `ps` state letters: T stopped, S sleeping, R running.
    static func state(_ pid: pid_t) -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-o", "stat=", "-p", String(pid)]
        let out = Pipe()
        process.standardOutput = out
        try? process.run()
        process.waitUntilExit()
        return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
