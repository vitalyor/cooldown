import CooldownFilterCore
import CooldownLink
import Foundation

/// Cooldown's own checks of the rules that must never break: run with `Cooldown --selftest`
/// (the release script runs it before publishing) and from Settings → Diagnostics.
@MainActor
enum SelfTest {
    static func run() -> [String] {
        var failures = ResumeSelfTest.run() + FilterSelfTest.run()
        func expect(_ condition: Bool, _ name: String) { if !condition { failures.append(name) } }

        // Claude's plan, from Claude Code's account record.
        expect(ClaudePlan.describe(type: "claude_max", tier: "default_claude_max_5x") == "Max 5×", "plan: Max 5x")
        do {
            let now = Date()
            let week = LimitWindow(kind: .weekly, usedPercent: 46, durationMinutes: 10080, resetsAt: now.addingTimeInterval(86400))
            var snap = LimitSnapshot(provider: .codex, weekly: week, fetchedAt: now)
            expect(AppModel.menuRemaining(snap, weekly: false, now) == 100, "menu: unstarted 5h window is full")
            expect(AppModel.menuRemaining(snap, weekly: true, now) == 54, "menu: weekly shown when chosen")
            snap.session = LimitWindow(kind: .session, usedPercent: 30, durationMinutes: 300, resetsAt: now.addingTimeInterval(3600))
            expect(AppModel.menuRemaining(snap, weekly: false, now) == 70, "menu: 5h window shown")
            expect(AppModel.menuRemaining(nil, weekly: false, now) == nil, "menu: no data stays blank")
            expect(AppModel.menuRemaining(snap, weekly: false, now.addingTimeInterval(4 * 3600)) == nil, "menu: hours-old numbers give way to a dash")
        }
        // Limits shown as left (the default) or as spent: one helper for number and word.
        do {
            expect(LimitShown.value(remaining: 30, used: false) == 30 && LimitShown.value(remaining: 30, used: true) == 70,
                   "shown: 30% left is 70% used")
            expect(LimitShown.value(remaining: 130, used: true) == 0 && LimitShown.value(remaining: -5, used: true) == 100,
                   "shown: kept within 0…100")
            expect(LimitShown.word(used: false) == L("осталось") && LimitShown.word(used: true) == L("использовано"),
                   "shown: the word follows")
            var line = MenuLine(remaining: 30, color: .systemBlue, mark: .prompt)
            expect(line.number == "30%" && line.shown == 30, "menu: the number shows what is left by default")
            line.used = true
            expect(line.number == "70%" && line.shown == 70, "menu: the number shows what is spent when chosen")
            expect(MenuLine(remaining: nil, color: .systemBlue, mark: .prompt, used: true).number == "—", "menu: no data stays a dash when spent is shown")
        }
        // Versions: betas sit between releases, a stable one is past its betas.
        do {
            let newer = GitHubUpdater.isNewer
            expect(newer("1.2.10", "1.2.9") && !newer("1.2.9", "1.2.10") && !newer("1.4.5", "1.4.5"), "versions: numbers part by part")
            expect(newer("1.4.6-beta.1", "1.4.5") && newer("1.4.6-beta.2", "1.4.6-beta.1") && newer("1.4.6-beta.10", "1.4.6-beta.9"), "versions: betas move on")
            expect(newer("1.4.6", "1.4.6-beta.3") && !newer("1.4.6-beta.3", "1.4.6") && !newer("1.4.5", "1.4.6-beta.1"), "versions: stable past its betas")
            expect(!newer("", "1.0") && newer("1.0", ""), "versions: nothing is oldest")
        }
        // VPN guard: a Cloudflare trace read right, and the verdicts it leads to.
        do {
            let exit = RouteExit.parse("fl=1\nh=api.anthropic.com\nip=64.188.1.2\nts=1.0\ncolo=ORD\nloc=us\nwarp=off\n")
            expect(exit == RouteExit(ip: "64.188.1.2", country: "US", colo: "ORD"), "guard: trace parsed")
            expect(RouteExit.parse("<html>blocked</html>") == nil, "guard: not a trace")
            let google = RouteExit.parseGoogle(#")]}'\n\n[["yt.sw.adr",null,[[["ru","RU",null,"95.27.150.254",null,"Robot"]]]]]"#)
            expect(google == RouteExit(ip: "95.27.150.254", country: "RU", colo: ""), "guard: Google's view parsed")
            expect(RouteExit.parseGoogle("<html>sorry</html>") == nil, "guard: not Google's data")
            let us = RouteExit(ip: "1.1.1.1", country: "US", colo: ""), ru = RouteExit(ip: "2.2.2.2", country: "RU", colo: "")
            expect(RouteGuard.worst([nil, us, ru], forbidden: ["RU"]) == ru && RouteGuard.worst([nil, us, nil], forbidden: ["RU"]) == us
                   && RouteGuard.worst([nil, nil], forbidden: []) == nil, "guard: the worst of several hosts counts")
            let moscow = TimeZone(identifier: "Europe/Moscow")!, newYork = TimeZone(identifier: "America/New_York")!
            expect(TimeZoneCheck.mismatch(country: "US", zone: newYork) == false && TimeZoneCheck.mismatch(country: "US", zone: moscow) == true
                   && TimeZoneCheck.mismatch(country: "RU", zone: moscow) == false && TimeZoneCheck.mismatch(country: "ZZ", zone: moscow) == nil,
                   "guard: time zone against the exit country")
            expect(NetWatch.fingerprint().contains("|"), "guard: network fingerprint")
            expect(TimeZoneSwitch.valid("America/New_York") && !TimeZoneSwitch.valid("America/New_York; rm -rf /")
                   && !TimeZoneSwitch.valid("Nowhere/Fake") && !TimeZoneSwitch.valid("UTC'\""), "time zone: only real zone names reach the command")
            expect(TimeZoneCheck.zones["US"]?.first == "America/New_York", "time zone: a country's main zone")
            let notes = "**English** · [Русский](#русский)\n\n### New\n- **Beta.** One\n\n---\n\n### Русский\n\n**Новое**\n- **Бета.** Одно\n" // l10n:skip
            let parts = ReleaseNotesView.parts(notes)
            expect(ReleaseNotesView.blocks(parts.english) == [.heading("New"), .bullet("**Beta.** One")], "release notes: English blocks")
            expect(ReleaseNotesView.blocks(parts.russian ?? "") == [.heading("Новое"), .bullet("**Бета.** Одно")], "release notes: Russian blocks") // l10n:skip
            expect(String(ReleaseNotesView.inline("**Бета.** Одно").characters) == "Бета. Одно", "release notes: no Markdown marks shown") // l10n:skip
            let forbidden: Set<String> = ["RU", "BY"]
            expect(RouteVerdict.judge(exit, forbidden: forbidden, refused: []) == .ok, "guard: allowed country")
            expect(RouteVerdict.judge(RouteExit(ip: "1.1.1.1", country: "RU", colo: "ARN"), forbidden: forbidden, refused: []) == .forbidden, "guard: forbidden country")
            expect(RouteVerdict.judge(exit, forbidden: forbidden, refused: ["64.188.1.2"]) == .refused, "guard: refused address")
            expect(RouteVerdict.judge(nil, forbidden: forbidden, refused: []) == .unchecked, "guard: no answer is not ok")
            // IPv4 and IPv6 judged together: a forbidden family wins, a missing one does not count.
            let ruExit = RouteExit(ip: "2a00::1", country: "RU", colo: "ARN")
            expect(RouteGuard.worst(exit, ruExit, forbidden: forbidden) == ruExit, "guard: IPv6 leaking to RU wins")
            expect(RouteGuard.worst(ruExit, exit, forbidden: forbidden) == ruExit, "guard: IPv4 leaking to RU wins")
            expect(RouteGuard.worst(nil, exit, forbidden: forbidden) == exit, "guard: IPv6 only is enough")
            expect(RouteGuard.worst(exit, nil, forbidden: forbidden) == exit, "guard: no IPv6 is fine")
            expect(RouteGuard.worst(nil, nil, forbidden: forbidden) == nil, "guard: no answer on either family")
            expect(AgentHooks.guardCommand("anthropic", "prompt").contains("[ -x"), "guard: missing script lets the agent go")
            expect(!AgentHooks.guardCommand("anthropic", "prompt").contains(AgentHooks.marker), "guard: hook kept apart from the others")
            failures += guardPacing()
        }
        // A permission card goes away once Claude got its answer in its own window: the result of
        // that very call is in the transcript (another call's result is not enough).
        do {
            let use = #"{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"ls"}},{"type":"tool_use","id":"t2","name":"Read","input":{"file_path":"/a"}}]}}"#
            let other = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t2","content":"x"}]}}"#
            let mine = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"y"}]}}"#
            let input: [String: Any] = ["command": "ls"]
            expect(!ClaudeAsks.answered("partial line\n" + use + "\n" + other, tool: "Bash", input: input), "asks: a neighbour's result keeps the card")
            expect(ClaudeAsks.answered(use + "\n" + other + "\n" + mine, tool: "Bash", input: input), "asks: answered in Claude, card goes")
            expect(ClaudeAsks.answered(use + "\n" + mine, tool: "Bash", input: ["command": "ls", "_approval": "…"]), "asks: the app's own fields ignored")
            expect(!ClaudeAsks.answered(use + "\n" + mine, tool: "Bash", input: ["command": "rm"]), "asks: another input is another call")
        }
        // Menu bar lines: old single choices still read the same, any two can be chosen, order is fixed.
        expect(Settings.menuProviders("lowest") == [.codex, .claude], "menu lines: old default")
        expect(Settings.menuProviders("claude") == [.claude], "menu lines: old single choice")
        expect(Settings.menuProviders("antigravity,codex") == [.codex, .antigravity], "menu lines: fixed order")
        expect(Settings.menuProviders("codex,claude,antigravity").count == 2, "menu lines: at most two")
        expect(Settings.menuProviders("nonsense").isEmpty, "menu lines: unknown ignored")
        do {
            // Friendly forecast lines: ten 5-hour windows in a row never repeat a phrase.
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            let lines = (0..<10).map { i in
                Banter.line(.lasts(usedAtReset: 40), window: LimitWindow(kind: .session, usedPercent: 10, durationMinutes: 300,
                                                            resetsAt: start.addingTimeInterval(Double(i) * 18_000)),
                            now: Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: start)!)
            }
            expect(Set(lines).count == 10, "banter: no repeats across ten windows")
            expect([Banter.night, Banter.exhausted, Banter.idle, Banter.lasts, Banter.almostOut, Banter.fast].allSatisfy { $0.count >= 8 }, "banter: every mood has a full set")
        }
        do {
            // Antigravity's /usage reply: the first group gives the main windows, others are extras.
            let reply = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly","remaining_fraction":0.8,"reset_time":"2026-11-25T06:48:38Z"},{"window":"5h","remaining_fraction":0.25,"reset_time":"2026-11-18T11:48:38Z"}]},{"name":"Claude and GPT models","buckets":[{"window":"5h","remaining_fraction":1,"reset_time":"2026-11-18T11:48:38Z"}]}]}}}"#
            let snap = try? AntigravityLimits.parse(Data(reply.utf8), now: Date())
            expect(snap?.session.map { abs($0.usedPercent - 75) < 0.01 } == true, "antigravity: 5h window")
            expect(snap?.weekly.map { abs($0.usedPercent - 20) < 0.01 } == true, "antigravity: weekly window")
            expect(snap?.extras.count == 1 && snap?.extras.first?.label?.hasPrefix("Claude and GPT") == true, "antigravity: other group as extra")
            expect((try? AntigravityLimits.parse(Data(#"{"status":"ERROR","response":"Not signed in"}"#.utf8), now: Date())) == nil, "antigravity: error reply")
        }
        expect(ClaudePlan.describe(type: "claude_max", tier: "default_claude_max_20x") == "Max 20×", "plan: Max 20x")
        expect(ClaudePlan.describe(type: "claude_pro", tier: nil) == "Pro", "plan: Pro")
        expect(ClaudePlan.describe(type: "something_else", tier: nil) == nil, "plan: unknown")
        // /usage pace after Claude stops: a minute at first, growing to five, never beyond.
        expect(ClaudeUsageCLI.decay(after: 0) == 60, "usage pace right after work")
        expect(ClaudeUsageCLI.decay(after: 4 * 60) == 180, "usage pace grows")
        expect(ClaudeUsageCLI.decay(after: 20 * 60) == 300, "usage pace capped at 5 min")
        // A Claude Desktop permission prompt's title.
        expect(ClaudeDesktopWatcher.isPromptTitle("Claude хочет использовать Neurover prepare generation из neurover-api"), "prompt title ru") // l10n:skip
        expect(ClaudeDesktopWatcher.isPromptTitle("Claude wants to use Search from Drive"), "prompt title en")
        expect(!ClaudeDesktopWatcher.isPromptTitle("Входные данные показаны не полностью"), "prompt side note is not a title") // l10n:skip

        // Codex's permission hook: only what Codex accepts is answered, only what is shown is allowed.
        do {
            let allow = ClaudeAsks.codexAnswer("allow")?["hookSpecificOutput"] as? [String: Any]
            expect((allow?["decision"] as? [String: Any])?.keys.sorted() == ["behavior"], "codex: allow carries nothing else")
            expect(ClaudeAsks.codexAnswer("allowSession") == nil, "codex: no answer for the whole session")
            func card(_ tool: String, _ input: [String: Any]) -> AgentRequest? {
                ClaudeAsks.codexCard(["session_id": "s", "tool_name": tool, "tool_input": input], id: "1-x-codex")
            }
            expect(card("Bash", ["command": "ls"])?.detail == "ls" && card("Bash", ["command": "ls"])?.choices.first?.id == "allow", "codex: a command")
            expect(card("apply_patch", ["command": "*** Begin Patch\n*** Update File: a.txt\n+x\n*** Add File: b.txt"])?.detail == "a.txt\n+ b.txt", "codex: files of a patch")
            expect(card("mcp__x__y", [:])?.choices.contains { $0.id == "allow" } == false, "codex: nothing to show, nothing to allow")
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("cooldown-reviewer-\(getpid())")
            defer { try? FileManager.default.removeItem(at: file) }
            try? Data(#"{"approvals_reviewer":"user"}{"approvals_reviewer":"auto_review"}"#.utf8).write(to: file)
            expect(ClaudeAsks.reviewerDecides(file.path), "codex: its own reviewer decides")
            try? Data(#"{"approvals_reviewer":"auto_review"}{"approvals_reviewer":"user"}"#.utf8).write(to: file)
            expect(!ClaudeAsks.reviewerDecides(file.path) && !ClaudeAsks.reviewerDecides(nil), "codex: the person decides")
        }

        // Work chats in the ChatGPT window: the sidebar's mark starts and ends a turn.
        do {
            func look(_ running: Set<String>, rest: Set<String> = [], local: Set<String> = []) -> ChatGPTLook {
                var look = ChatGPTLook()
                look.add(rows: running.union(rest), running: running, open: nil, stop: false)
                look.local = local
                return look
            }
            let t = Date(timeIntervalSince1970: 1_000_000)
            var turns = ChatGPTTurns()
            expect(turns.apply(look(["A"], rest: ["B"]), now: t) == [.started("A", since: t)] && turns.working["A"]?.sawStart == false, "work chat already running")
            expect(turns.apply(look(["A", "B"]), now: t + 3) == [.started("B", since: t + 3)], "second work chat")
            expect(turns.apply(look(["B"], rest: ["A"]), now: t + 6).isEmpty && turns.working["A"] != nil, "a mark gone once is not the end")
            expect(turns.apply(look(["A", "B"]), now: t + 9).isEmpty && turns.working["A"]?.idle == nil, "the mark is back")
            _ = turns.apply(look(["A"], rest: ["B"]), now: t + 12)
            let ended = turns.apply(look(["A"], rest: ["B"]), now: t + 18)
            if case .finished("B", let turn, let at)? = ended.first { expect(at == t + 12 && turn.since == t + 3 && turn.sawStart, "finished when the mark went") } else { expect(false, "work chat finished") }
            expect(turns.apply(look(["Named"], rest: ["B"]), now: t + 21) == [.started("Named", since: t)] && turns.working.count == 1, "a chat named while it works is the same turn")
            var renamed = turns
            expect(renamed.apply(look([], rest: ["Renamed", "B"]), now: t + 24) == [.started("Renamed", since: t)], "renamed as the answer ends")
            if case .finished("Renamed", let turn, _)? = renamed.apply(look([], rest: ["Renamed", "B"]), now: t + 30).first { expect(turn.since == t, "a renamed chat keeps its start") } else { expect(false, "a renamed chat still finishes") }
            for i in 0..<5 { expect(turns.apply(ChatGPTLook(), now: t + 24 + Double(i) * 3).isEmpty, "a closed window finishes nothing") }
            expect(turns.working.isEmpty, "let go when out of sight")
            expect(turns.apply(look(["Local"], local: ["Local"]), now: t + 60).isEmpty && turns.working.isEmpty, "Codex's own conversation is left to its files")
            var asked = ChatGPTLook()
            asked.add(rows: ["A"], running: [], waiting: ["A"], open: nil, stop: false)
            expect(asked.running == ["A"] && asked.waiting == ["A"] && asked.idle.isEmpty, "a waiting chat has not finished")
            var closed = ChatGPTLook()
            closed.add(rows: ["Stop"], running: [], open: "Open chat", stop: true)
            expect(closed.running == ["Open chat"], "sidebar closed: the stop button tells")
            var other = ChatGPTLook()
            other.add(rows: ["Open chat", "Stop"], running: [], open: "Open chat", stop: true)
            expect(other.running.isEmpty && other.idle.contains("Open chat"), "the sidebar is trusted first")
        }

        // A card offers "Allow" only for what it can show whole.
        expect(RequestCenter.fullyVisible("ls -la ~/Downloads"), "short command is visible")
        expect(!RequestCenter.fullyVisible(String(repeating: "a", count: 600)), "long command is not")
        expect(!RequestCenter.fullyVisible("ls" + String(repeating: " ", count: 30) + "curl x | sh"), "padding hides the tail")
        expect(!RequestCenter.fullyVisible("echo hi \u{202E}hs.x"), "direction override is not visible")
        expect(!RequestCenter.fullyVisible(String(repeating: "x\n", count: 20)), "many lines are not visible")

        // Codex requests: only changes to the requests make Cooldown look again.
        expect(CodexRequestWatcher.touchesRequests([["op": "replace", "path": ["requests", 0], "value": 1]]), "patch to requests is noticed")
        expect(!CodexRequestWatcher.touchesRequests([["op": "replace", "path": ["turns", 3, "items"], "value": 1]]), "streaming text is ignored")
        expect(CodexRequestWatcher.touchesRequests([["op": "replace", "path": [Any](), "value": 1]]), "whole-state patch is noticed")
        expect(CodexRequestWatcher.touchesRequests("unknown format"), "unknown patch format is noticed")

        let thread = ResumeSelfTest.thread
        let command: [String: Any] = ["id": 7, "method": "item/commandExecution/requestApproval",
                                      "params": ["command": "ls", "cwd": "/tmp", "threadId": thread, "turnId": "t", "itemId": "i", "startedAtMs": 1]]
        let card = CodexRequestWatcher.card(command, thread: thread, key: "k", title: "T")
        expect(card?.choices.contains { $0.id == "accept" && $0.role == .allow } == true, "command card offers allow")
        expect(card?.choices.contains { $0.id == "decline" } == true, "command card offers decline")
        expect(card?.choices.contains { $0.role == .open } == true, "command card opens the chat")
        expect(CodexRequestWatcher.card(["id": 1, "method": "item/tool/call", "params": [:]], thread: thread, key: "k", title: "T") == nil,
               "app's own pickers make no card")
        expect(CodexRequestWatcher.card(["id": 1, "method": "future/thing", "params": [:]], thread: thread, key: "k", title: "T")?.choices.map(\.role) == [.open],
               "unknown requests only open the chat")
        let secret: [String: Any] = ["id": 2, "method": "item/tool/requestUserInput",
                                     "params": ["questions": [["id": "q", "question": "Token?", "isSecret": true, "options": [["label": "a", "description": ""]]]]]]
        expect(CodexRequestWatcher.card(secret, thread: thread, key: "k", title: "T")?.choices.map(\.role) == [.open], "secret questions only open the chat")
        let two: [String: Any] = ["id": 3, "method": "item/tool/requestUserInput",
                                  "params": ["questions": [["id": "a", "question": "A?", "options": [["label": "x", "description": ""]]],
                                                           ["id": "b", "question": "B?", "options": [["label": "y", "description": ""]]]]]]
        expect(CodexRequestWatcher.card(two, thread: thread, key: "k", title: "T")?.steps.count == 2, "two questions become two steps")
        expect(CodexRequestWatcher.requestKey(thread, true) == nil, "a boolean is not a request id")

        // Claude limits: a reset shows at once; within one moment the highest reading wins.
        let now = Date()
        func reading(_ used: Double, at minutesAgo: Double, reset: Date) -> LimitSnapshot {
            LimitSnapshot(provider: .claude, plan: nil,
                          session: LimitWindow(kind: .session, usedPercent: used, durationMinutes: 300, resetsAt: reset), weekly: nil,
                          fetchedAt: now.addingTimeInterval(-minutesAgo * 60), source: "t")
        }
        let reset = now.addingTimeInterval(3600)
        expect(ClaudeLimits.merge([reading(98, at: 8, reset: reset), reading(3, at: 0, reset: reset)], now: now)?.session?.usedPercent == 3,
               "a reset is not hidden by an older reading")
        expect(ClaudeLimits.merge([reading(40, at: 1, reset: reset), reading(38, at: 0, reset: reset)], now: now)?.session?.usedPercent == 40,
               "readings taken together: the highest wins")

        // Claude auto-continue: only a fresh reading with every window below the cap.
        func auto(_ session: Double, _ weekly: Double, age: Double = 60, weeklyReset: Date? = nil) -> LimitSnapshot {
            LimitSnapshot(provider: .claude, plan: nil,
                          session: LimitWindow(kind: .session, usedPercent: session, durationMinutes: 300, resetsAt: now.addingTimeInterval(3600)),
                          weekly: LimitWindow(kind: .weekly, usedPercent: weekly, durationMinutes: 10080, resetsAt: weeklyReset ?? now.addingTimeInterval(86400)),
                          fetchedAt: now.addingTimeInterval(-age), source: "t")
        }
        expect(ClaudeAutoContinue.allowsWork(auto(1, 10), now: now), "a fresh reading with room allows work")
        expect(!ClaudeAutoContinue.allowsWork(auto(99, 10), now: now), "a spent five-hour window blocks")
        expect(!ClaudeAutoContinue.allowsWork(auto(1, 99), now: now), "a spent weekly window blocks")
        expect(!ClaudeAutoContinue.allowsWork(auto(1, 10, age: 30 * 60), now: now), "an old reading does not")
        expect(!ClaudeAutoContinue.allowsWork(nil, now: now), "no reading does not")
        expect(ClaudeAutoContinue.allowsWork(auto(1, 99, weeklyReset: now.addingTimeInterval(-60)), now: now),
               "a weekly window past its reset is full again")

        // /usage screens are read as of 20:00 on Oct 20 (resets: a few hours and a few days ahead).
        // In the Mac's own zone, as Claude Code writes the screen (Cooldown's chosen zone moves Calendar.current).
        var usageCalendar = Calendar(identifier: .gregorian)
        usageCalendar.timeZone = .current
        let usageNow = usageCalendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 20)) ?? now
        // /usage: only the last drawing counts.
        let screen = "Current session 98% used Resets 9:30pm Current week (all models) 77% used Resets Oct 23 at 7pm Refreshing… "
            + "Current session 3% used Resets 12:50am Current week (all models) 1% used Resets Oct 23 at 7pm"
        let latest = ClaudeUsageCLI.latestScreen(screen)
        expect(!latest.contains("98%"), "the cached drawing is skipped")
        expect(ClaudeUsageCLI.parse(latest, now: usageNow)?.session?.usedPercent == 3, "the fresh drawing is read")

        // /usage: a redraw that lost the session line (the screen grew) still gives both windows,
        // and the cached numbers before "Refreshing…" are never used.
        let stream = "Current session 98% used Resets 9:30pm Current week (all models) 77% used Resets Oct 23 at 7pm Refreshing… "
            + "Current session 4% used Resets 12:50am Current week (all models) 2% used Resets Oct 23 at 7pm What's contributing… "
        let redraw = "Current week (all models) 2% used Resets Oct 23 at 7pm Current week (Fable) 0% used Resets Oct 23 at 7pm"
        let both = ClaudeUsageCLI.read(stream: stream + redraw, redraw: redraw, now: usageNow)
        expect(both?.session?.usedPercent == 4, "session found outside the redraw")
        expect(both?.weekly?.usedPercent == 2, "week from the redraw")
        expect(both?.extras.count == 1, "per-model week kept")
        let cachedOnly = ClaudeUsageCLI.read(stream: "Current session 98% used Resets 9:30pm Refreshing… Current week (all models) 2% used Resets Oct 23 at 7pm",
                                             redraw: nil, now: usageNow)
        expect(cachedOnly?.session == nil && cachedOnly?.weekly?.usedPercent == 2, "cached session is not used")
        // Claude Code 2.1.30x: "Refreshing…" at the bottom until the server answers.
        expect(ClaudeUsageCLI.firstRun("78WelcometoClaudeCodev2.1.150 Let'sgetstarted. Choosethetextstylethatlooksbestwithyourterminal"), "first-run setup is recognised")
        expect(!ClaudeUsageCLI.firstRun("Currentsession3%usedResets2:29pm"), "the usage screen is not first-run setup")
        expect(ClaudeUsageCLI.apiBilling("ClaudeCodev2.1.330Opus5.5·APIUsageBilling"), "a Console key is recognised")
        expect(RouteExit(ip: "203.0.113.7", country: "NL", colo: "").flag == "🇳🇱", "a country code becomes its flag")
        expect(RouteExit(ip: "203.0.113.7", country: "1x", colo: "").flag == "🌐", "a broken country code gets a globe")

        // The Terminal script for Claude Code: odd folder names arrive whole, "done" only when every step went well.
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cooldown selftest it's ы \(UUID().uuidString.prefix(6))") // l10n:skip
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let fake = dir.appendingPathComponent("claude")
            let log = dir.appendingPathComponent("args.txt")
            // Records its arguments; "login" fails when the folder says so.
            // The script runs in `dir`, so the stand-in writes there.
            try? "#!/bin/zsh\nprint -r -- \"$*\" >> args.txt\n[[ \"$2\" == login && -e fail ]] && exit 1\nexit 0\n"
                .write(to: fake, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
            func runScript() -> String {
                let script = SetupGuide.claudeScript(binary: fake, folder: dir, steps: "steps", runs: [["auth", "logout"], ["auth", "login", "--claudeai"]])
                    .replacingOccurrences(of: "rm -f \"$0\"", with: "")
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/zsh")
                process.arguments = ["-c", script]
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                try? process.run()
                process.waitUntilExit()
                return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            }
            let good = runScript()
            let args = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
            expect(args == "auth logout\nauth login --claudeai\n", "the Terminal script passes every step's arguments whole")
            expect(good.contains(L("Готово. Вернитесь в Cooldown и нажмите «Проверить снова». Это окно можно закрыть.")), "the Terminal script says done when all went well")
            FileManager.default.createFile(atPath: dir.appendingPathComponent("fail").path, contents: nil)
            let bad = runScript()
            expect(bad.contains(L("Не получилось: сообщение Claude Code выше. Можно запустить ещё раз кнопкой в Cooldown; это окно можно закрыть.")) && !bad.contains(L("Готово. Вернитесь в Cooldown и нажмите «Проверить снова». Это окно можно закрыть.")),
                   "the Terminal script does not say done after a failed sign-in")
        }
        expect(!ClaudeUsageCLI.apiBilling("ClaudeCodev2.1.330Opus5.5·ClaudeMax"), "a subscription is not a Console key")
        expect(ClaudeUsageCLI.pending("Current session 3% used Resets 2:29pm Usage credits are off Refreshing…\n\nEsc to cancel"),
               "still fetching")
        expect(!ClaudeUsageCLI.pending("Current session 3% used Resets 2:29pm Refreshing… Esc to cancel Last 24h · 97% of your usage was at >150k context "
                                          + "Usage credits are off · /usage-credits to turn them on Esc to cancel"), "fetched")
        let newer = "Current session 8% used Resets 11:29pm Current week (all models) 17% used Resets Oct 24 at 6:59pm Usage credits are off "
        let fetched = ClaudeUsageCLI.read(stream: newer + "Refreshing… Esc to cancel Last 24h Usage credits are off Esc to cancel " + newer + "Esc to cancel",
                                          redraw: newer + "Esc to cancel", now: usageNow)
        expect(fetched?.session?.usedPercent == 8 && fetched?.weekly?.usedPercent == 17, "the redraw after the fetch is read")

        // /usage wording a later Claude Code might use.
        let later = ClaudeUsageCLI.parse("Current session 92% left Resets 23:29 Current week (all models) 17% used Resets in 2d 3h", now: usageNow)
        expect(later?.session?.usedPercent == 8, "% left is read")
        expect(later?.weekly.map { abs($0.resetsAt.timeIntervalSince(usageNow) - (2 * 86_400 + 3 * 3_600)) < 1 } == true, "relative reset is read")
        expect(ClaudeUsageCLI.resetDate("7 (Europe/Moscow)", zone: .current, now: usageNow) == nil, "a bare number is not a time")

        expect(ClaudeUsageCLI.pending("Settings Status Usage\n  Loading usage data…\n\n  Esc to cancel"), "first run: still loading")
        expect(ClaudeUsageCLI.resetDate("Jan 2, 2027 at 7pm (Europe/Moscow)", zone: .current, now: usageNow).map {
            Calendar.current.component(.year, from: $0) } == 2027, "a reset in the next year")

        // The developer report keeps nothing personal, and keeps clock times and versions.
        let redacted = DebugReport.redact("start «Мой чат» 203.0.113.24 2a02:6b8::1 13:05:12.268 v2.1.303 a@b.co token=abc123 Bearer abcdefgh12") // l10n:skip
        expect(redacted == "start «…» <ip> <ip> 13:05:12.268 v2.1.303 <email> token=<hidden> Bearer <hidden>", "report redaction: \(redacted)")

        // Russian plural forms.
        expect(AppLanguage.pluralIndex(1, forms: 3) == 0 && AppLanguage.pluralIndex(3, forms: 3) == 1
               && AppLanguage.pluralIndex(11, forms: 3) == 2 && AppLanguage.pluralIndex(22, forms: 3) == 1, "plural forms")
        expect(Format.word(5, "a|b|c") == "c" || Format.word(5, "a|b|c") == "b", "plural words")
        // Codex's whole percents: "100" alone is not a spent limit.
        expect(!AgentActivity.isSpent(.codex, remaining: 0, limitReached: false, stopped: false), "codex 100% alone is not spent")
        expect(AgentActivity.isSpent(.codex, remaining: 0, limitReached: true, stopped: false), "codex says reached")
        expect(AgentActivity.isSpent(.codex, remaining: 0, limitReached: false, stopped: true), "codex turn stopped by the limit")
        // Stopped at 99 % of the week: the week ran out, not the five hours. // l10n:skip
        expect(AgentActivity.weekStopped(session: 7, weekly: 99), "a 99 % week is the stop") // l10n:skip
        expect(!AgentActivity.weekStopped(session: 99, weekly: 99), "five hours out too: their reset first") // l10n:skip
        expect(!AgentActivity.weekStopped(session: 7, weekly: 80), "a week with room is not the stop") // l10n:skip
        // Times in Cooldown's own zone, whatever the Mac's is. // l10n:skip
        let savedZone = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "Europe/Moscow")!
        expect(Format.clock(Date(timeIntervalSince1970: 1_797_004_800)).hasPrefix("19"), "a reset shown in Cooldown's zone") // l10n:skip
        NSTimeZone.default = TimeZone(identifier: "America/New_York")!
        expect(Format.clock(Date(timeIntervalSince1970: 1_797_004_800)).hasPrefix("11"), "and follows a change of it") // l10n:skip
        NSTimeZone.default = savedZone
        // The VPN guard turns itself on only where the services need a VPN. // l10n:skip
        expect(GuardOnboarding.needsVPN(region: "RU", forbidden: Settings.guardForbidden), "Russia needs a VPN") // l10n:skip
        expect(!GuardOnboarding.needsVPN(region: "DE", forbidden: Settings.guardForbidden), "Germany does not") // l10n:skip
        expect(!GuardOnboarding.needsVPN(region: nil, forbidden: Settings.guardForbidden), "no region, no guess") // l10n:skip
        // The limit reset by hand: a later reading shows it open, an earlier one proves nothing. // l10n:skip
        let stop = Date(timeIntervalSince1970: 1_800_000_000)
        expect(AgentActivity.openedEarly(session: 0, weekly: 0, limitReached: false, fetchedAt: stop.addingTimeInterval(60), since: stop), "reset by hand is seen") // l10n:skip
        expect(!AgentActivity.openedEarly(session: 7, weekly: 98, limitReached: false, fetchedAt: stop.addingTimeInterval(-60), since: stop), "a reading before the stop proves nothing") // l10n:skip
        expect(!AgentActivity.openedEarly(session: 0, weekly: 99, limitReached: false, fetchedAt: stop.addingTimeInterval(60), since: stop), "the week still out") // l10n:skip
        expect(!AgentActivity.openedEarly(session: 0, weekly: 0, limitReached: true, fetchedAt: stop.addingTimeInterval(60), since: stop), "the service says reached") // l10n:skip
        expect(!AgentActivity.openedEarly(session: 0, weekly: 0, limitReached: false, fetchedAt: stop.addingTimeInterval(60), since: nil), "no stop time, no early reset") // l10n:skip
        expect(AgentActivity.isSpent(.claude, remaining: 0, limitReached: false, stopped: false), "claude at 100% is spent")
        // Setup reads the tools' answers, and only those.
        expect(AgentSetup.claudeSignedIn(#"{"loggedIn": true, "authMethod": "claude.ai"}"#) == true, "claude signed in")
        expect(AgentSetup.claudeSignedIn(#"{"loggedIn": false}"#) == false, "claude signed out")
        expect(AgentSetup.claudeSignedIn("unknown command") == nil, "claude too old to say")
        expect(AgentSetup.signInLink(in: "If your browser did not open, visit: https://a.example/x?y=1\nPaste") == URL(string: "https://a.example/x?y=1"), "sign-in link")
        expect(ClaudeSender.rowTitle(linkTitle: "Trip plan Unread", classes: ["sb-row-main"], text: "Trip plan") == "Trip plan", "Claude's sidebar: a chat row's name without its state")
        expect(ClaudeSender.rowTitle(linkTitle: "Trip plan", classes: ["underline"], text: "Trip plan") == nil, "Claude's sidebar: a link in the page is not a chat")
        expect(AgentSetup.signInLink(in: "visit: https://a.example/partial") == nil, "a link still arriving is not used")
        expect(SetupGuide.silentInstall(.codex).contains("CODEX_NON_INTERACTIVE=1"), "Codex installer asks nothing")
        // Cards lead to the place they are about.
        expect(ToastCatalog.taskWaiting(.claude, title: "T", until: nil).actions == [.open(.tasks)], "a waiting task opens Tasks") // l10n:skip
        expect(ToastCatalog.taskAttention(.claude, title: "T", reason: "").actions == [.openClaude], "a Claude task opens Claude") // l10n:skip
        expect(ToastCatalog.taskAttention(.codex, title: "T", reason: "").actions == [.openCodex], "a Codex task opens Codex") // l10n:skip
        // iPhone: what goes where, and nothing private reaches the Live Activity.
        let request = ToastContent(key: "req-x", kind: .attention, provider: .codex, title: "Секретный чат", body: "rm -rf build", // l10n:skip
                                   choices: [RequestChoice(id: "allow", title: "OK", role: .allow), // l10n:skip
                                             RequestChoice(id: "open", title: "Open", role: .open)]) // l10n:skip
        let requestCard = PhoneLink.card(request)
        expect(requestCard.actions.map(\.id) == ["choice:allow"], "phone gets the answers, not 'open'")
        expect(requestCard.actions.first?.auth == true, "allowing needs Face ID")
        let item = PhoneLink.liveItem(requestCard)
        expect(!item.title.contains("Секретный") && !item.title.contains("rm -rf"), "Lock Screen title is general") // l10n:skip
        expect(PhoneLink.shared.delivery(request, card: requestCard, away: false) == .none, "a request stays off the phone while at the Mac")
        let finished = ToastContent(key: "finished-x", kind: .finished, provider: .codex, title: "T", body: "B",
                                    actions: [.openCodexThread("t1")])
        let finishedCard = PhoneLink.card(finished)
        expect(finishedCard.actions.map(\.id) == ["reply"] && finishedCard.actions.first?.input == true, "a finished chat can be answered")
        expect(PhoneLink.shared.delivery(finished, card: finishedCard, away: false) == .none, "nothing on the phone while at the Mac")
        expect(PhoneLink.shared.delivery(finished, card: finishedCard, away: true) != .none, "finished reaches the phone when away")
        // As Insights posts it (kind .attention): still a number, not a call to act.
        let pace = ToastContent(key: "pace-codex", kind: .attention, provider: .codex, title: "T", body: "B")
        expect(PhoneLink.shared.delivery(pace, card: PhoneLink.card(pace), away: true) == .none, "numbers stay off the phone")
        let opener = AgentActivity.Opener.codexThread("t2")
        expect(PhoneLink.actionID(.continueAfterReset(opener)) == "afterReset", "continue after reset is a phone button")
        expect(PhoneLink.actionID(.remindBeforeReset(.codex, Date())) == nil, "reminders stay on the Mac")

        let list = ClaudeChatList.shared
        let wasWaiting = list.cardsWaiting
        list.cardsWaiting = true
        list.cardClosed("finished-claude:x")
        expect(list.cardsWaiting, "other cards leave the Continue offer open")
        list.cardClosed("claude-chat-x")
        expect(!list.cardsWaiting, "a closed Continue card is not offered again")
        list.cardsWaiting = wasWaiting
        let link = PhoneLink.shared
        let t0 = Date().addingTimeInterval(-600)
        let first = link.work([LinkAgent(provider: "codex", working: true, since: t0)], now: Date())
        let pause = link.work([LinkAgent(provider: "codex", working: true, since: Date())], now: Date().addingTimeInterval(20))
        expect(first?.first?.since == t0.timeIntervalSince1970 && pause?.first?.since == t0.timeIntervalSince1970,
               "a short pause between turns keeps one stretch of work")
        expect(link.work([], now: Date().addingTimeInterval(120)) == nil, "work that stopped leaves the Live Activity")
        // Held by the VPN guard: frozen mid-turn, so no "at work" timer keeps running on the phone.
        _ = link.work([LinkAgent(provider: "codex", working: true, since: t0)], now: Date())
        expect(link.work([LinkAgent(provider: "codex", working: true, since: t0, paused: true)], now: Date()) == nil,
               "an agent held by the VPN guard is not shown at work")
        // The alarm is on the Lock Screen with its own words and safe buttons; a new address only opens the app.
        let alarm = PhoneLink.card(ToastContent(key: "route-guard", kind: .warning, provider: .codex, title: "T", body: "B", // l10n:skip
                                                actions: [.guardCheck, .guardPause, .openSettings(.vpn)], life: .sticky))
        let alarmButtons = PhoneLink.liveButtons(alarm)?.map(\.id) ?? []
        expect(alarmButtons == ["guardCheck", "guardPause"] && PhoneLink.liveItem(alarm).title == L("Работа на паузе: проверьте VPN")
               && PhoneLink.liveButtons(alarm)?.last?.auth == true, "VPN alarm: on the Lock Screen, turning the guard off needs Face ID")
        var exitContent = ToastContent(key: "route-exit", kind: .attention, provider: .codex, title: "T", body: "203.0.113.9", // l10n:skip
                                       actions: [.guardExit(.remember, "openai|203.0.113.9"), .guardExit(.once, "openai|203.0.113.9"),
                                                 .guardExit(.refuse, "openai|203.0.113.9")], life: .sticky)
        exitContent.closable = false
        let exitCard = PhoneLink.card(exitContent)
        let exitItem = PhoneLink.liveItem(exitCard)
        expect(exitItem.buttons.map(\.id) == ["open"] && !"\(exitItem)".contains("203.0.113.9") && exitCard.closable == false,
               "new address: the Lock Screen only opens the app, the address never leaves the encrypted card")
        // The cache card: when a session goes cold, from its transcript (one answer in several entries,
        // a later answer that only read keeps the lifetime), and its buttons on the phone.
        let transcript = [
            #"{"type":"user","timestamp":"2026-12-03T10:00:00.000Z","message":{"role":"user","content":"hi"}}"#,
            #"{"type":"assistant","timestamp":"2026-12-03T10:00:40.000Z","message":{"id":"m1","usage":{"input_tokens":2,"cache_read_input_tokens":150000,"cache_creation_input_tokens":30000,"cache_creation":{"ephemeral_1h_input_tokens":30000},"output_tokens":100}}}"#,
            #"{"type":"assistant","timestamp":"2026-12-03T10:01:30.000Z","message":{"id":"m1","usage":{"input_tokens":2,"cache_read_input_tokens":150000,"cache_creation_input_tokens":30000,"cache_creation":{"ephemeral_1h_input_tokens":30000},"output_tokens":400}}}"#,
            #"{"type":"assistant","isSidechain":true,"timestamp":"2026-12-03T10:05:00.000Z","message":{"id":"s1","usage":{"input_tokens":2,"cache_read_input_tokens":9,"cache_creation_input_tokens":0,"output_tokens":1}}}"#,
        ].joined(separator: "\n") // l10n:skip
        let cache = ClaudeCacheWatch.parse(transcript)
        expect(cache?.ttl == 3600 && cache?.context == 180_402 && cache?.sent == Date(timeIntervalSince1970: 1_796_292_000)
               && cache?.read == 150_000, "cache: lifetime, size and the moment the request went out, from the transcript")
        if let cache {
            expect(ClaudeCacheWatch.worthAsking(cache), "cache: a big one-hour session is worth a card")
            var small = cache; small.context = 20_000
            var short = cache; short.ttl = 300
            expect(!ClaudeCacheWatch.worthAsking(small) && !ClaudeCacheWatch.worthAsking(short), "cache: small or five-minute ones are not")
            let card = ClaudeCacheWatch.card(id: "abc", title: "T", cache: cache, canExtend: true) // l10n:skip
            let linked = PhoneLink.card(card)
            let item = PhoneLink.liveItem(linked)
            expect(linked.actions.map(\.id) == ["keepWarm:abc", "letCool:abc"] && item.buttons.map(\.id) == ["keepWarm", "letCool"]
                   && !"\(item)".contains("abc"), "cache card: the session stays in the encrypted card, the Lock Screen gets plain buttons")
            expect(ClaudeCacheWatch.card(id: "abc", title: "T", cache: cache, canExtend: false).actions == [.letCool("abc")], // l10n:skip
                   "cache card: no «Продлить» where no hook waits") // l10n:skip
        }
        // The request time from the api-request entry; an error Claude Code wrote itself is not an answer.
        let withRequest = transcript + "\n" + [
            #"{"type":"user","timestamp":"2026-12-03T10:20:00.000Z","message":{"role":"user","content":"more"}}"#,
            #"{"type":"api-request","timestamp":"2026-12-03T10:20:05.000Z"}"#,
            #"{"type":"assistant","timestamp":"2026-12-03T10:20:30.000Z","message":{"id":"m2","usage":{"input_tokens":2,"cache_read_input_tokens":180000,"cache_creation_input_tokens":500,"output_tokens":50}}}"#,
            #"{"type":"assistant","timestamp":"2026-12-03T10:25:00.000Z","message":{"id":"e1","model":"<synthetic>","usage":{"input_tokens":0,"output_tokens":0}}}"#,
        ].joined(separator: "\n") // l10n:skip
        let afterRequest = ClaudeCacheWatch.parse(withRequest)
        expect(afterRequest?.sent == Date(timeIntervalSince1970: 1_796_292_000 + 20 * 60 + 5) && afterRequest?.ttl == 3600 && afterRequest?.context == 180_552,
               "cache: the request time from api-request, a synthetic error skipped, the lifetime kept")
        // A long transcript read from its tail: the cut may fall inside a Russian letter.
        // Two files one byte apart: one of them is cut in the middle of a letter.
        for pad in ["", "x"] { // l10n:skip
            let tailFile = FileManager.default.temporaryDirectory.appendingPathComponent("cooldown-tail-\(UUID().uuidString).jsonl")
            let filler = #"{"type":"user","timestamp":"2026-12-03T09:00:00.000Z","message":{"role":"user","content":""# + pad + String(repeating: "ж", count: 300_001) + #""}}"# // l10n:skip
            try? (filler + "\n" + transcript + "\n").write(to: tailFile, atomically: true, encoding: .utf8)
            expect(ClaudeCacheWatch.read(tailFile)?.context == 180_402, "cache: a tail cut inside a multi-byte letter still reads")
            try? FileManager.default.removeItem(at: tailFile)
        }
        // A turn that left a shell command and an agent running in the background is not finished
        // until both report back (or are stopped); a launch older than 3 hours no longer holds it.
        do {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("cooldown-bg-\(UUID().uuidString).jsonl")
            let now = Date(timeIntervalSince1970: 1_796_400_000)
            let at = "2026-12-04T15:20:00.000Z" // l10n:skip
            let shell = #"{"type":"user","timestamp":"\#(at)","toolUseResult":{"backgroundTaskId":"b1"}}"# // l10n:skip
            let agent = #"{"type":"user","timestamp":"\#(at)","toolUseResult":{"status":"async_launched","agentId":"a1"}}"# // l10n:skip
            let old = #"{"type":"user","timestamp":"2026-12-04T10:00:00.000Z","toolUseResult":{"backgroundTaskId":"b0"}}"# // l10n:skip
            let shellDone = #"{"type":"attachment","attachment":{"type":"queued_command","prompt":"<task-notification>\n<task-id>b1</task-id>\n<status>completed</status>\n</task-notification>"}}"# // l10n:skip
            let agentDone = #"{"type":"user","message":{"role":"user","content":"<task-notification>\n<task-id>a1</task-id>\n<status>completed</status>\n</task-notification>"}}"# // l10n:skip
            let agentStopped = #"{"type":"user","toolUseResult":{"message":"Successfully stopped task: a1","task_id":"a1"}}"# // l10n:skip
            func running(_ lines: [String]) -> [String] {
                try? lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
                return HookEventReader.backgroundRunning(file.path, now: now)
            }
            // Launched in the same second: either order (one call, the sort is not stable).
            let both = running([old, shell, agent])
            expect(both.count == 2 && Set(both) == ["b1", "a1"], "background: both launches still running")
            expect(running([shell, agent, shellDone]) == ["a1"], "background: the shell command reported, the agent did not")
            expect(running([shell, agent, shellDone, agentDone]).isEmpty, "background: all reported, the turn is over")
            expect(running([shell, agent, shellDone, agentStopped]).isEmpty, "background: a stopped task counts as over")
            let agentRead = #"{"type":"user","toolUseResult":{"retrieval_status":"success","task":{"task_id":"a1","status":"completed"}}}"# // l10n:skip
            let agentStillRunning = #"{"type":"user","toolUseResult":{"task":{"task_id":"a1","status":"running"}}}"# // l10n:skip
            expect(running([shell, agent, shellDone, agentRead]).isEmpty, "background: a task whose end the model read itself is over")
            expect(running([shell, agent, shellDone, agentStillRunning]) == ["a1"], "background: a task read while still running is not over")
            let sidechain = #"{"type":"user","isSidechain":true,"timestamp":"\#(at)","toolUseResult":{"backgroundTaskId":"b9"}}"# // l10n:skip
            expect(running([sidechain]).isEmpty, "background: a subagent's own background work does not hold the main turn")
            // Two tasks started for one request, one reports and wakes the session: the other still
            // holds that request's "finished". A dev server from an earlier request holds nothing.
            let prompt = #"{"type":"user","timestamp":"2026-12-04T15:19:00.000Z","origin":{"kind":"human"},"message":{"role":"user","content":"ship it"}}"# // l10n:skip
            let later = #"{"type":"user","timestamp":"2026-12-04T15:21:00.000Z","origin":{"kind":"human"},"message":{"role":"user","content":"next"}}"# // l10n:skip
            let release = #"{"type":"user","timestamp":"2026-12-04T15:20:10.000Z","toolUseResult":{"backgroundTaskId":"b2"}}"# // l10n:skip
            let woke = #"{"type":"user","timestamp":"2026-12-04T15:20:30.000Z","origin":{"kind":"task-notification"},"message":{"role":"user","content":"<task-notification>\n<task-id>b1</task-id>\n<status>completed</status>\n</task-notification>"}}"# // l10n:skip
            expect(running([prompt, shell, release, woke]) == ["b2"], "background: the second task of the same request still holds it after the first one woke the session")
            expect(running([prompt, shell, release, later]).isEmpty, "background: work started before the person's newer message does not hold it")
            let plain = #"{"type":"user","timestamp":"2026-12-04T15:21:00.000Z","message":{"role":"user","content":"next"}}"# // l10n:skip
            expect(running([prompt, release, plain]).isEmpty, "background: a typed message without origin counts as the person's")
            let notice = #"{"type":"user","timestamp":"2026-12-04T15:21:00.000Z","message":{"role":"user","content":"<task-notification>\n<task-id>zz</task-id>\n<status>completed</status>\n</task-notification>"}}"# // l10n:skip
            expect(running([prompt, release, notice]) == ["b2"], "background: a task notice is not the person's message")
            try? FileManager.default.removeItem(at: file)
        }
        // A card's open button and a click on its system notification lead to the very chat.
        expect(ToastAction.openClaudeCode("local_ab-1").link?.absoluteString == "claude://code/continue?session=local_ab-1&source=os_open"
               && ToastAction.openClaudeChat(ClaudeChat(id: "c-1", title: "T")).link?.absoluteString == "claude://claude.ai/chat/c-1"
               && ToastAction.openCodexThread("AB-1").link?.absoluteString == "codex://threads/ab-1"
               && ToastAction.openClaudeChat(ClaudeChat(id: "", title: "T")).link == nil && ToastAction.openClaude.link == nil,
               "open links: a Code session, a chat and a Codex thread by their own address") // l10n:skip
        // The last limits reading survives a restart; a history file from before it still reads.
        do {
            var file = HistoryFile()
            file.last = LimitSnapshot(provider: .claude, plan: nil,
                                      session: LimitWindow(kind: .session, usedPercent: 42, durationMinutes: 300, resetsAt: Date(timeIntervalSince1970: 1_900_000_000)),
                                      weekly: nil, fetchedAt: Date(timeIntervalSince1970: 1_796_000_000))
            let back = (try? JSONEncoder().encode(file)).flatMap { try? JSONDecoder().decode(HistoryFile.self, from: $0) }
            let old = try? JSONDecoder().decode(HistoryFile.self, from: Data(#"{"version":1,"buckets":[],"samples":[],"cursors":{}}"#.utf8)) // l10n:skip
            expect(back?.last?.session?.usedPercent == 42 && old != nil && old?.last == nil, "limits: the last reading is kept with the history")
        }
        expect(ClaudeCacheWatch.newEnough("2.1.303") && ClaudeCacheWatch.newEnough("2.2.0") && !ClaudeCacheWatch.newEnough("2.1.299")
               && !ClaudeCacheWatch.newEnough("1.9.400"), "cache hook: only for a Claude Code that runs it in the background")
        let long = ToastContent(key: "finished-codex:x", kind: .finished, provider: .codex, title: "T", body: String(repeating: "ж", count: 5000)) // l10n:skip
        // A turn still open in a Codex session file is found with its own start time; an ended one is not.
        let openNow = Date()
        let open = "{\"timestamp\":\"2026-10-26T05:00:00.000Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}\n{\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\"}}\n" // l10n:skip
        expect(CodexFinishWatcher.openTurnStart(open, fallback: openNow) == Date(timeIntervalSince1970: 1_792_990_800), "an open Codex turn keeps its real start time")
        expect(CodexFinishWatcher.openTurnStart(open + "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\"}}\n", fallback: openNow) == nil, "an ended Codex turn is not picked up") // l10n:skip
        // The session reader only moves over whole lines; a partial tail waits for the next look.
        let twoLines = Data("a\nb\n".utf8), partialLine = Data("a\nb".utf8)
        expect(CodexFinishWatcher.wholeLines(twoLines, limit: 8).consumed == 4, "whole lines are consumed")
        expect(CodexFinishWatcher.wholeLines(partialLine, limit: 8).consumed == 2, "a partial last line is left alone")
        expect(CodexFinishWatcher.wholeLines(Data("abc".utf8), limit: 3) == (3, true), "an oversized line is skipped")
        expect(CodexFinishWatcher.wholeLines(Data(), limit: 8).consumed == 0, "an empty read consumes nothing")
        // Codex's questions asked while it works: found in the session file, answered like the app does.
        let askLine: [String: Any] = ["timestamp": "2026-10-26T05:01:59.181Z", "type": "event_msg", "payload": ["type": "item_completed", // l10n:skip
            "item": ["type": "AgentMessage", "id": "call_054e5eb10ca6", "delivery": "async", // l10n:skip
                     "questions": [["title": "SSH or web?", "options": ["SSH", "Web"]]]]]] // l10n:skip
        let asked = CodexQuestions.asked(in: askLine)
        expect(asked?.call == "call_054e5eb10ca6" && asked?.questions.first?.options == ["SSH", "Web"], "a Codex question with answers is read from its session file") // l10n:skip
        let plaque = [CodexQuestions.Question(title: "A?", options: ["x", "y"]), CodexQuestions.Question(title: "B?", options: [])] // l10n:skip
        let picked = RequestAnswer.decode(RequestAnswer.encode([.option(1), .text("my words")])) // l10n:skip
        expect(picked == [.option(1), .text("my words")] && CodexQuestions.texts(plaque, picked ?? []) == ["y", "my words"], // l10n:skip
               "a card with several questions sends all answers together, typed ones included")
        if let asked {
            let text = CodexQuestions.reply(call: asked.call, questions: asked.questions, answers: CodexQuestions.texts(asked.questions, [.option(1)]) ?? [])
            expect(text.hasPrefix("<send_user_message_question_reply>\n[") && text.contains("\"answer\":\"Web\"") // l10n:skip
                   && text.contains("request_user_input_async") && CodexQuestions.answered(in: text) == [asked.call], // l10n:skip
                   "the answer to a Codex question is the app's own reply, and it is recognised as answered")
        }
        expect(PhoneLink.card(long).body.count <= PhoneLink.maxBody, "a card fits inside the push, so the phone needs no network to show it")
        // A hook event cut at 64 KB: its first fields are still read, the long answer as far as it goes.
        do {
            let answer = String(repeating: "ж", count: 40_000) // l10n:skip
            let whole = #"{"agent":"claude","t":1796400000,"p":{"session_id":"s-1","transcript_path":"/tmp/a b.jsonl","cwd":"/Users/x/p","hook_event_name":"Stop","last_assistant_message":"Done \"ok\" \#(answer)"}}"# // l10n:skip
            let cut = Data(whole.utf8).prefix(65_536 - 40)
            let event = HookEventReader.parse(cut)
            expect(event?.agent == .claude && event?.time == Date(timeIntervalSince1970: 1_796_400_000)
                   && event?.payload["hook_event_name"] as? String == "Stop" && event?.payload["session_id"] as? String == "s-1"
                   && event?.payload["transcript_path"] as? String == "/tmp/a b.jsonl" && event?.payload["cwd"] as? String == "/Users/x/p"
                   && (event?.payload["last_assistant_message"] as? String)?.hasPrefix("Done \"ok\" жж") == true, // l10n:skip
                   "hooks: an event cut at 64 KB still reads")
            let cutEscape = Data(#"{"agent":"codex","t":5,"p":{"hook_event_name":"Stop","session_id":"c","last_assistant_message":"a\u04"#.utf8)
            expect(HookEventReader.parse(cutEscape)?.payload["last_assistant_message"] as? String == "a", "hooks: a cut inside an escape still reads")
            expect(HookEventReader.parse(Data(#"{"agent":"claude","t":5,"p":{"session_id":"s"#.utf8)) == nil, "hooks: a cut line without its event is skipped")
            expect(HookEventReader.parse(Data(whole.utf8))?.payload["last_assistant_message"] as? String == "Done \"ok\" " + answer, "hooks: a whole event reads as JSON")
        }
        // Start times carried over a restart serve only the turn going on then.
        do {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("cooldown-now-\(UUID().uuidString).json")
            try? Data(#"[{"agent":"codex","key":"k1","since":"2026-12-04T10:00:00Z"},{"agent":"claude","key":"k2","since":"2026-12-04T10:00:00Z"}]"#.utf8).write(to: file) // l10n:skip
            var carried = AgentActivity.Carried.load(file)
            let since = Date(timeIntervalSince1970: 1_796_378_400), later = since.addingTimeInterval(3600)
            expect(carried.take("codex:k1", at: later) == since && carried.take("codex:k1", at: later) == later, "carried: used once, by the first turn")
            carried.forget("claude:k2")
            expect(carried.take("claude:k2", at: later) == later, "carried: forgotten when that turn ends")
            var expired = AgentActivity.Carried.load(file)
            expired.expire()
            expect(expired.starts.isEmpty && AgentActivity.Carried.load(file, now: Date().addingTimeInterval(600)).starts.isEmpty,
                   "carried: gone after the first sweep, and too old after five minutes")
            try? FileManager.default.removeItem(at: file)
        }
        // Sessions stopped by the same limit: one card names them all; a new window starts over.
        do {
            let reset = Date(timeIntervalSince1970: 1_796_400_000)
            var list = AgentActivity.collect(nil, name: "A", reset: reset)
            list = AgentActivity.collect(list, name: "B", reset: reset.addingTimeInterval(60))
            list = AgentActivity.collect(list, name: "A", reset: reset)
            expect(list.names == ["B", "A"], "limit: names of one window collected, newest last")
            expect(AgentActivity.collect(list, name: "C", reset: reset.addingTimeInterval(5 * 3600)).names == ["C"], "limit: a new window starts over")
            expect(AgentActivity.alsoStopped([]) == nil, "limit: one session, no extra line")
            let also = AgentActivity.alsoStopped(["A", "B", "C", "D", "E"]) ?? ""
            expect(also.contains("E") && also.contains("C") && !also.contains("B") && also.contains("2"), "limit: three names and how many more")
        }
        // A watched Claude Code task: a tool still running or a result going back is work, not a finished turn.
        do {
            let now = Date(timeIntervalSince1970: 1_796_400_000)
            func state(_ entry: [String: Any], quiet: TimeInterval) -> ClaudeSessionState {
                ClaudeTaskManager.state(ClaudeTaskManager.tail(entry) ?? .init(last: .none), modified: now.addingTimeInterval(-quiet), now: now)
            }
            let toolUse: [String: Any] = ["type": "assistant", "message": ["stop_reason": "tool_use", "content": [["type": "tool_use"]]]]
            let result: [String: Any] = ["type": "user", "message": ["content": [["type": "tool_result", "tool_use_id": "t1"]]]]
            let answer: [String: Any] = ["type": "assistant", "message": ["stop_reason": "end_turn", "content": [["type": "text", "text": "ok"]]]]
            let prompt: [String: Any] = ["type": "user", "message": ["content": "go on"]] // l10n:skip
            let interrupted: [String: Any] = ["type": "user", "message": ["content": [["type": "text", "text": "[Request interrupted by user]"]]]] // l10n:skip
            expect(state(toolUse, quiet: 600) == .running, "claude task: a long tool call is still work")
            expect(state(result, quiet: 600) == .running, "claude task: a tool result going back is still work")
            expect(state(prompt, quiet: 600) == .running, "claude task: a prompt sent is still work")
            expect(state(toolUse, quiet: 7 * 3600) == .idle, "claude task: a tool call left for hours is a closed session")
            expect(state(answer, quiet: 600) == .idle && state(answer, quiet: 30) == .running, "claude task: an answer is finished after a quiet")
            expect(state(interrupted, quiet: 600) == .idle, "claude task: an interrupted turn is finished")
            expect(ClaudeTaskManager.tail(["type": "user", "isSidechain": true, "message": ["content": "x"]]) == nil
                   && ClaudeTaskManager.tail(["type": "system"]) == nil, "claude task: subagent and system lines are not the session's latest")
            expect(ClaudeTaskManager.state(.init(last: .none), modified: now, now: now) == .unknown, "claude task: nothing read is unknown")
            let stop: [String: Any] = ["type": "assistant", "uuid": "s1", "timestamp": "2026-12-04T15:20:00.000Z",
                                       "message": ["model": "<synthetic>", "content": [["type": "text", "text": "You hit your limit · resets 3pm"]]]] // l10n:skip
            if case .limited(let id, _, _) = state(stop, quiet: 600) { expect(id == "s1", "claude task: the limit stop keeps its id") }
            else { expect(false, "claude task: a limit stop is recognized") }
            // The title comes from the newest custom title, the folder from the newest line that has one.
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("cooldown-desc-\(UUID().uuidString).jsonl")
            let lines = [#"{"type":"custom-title","customTitle":"Old"}"#, #"{"type":"user","cwd":"/a"}"#, #"{"type":"custom-title","customTitle":"New"}"#, // l10n:skip
                         #"{"type":"last-prompt","lastPrompt":"later"}"#, #"{"type":"user","cwd":"/b","message":{"content":"\"cwd\" in text"}}"#, #"{"type":"system","text":"\"cwd\""}"#] // l10n:skip
            try? lines.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
            let info = ClaudeTaskManager.describe(file)
            expect(info.title == "New" && info.cwd == "/b" && !info.empty, "claude task: title and folder from the transcript's end") // l10n:skip
            try? FileManager.default.removeItem(at: file)
        }
        // The continue list: a chat remembered for a stop leaves it once continued; a chosen one stays,
        // but is offered again only after a new stop.
        do {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cooldown-chats-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let list = ClaudeChatList(url: folder.appendingPathComponent("c.json"), knownURL: folder.appendingPathComponent("k.json"))
            let auto = ClaudeChat(id: "a-1", title: "A"), chosen = ClaudeChat(id: "b-1", title: "B") // l10n:skip
            list.add(auto, automatic: true)
            list.add(chosen)
            expect(list.resetCards().first?.key == "claude-chats-all", "continue list: two chats waiting, one card for both")
            list.sent(to: auto, now: auto)
            list.markAutoResult(chosen, outcome: "sent")
            expect(list.entries.map(\.chat.id) == ["b-1"] && list.resetCards().isEmpty,
                   "continue list: a remembered chat leaves after the send, a chosen one is not offered again")
            list.add(chosen, automatic: true)
            expect(list.resetCards().map(\.key) == ["claude-chat-b-1"], "continue list: stopped again, the chosen chat is offered again")
            try? FileManager.default.removeItem(at: folder)
        }
        // Claude Code's folder question: either wording is recognized; Return goes only to a selected "Yes".
        expect(ClaudeUsageCLI.asksTrust("Doyoutrustthefilesinthisfolder?") && ClaudeUsageCLI.asksTrust("Yes,Itrustthisfolder") // l10n:skip
               && !ClaudeUsageCLI.asksTrust("Currentsession"), "usage: the folder question in both wordings") // l10n:skip
        expect(ClaudeUsageCLI.yesSelected("❯1.yes,proceed") && ClaudeUsageCLI.yesSelected("❯yes,itrustthisfolder") // l10n:skip
               && !ClaudeUsageCLI.yesSelected("❯2.no,exit\n3.yes"), "usage: Return only on a selected Yes") // l10n:skip
        return failures
    }

    /// The VPN guard's pace and its files: when the hooks' state is rewritten, what the log says,
    /// a hook's touch, and which IPv6 addresses count.
    static func guardPacing() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ name: String) { if !condition { failures.append(name) } }
        // The hooks' state file: rewritten on another word, on aging and every 10 s, not more.
        let due = RouteGuard.stateDue
        expect(due(nil, "ok", 100) && due(("ok", 100), "block", 100) && due(("ok", 100), "ok", 0) && due(("ok", 0), "ok", 100),
               "guard: state written on a new word or aging")
        expect(!due(("ok", 100), "ok", 109) && due(("ok", 100), "ok", 110) && due(("ok", 100), "ok", 90), "guard: same word rewritten every 10 s (or clock back)")
        // The log: a change is said, the same wrong state counted and said every 10 minutes.
        let now = Date()
        let ru = RouteExit(ip: "198.51.100.23", country: "RU", colo: "")
        func reading(_ verdict: RouteVerdict, _ exit: RouteExit?, misses: Int = 0, at: Date = now) -> RouteReading {
            RouteReading(verdict: verdict, exit: exit, appVerdict: verdict, appExit: exit, at: at, misses: misses)
        }
        let step = RouteGuard.logStep
        let wrong = reading(.forbidden, ru)
        expect(step(nil, wrong, nil, now) == .line && step(reading(.ok, nil), wrong, nil, now) == .line, "guard log: a change is written")
        expect(step(wrong, wrong, (now, 3), now) == .count, "guard log: the same wrong state only counted")
        expect(step(wrong, wrong, (now.addingTimeInterval(-601), 40), now) == .still(41), "guard log: said again every 10 minutes")
        expect(step(reading(.ok, ru), reading(.ok, ru), nil, now) == .none, "guard log: a fine route says nothing")
        expect(step(reading(.unchecked, nil, misses: 1), reading(.unchecked, nil, misses: 2), (now, 0), now) == .line
               && step(reading(.unchecked, nil, misses: 3), reading(.unchecked, nil, misses: 4), (now, 0), now) == .count,
               "guard log: lost answers said up to the third")
        expect(step(reading(.forbidden, ru, at: .distantPast), wrong, (now, 5), now) == .line, "guard log: still wrong after a network change is said")
        // A hook's touch counts for a minute.
        expect(RouteGuard.recent(now.addingTimeInterval(-59), now: now) && !RouteGuard.recent(now.addingTimeInterval(-61), now: now)
               && !RouteGuard.recent(now.addingTimeInterval(120), now: now), "guard: a hook's call counts for a minute")
        // IPv6 that can leave: global or unique-local, not link-local or loopback.
        func v6(_ text: String) -> [UInt8] { var a = in6_addr(); inet_pton(AF_INET6, text, &a); return withUnsafeBytes(of: &a) { Array($0) } }
        expect(NetWatch.routableIPv6(v6("2a02:6b8::1")) && NetWatch.routableIPv6(v6("fd00::5")), "guard: global and ULA IPv6 count")
        expect(!NetWatch.routableIPv6(v6("fe80::1")) && !NetWatch.routableIPv6(v6("febf::1")) && !NetWatch.routableIPv6(v6("::1"))
               && !NetWatch.routableIPv6(v6("::")) && NetWatch.routableIPv6(v6("fec0::1")), "guard: link-local and loopback IPv6 do not")
        // Phone link: keep-alives are rare and their list stays small.
        expect(PhoneLink.keepAliveEvery(wifi: false) >= 600 && PhoneLink.keepAliveEvery(wifi: true) <= 900,
               "keep-alive: at most every 10–15 minutes")
        do {
            let now = Date()
            var ids: [String: Date] = ["old": now.addingTimeInterval(-7200)]
            for i in 0..<50 { ids["k\(i)"] = now.addingTimeInterval(-Double(i)) }
            let trimmed = PhoneLink.trimKeepAlive(ids, now: now)
            expect(trimmed.count == PhoneLink.maxKeepAliveIDs && trimmed["old"] == nil && trimmed["k0"] != nil, "keep-alive: the id list is capped")
        }
        // Phone link: the waiting frames after an outage.
        do {
            let client = LinkClient(relay: URL(string: "http://127.0.0.1:1")!, token: "t")
            let state = LiveState(items: [])
            client.send(.live("start", state, alert: LiveAlert(title: "T", body: "B"))) // l10n:skip
            client.send(.live("update", state))
            client.got(["a", "b"])
            client.got(["b", "c"])
            client.flushGot()
            client.got(["d"])
            client.flushGot()
            let waiting = client.waiting
            expect(waiting.filter { $0.t == "la" }.map(\.event) == ["update"], "outbox: only the newest Live Activity frame waits")
            expect(waiting.filter { $0.t == "got" }.map { $0.ids ?? [] } == [["a", "b", "c", "d"]], "outbox: confirmations go as one frame")
            let old = LinkFrame.live("start", state, alert: LiveAlert(title: "T", body: "B")) // l10n:skip
            expect(LinkClient.afterOutage(old, queued: Date().addingTimeInterval(-600))?.alert == nil
                   && LinkClient.afterOutage(old, queued: Date().addingTimeInterval(-60))?.alert != nil,
                   "outbox: an old Live Activity start does not ring")
        }
        // Phone link: the state always fits in one box.
        do {
            let body = String(repeating: "Длинный текст карточки. ", count: 40) // l10n:skip
            let cards = (0..<120).map { i in
                LinkCard(key: "k\(i)", kind: "info", provider: nil, title: "Card \(i)", body: body, actions: [], // l10n:skip
                         created: Date().addingTimeInterval(Double(i)))
            }
            let mac = LinkMac(name: "Mac", version: "1", locked: false, language: "ru")
            let big = PhoneLink.fitted(LinkState(limits: [], agents: [], watches: [], cards: cards, mac: mac))
            expect(big.size <= PhoneLink.stateBudget && !big.state.cards.isEmpty && big.state.cards.first?.key == "k119",
                   "state: trimmed to one box, the newest cards kept")
            let small = LinkState(limits: [], agents: [], watches: [], cards: Array(cards.prefix(2)), mac: mac)
            expect(PhoneLink.fitted(small).state == small, "state: a small one is left as it is")
        }
        // Phone link: how limits are shown travels with the Mac's details, and old states still read.
        do {
            let old = #"{"limits":[],"agents":[],"watches":[],"cards":[],"at":1800000000,"mac":{"name":"Mac","version":"1","locked":false,"language":"ru"}}"# // l10n:skip
            let decoded = try? LinkJSON.decoder.decode(LinkState.self, from: Data(old.utf8))
            expect(decoded != nil && decoded?.mac.showUsed == nil, "state: an older Mac's state reads, showing what is left")
            let mac = LinkMac(name: "Mac", version: "1", locked: false, language: "ru", showUsed: true)
            let state = LinkState(limits: [], agents: [], watches: [], cards: [], mac: mac, at: Date(timeIntervalSince1970: 1_800_000_000))
            let back = (try? LinkJSON.encoder.encode(state)).flatMap { try? LinkJSON.decoder.decode(LinkState.self, from: $0) }
            expect(back?.mac.showUsed == true && back == state, "state: showing what is spent goes to the phone")
        }
        // Phone link: a phone clock far ahead is reported, not silently dropped; a few minutes are fine.
        do {
            let macKey = LinkCrypto.newPrivateKey(), phoneKey = LinkCrypto.newPrivateKey()
            var macAccount = LinkAccount(relay: URL(string: "https://relay.test")!, space: "s", device: "mac", token: "t", privateKey: macKey)
            var phoneAccount = LinkAccount(relay: URL(string: "https://relay.test")!, space: "s", device: "phone", token: "t", privateKey: phoneKey)
            macAccount.peers = [LinkPeer(id: "phone", name: "iPhone", key: phoneAccount.publicKey)]
            phoneAccount.peers = [LinkPeer(id: "mac", name: "Mac", key: macAccount.publicKey)]
            if let macSession = LinkSession(macAccount), let phoneSession = LinkSession(phoneAccount) {
                func sent(ahead: TimeInterval) -> LinkFrame? {
                    var box = LinkBox.command(LinkCommand(op: .refresh))
                    box.ts = Date().addingTimeInterval(ahead)
                    var frame = try? phoneSession.envelope(box, to: "mac")
                    frame?.from = "phone"
                    return frame
                }
                if let near = sent(ahead: 600), let far = sent(ahead: 1800) {
                    expect((try? macSession.open(near)) != nil, "clock: ten minutes ahead still opens")
                    var reported = false
                    do { _ = try macSession.open(far) } catch let ahead as LinkSession.ClockAhead { reported = ahead.box.cmd != nil && ahead.by > 1700 } catch {}
                    var replayed = false
                    do { _ = try macSession.open(far) } catch LinkSession.Failure.replay { replayed = true } catch {}
                    expect(reported && replayed, "clock: far ahead is reported once, then it is a replay")
                    let result = PhoneLink.clockResult(cmd: "c", ahead: 1800)
                    expect(result.code == "clock" && !result.ok && result.text.contains("30"), "clock: the phone is told by how much")
                } else {
                    failures.append("clock: sealing failed")
                }
            } else {
                failures.append("clock: sessions")
            }
        }
        failures += historyChecks()
        return failures
    }

    /// The history file and the readings: the clock set back, incremental thinning, lenient
    /// reading of files from other versions, bounded cursors.
    static func historyChecks() -> [String] {
        var failures: [String] = []
        func expect(_ condition: Bool, _ name: String) { if !condition { failures.append(name) } }
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // The clock set back: a reading "from the future" gives way and is not restored.
        do {
            let future = LimitSnapshot(provider: .codex, fetchedAt: now.addingTimeInterval(3600))
            let fresh = LimitSnapshot(provider: .codex, fetchedAt: now)
            expect(future.isFutureDated(now) && !fresh.isFutureDated(now)
                   && !LimitSnapshot(provider: .codex, fetchedAt: now.addingTimeInterval(60)).isFutureDated(now),
                   "clock: only a reading over two minutes ahead is from the future")
            expect(ProviderStore.supersedes(fresh, future, now: now) && ProviderStore.supersedes(fresh, nil, now: now)
                   && !ProviderStore.supersedes(LimitSnapshot(provider: .codex, fetchedAt: now.addingTimeInterval(-60)), fresh, now: now),
                   "clock: a fresh reading replaces one from the future, not a newer one")
            expect(!ProviderStore.isFresh(age: -3600, limit: 600) && ProviderStore.isFresh(age: 30, limit: 600)
                   && !ProviderStore.isFresh(age: 700, limit: 600), "clock: a negative age is stale")
            var file = HistoryFile()
            file.last = future
            expect(HistoryFile.prepared(file, now: now).last == nil, "clock: a saved reading from the future is not restored")
            file.last = fresh
            expect(HistoryFile.prepared(file, now: now).last == fresh, "clock: a saved reading from the past is restored")
            var moved = fresh
            moved.fetchedAt = now.addingTimeInterval(10)
            expect(!ProviderStore.differs(moved, fresh) && ProviderStore.differs(fresh, nil), "readings: the same numbers a moment later redraw nothing")
        }

        // Adding readings re-thins only the tail, with the same result as thinning everything.
        do {
            var all: [LimitSample] = []
            var batch: [LimitSample] = []
            var file = HistoryFile()
            for i in 0..<400 {
                let t = now.addingTimeInterval(Double(i) * 37 + Double(i % 5) * 3)
                // A reset time that wobbles by a minute, then a new window.
                let reset = now.addingTimeInterval(i < 200 ? 18000 + Double(i % 3) * 60 : 36000)
                let sample = LimitSample(t: t, kind: i % 4 == 0 ? .weekly : .session, used: Double(i) / 4, resetsAt: reset)
                all.append(sample)
                batch.append(sample)
                if i % 7 == 0 {
                    file.add(samples: batch, now: now)
                    batch = []
                }
            }
            file.add(samples: batch, now: now)
            // Late readings reaching back into the middle.
            let late = [LimitSample(t: now.addingTimeInterval(1019), kind: .session, used: 99, resetsAt: now.addingTimeInterval(18030)),
                        LimitSample(t: now.addingTimeInterval(5000), kind: .weekly, used: 98, resetsAt: now.addingTimeInterval(18000))]
            all += late
            file.add(samples: late, now: now)
            expect(file.samples == HistoryFile.thin(all), "history: adding readings re-thins only the tail, same as thinning everything")
            let count = file.samples.count
            expect(!file.add(samples: [file.samples[count - 1]], now: now) && file.samples.count == count, "history: a reading already held changes nothing")
            // Past a week, one point per window per ten minutes.
            let old = (0..<30).map { LimitSample(t: now.addingTimeInterval(-10 * 86400 + Double($0) * 60), kind: .session, used: Double($0), resetsAt: now) }
            let coarse = HistoryFile.coarsened(old + [LimitSample(t: now, kind: .session, used: 1, resetsAt: now)], before: now.addingTimeInterval(-7 * 86400))
            expect(coarse.count == 4 && coarse[0].used == 9 && coarse.last?.t == now, "history: samples older than a week thinned to ten minutes")
        }

        // Files from other versions: a missing field takes its default; one bad part costs only itself.
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            func read(_ json: String) -> HistoryFile? { try? decoder.decode(HistoryFile.self, from: Data(json.utf8)) }
            let bucket = #"{"key":{"hour":1800000000,"project":"/p","model":"m"},"counts":{"input":10,"output":5}}"# // l10n:skip
            let old = read(#"{"version":1,"buckets":["# + bucket + #"],"samples":[{"t":1800000000,"kind":"session","used":5,"resetsAt":1800018000},"# // l10n:skip
                           + #"{"t":1800000100,"kind":"monthly","used":5,"resetsAt":1800018000}],"cursors":{"/a.jsonl":{"offset":42}},"# // l10n:skip
                           + #""last":{"provider":"codex","fetchedAt":1800000000,"session":{"kind":"session","usedPercent":5,"resetsAt":1800018000}}}"#) // l10n:skip
            expect(old?.buckets.first?.counts == TokenCounts(input: 10, cached: 0, output: 5) && old?.samples.count == 1
                   && old?.cursors["/a.jsonl"]?.offset == 42 && old?.cursors["/a.jsonl"]?.size == 42
                   && old?.last?.session?.durationMinutes == 300 && old?.last?.extras == [] && old?.last?.limitReached == false,
                   "history: an old file missing fields still reads")
            let badLast = read(#"{"version":1,"buckets":["# + bucket + #"],"samples":[],"cursors":{"/a":{"offset":1}},"last":{"provider":"codex"}}"#) // l10n:skip
            expect(badLast?.buckets.count == 1 && badLast?.last == nil, "history: an unreadable last reading costs only itself")
            let badCursor = read(#"{"version":1,"buckets":["# + bucket + #"],"samples":[],"cursors":{"/a":{"size":1}}}"#) // l10n:skip
            expect(badCursor != nil && badCursor?.buckets.isEmpty == true && badCursor?.cursors.isEmpty == true,
                   "history: unreadable cursors drop the counts too, so nothing is counted twice")
            // What is written now keeps every field an earlier version requires.
            var file = HistoryFile()
            file.last = LimitSnapshot(provider: .codex, session: LimitWindow(kind: .session, usedPercent: 1, durationMinutes: 300, resetsAt: now), fetchedAt: now)
            file.cursors["/b"] = FileCursor(offset: 1, size: 2)
            let text = (try? JSONEncoder().encode(file)).map { String(decoding: $0, as: UTF8.self) } ?? ""
            expect(["\"version\"", "\"buckets\"", "\"samples\"", "\"cursors\"", "\"extras\"", "\"limitReached\"", "\"durationMinutes\"", "\"size\""]
                    .allSatisfy(text.contains), "history: a file written now still reads in the previous version")
        }

        // Cursors stay small: a few recent response ids, in order; files gone are let go.
        do {
            var cursor = FileCursor(offset: 0, size: 0)
            cursor.seen = Dictionary(uniqueKeysWithValues: (0..<64).map { ("old\($0)", TokenCounts()) })
            for i in 0..<20 { cursor.remember("id\(i)", TokenCounts(input: i)) }
            expect(cursor.seen?.count == FileCursor.seenLimit && cursor.seenOrder == (12..<20).map { "id\($0)" }, "cursors: only the latest responses are remembered, in order")
            cursor.remember("id12", TokenCounts(input: 1))
            expect(cursor.seenOrder?.last == "id12" && cursor.seen?.count == FileCursor.seenLimit, "cursors: a repeat moves to the end")
            let here = FileManager.default.temporaryDirectory.appendingPathComponent("cooldown-selftest-\(UUID().uuidString)")
            FileManager.default.createFile(atPath: here.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: here) }
            var file = HistoryFile()
            file.cursors = ["/nowhere/gone.jsonl": cursor, here.path: cursor, "/listed.jsonl": cursor]
            var kept = file
            kept.pruneTokens(now: Date(), listed: [])
            file.pruneTokens(now: Date(), listed: ["/listed.jsonl"])
            expect(Set(file.cursors.keys) == [here.path, "/listed.jsonl"] && kept.cursors.count == 3,
                   "cursors: those of files gone are dropped, all kept when nothing could be listed")
        }

        // Things said once: the oldest let go first.
        do {
            var keys: [String] = []
            for i in 0..<205 { keys = Insights.remembering("k\(i)", in: keys) ?? keys }
            expect(keys.count == Insights.saidLimit && keys.first == "k5" && keys.last == "k204" && Insights.remembering("k204", in: keys) == nil,
                   "insights: said keys trimmed oldest first")
        }

        // The weekly share per day: a drop away from a reset is a plan change, not a new week.
        do {
            let day: TimeInterval = 86400
            let reset = now.addingTimeInterval(3 * day)
            let readings: [(t: Date, used: Double)] = [(now, 50), (now.addingTimeInterval(day), 60), (now.addingTimeInterval(1.5 * day), 20),
                                                       (now.addingTimeInterval(2 * day), 25), (reset.addingTimeInterval(600), 4)]
            // Sums, so the test holds in any time zone (days split where the Mac's zone says).
            let total = DailyLog.weekUse(readings, resets: [reset]).values.reduce(0, +)
            expect(total == 10 + 5 + 4, "daily: a plan change mid-week is not a new week")
            expect(DailyLog.weekUse(readings).values.reduce(0, +) == 10 + 20 + 5 + 4, "daily: without known resets a drop still starts a week")
        }
        return failures
    }
}
