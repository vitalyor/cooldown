import AppKit

/// Cooldown's hooks in Codex and Claude Code. Both agents run a command at moments of a turn
/// (a prompt sent, a turn finished, a permission asked); Cooldown's command only appends one line
/// to a file and exits, in milliseconds, in the background where the agent allows it. Nothing it
/// prints changes what the agent does. Cooldown reads that file and learns at once what file
/// watching would notice only later, or not at all (Claude Code sessions, permission prompts).
///
/// Installed next to other tools' hooks (Coucou and the like), never in their place: entries are
/// appended as their own groups, and removing Cooldown's leaves the others as they were.
enum AgentHooks {
    enum Agent: String, CaseIterable { case claude, codex }

    enum Status: Equatable {
        case off
        case on
        /// Codex runs a new hook only after the person reviews and trusts it.
        case needsTrust(Int)
    }

    static var directory: URL { Settings.appSupport.appendingPathComponent("hooks", isDirectory: true) }
    static var script: URL { directory.appendingPathComponent("cooldown-hook") }
    static var events: URL { Settings.appSupport.appendingPathComponent("hook-events.jsonl") }
    static let marker = "cooldown-hook"

    /// The whole hook: one line built in memory, appended in one write. Input is capped at 64 KB
    /// (a long final answer is cut; the reader then takes the fields that come first from the
    /// cut line, see `HookEventReader.parse`). The rest is drained, so the agent never writes
    /// into a closed pipe.
    private static let scriptText = """
    #!/bin/sh
    # Cooldown hook: notes the event for Cooldown and exits. Prints nothing, never blocks the agent.
    umask 077
    out="$HOME/Library/Application Support/Cooldown/hook-events.jsonl"
    [ -d "$HOME/Library/Application Support/Cooldown" ] || exit 0
    # A Cooldown that was closed for a long time must not let this file grow without limit.
    size=$(stat -f%z "$out" 2>/dev/null || echo 0)
    if [ "$size" -gt 8388608 ]; then
      mv -f "$out" "$out.1" 2>/dev/null || :
    fi
    body=$(head -c 65536 | tr -d '\\n\\r')
    # (A background job's stdin would be /dev/null in sh: it is handed over on fd 3.)
    exec 3<&0; cat <&3 >/dev/null 2>&1 & exec 3<&-
    [ -n "$body" ] || exit 0
    printf '{"agent":"%s","t":%s,"p":%s}\\n' "$1" "$(date +%s)" "$body" >> "$out" 2>/dev/null
    exit 0
    """

    static var askScript: URL { directory.appendingPathComponent("cooldown-hook-ask") }
    static var asks: URL { Settings.appSupport.appendingPathComponent("asks", isDirectory: true) }

    /// The permission hook of Claude Code and Codex (`$1` = codex). At the terminal (or with Cooldown not running) it returns
    /// at once and the agent asks as usual; while you are away, Cooldown shows the request as
    /// a card and this waits (up to an hour) for the answer pressed there.
    private static let askText = """
    #!/bin/sh
    # Cooldown: the agent's permission request as a card while you are away from it.
    # Prints the answer pressed on the card; prints nothing (the agent asks as usual) otherwise.
    umask 077
    dir="$HOME/Library/Application Support/Cooldown/asks"
    pgrep -xq Cooldown || exit 0
    mkdir -p "$dir" 2>/dev/null || exit 0
    chmod 700 "$dir" 2>/dev/null || exit 0
    # Random and unguessable: another process cannot answer by guessing the file name.
    id="$$-$(uuidgen 2>/dev/null | tr -d '-')"
    [ -n "$id" ] || exit 0
    [ "$1" = codex ] && id="$id-codex"
    head -c 1048576 > "$dir/$id.tmp" 2>/dev/null || exit 0
    mv "$dir/$id.tmp" "$dir/$id.req" || exit 0
    i=0
    while [ $i -lt 14000 ]; do
      if [ -f "$dir/$id.res" ]; then cat "$dir/$id.res"; rm -f "$dir/$id.res" "$dir/$id.req" "$dir/$id.ack"; exit 0; fi
      if [ $i -eq 30 ] && [ ! -f "$dir/$id.ack" ]; then rm -f "$dir/$id.req"; exit 0; fi
      # Cooldown quit while Claude waits: release the agent now instead of keeping it for an hour.
      if [ $((i % 40)) -eq 0 ] && ! pgrep -xq Cooldown; then rm -f "$dir/$id.req" "$dir/$id.ack"; exit 0; fi
      if [ $i -lt 40 ]; then sleep 0.05; else sleep 0.25; fi
      i=$((i+1))
    done
    rm -f "$dir/$id.req" "$dir/$id.ack"
    exit 0
    """

    static func writeScript() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.createDirectory(at: asks, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: asks.path)
        for (url, text) in [(script, scriptText), (askScript, askText)] {
            let current = try? String(contentsOf: url, encoding: .utf8)
            if current != text { try text.write(to: url, atomically: true, encoding: .utf8) }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
    }

    /// Hooks installed by an earlier version, missing a newer event (Claude's permission cards).
    /// Only events added to the plan since the last install: an entry the person removed on
    /// purpose is not put back on every launch.
    static func needsUpdate(_ agent: Agent) -> Bool {
        guard status(agent) != .off, agent == .claude,
              let root = try? read(agent), let hooks = root["hooks"] as? [String: Any] else { return false }
        let installed = Set(Settings.strings("hookEvents-\(agent)") ?? [])
        return plan(agent).contains { item in
            !installed.contains(item.event) && !((hooks[item.event] as? [[String: Any]]) ?? []).contains(where: isOurs)
        }
    }

    // MARK: Codex's permission answers

    /// Codex's permission requests as cards with answers: a hook of its own beside the one that
    /// only reports, which keeps its place and so Codex's trust. Until the person trusts the new
    /// one in Codex, it does not run and nothing changes.
    private static let askMarker = "cooldown-hook-ask"

    private static func installCodexAsk() throws {
        let handler: [String: Any] = ["type": "command", "command": "/bin/sh \"\(askScript.path)\" codex", "timeout": 3600,
                                      "statusMessage": "Cooldown: показывает запрос карточкой, если вы не в Codex"] // l10n:skip
        try installOwn(.codex, plan: [("PermissionRequest", handler)]) {
            // Or the do-nothing entry left in its place when the hooks were turned off.
            let command = $0["command"] as? String ?? ""
            return command.contains(askMarker) || command.contains(offMarker)
        }
        Settings.set(true, forKey: "codexAskHook")
    }

    /// Once for hooks installed by an earlier version; removed by the person, it is not put back.
    static func addCodexAsk() throws {
        guard status(.codex) != .off, !Settings.codexAskHook else { return }
        try writeScript()
        try installCodexAsk()
    }

    // MARK: Where each agent keeps hooks

    private static var claudeFile: URL { ClaudePaths.settings }
    private static var codexFile: URL { CodexPaths.home.appendingPathComponent("hooks.json") }

    private static func file(_ agent: Agent) -> URL { agent == .claude ? claudeFile : codexFile }

    /// Events and how each is run. Async where the agent allows it, so the agent never waits;
    /// Codex's permission hook stays in the foreground (a background one there is not run) and
    /// prints nothing, which leaves the decision to the person as usual.
    private static func plan(_ agent: Agent) -> [(event: String, handler: [String: Any])] {
        let quoted = "\"\(script.path)\""
        switch agent {
        case .claude:
            let handler: [String: Any] = ["type": "command", "command": "\(quoted) claude", "async": true, "timeout": 5]
            let ask: [String: Any] = ["type": "command", "command": "\"\(askScript.path)\"", "timeout": 3600]
            return ["UserPromptSubmit", "Stop", "StopFailure", "Notification", "SessionEnd"].map { ($0, handler) }
                + [("PermissionRequest", ask)]
        case .codex:
            let command = "/bin/sh \(quoted) codex"
            // Codex has no name field for a hook; `statusMessage` is the only words it can show,
            // so it says plainly what each one is for.
            func hook(_ message: String, async: Bool, timeout: Int) -> [String: Any] {
                var handler: [String: Any] = ["type": "command", "command": command, "timeout": timeout,
                                              "statusMessage": "Cooldown: \(message)"]
                if async { handler["async"] = true }
                return handler
            }
            return [
                ("UserPromptSubmit", hook("отмечает, что Codex начал работу", async: true, timeout: 5)), // l10n:skip
                ("Stop", hook("сообщает, что Codex закончил", async: true, timeout: 5)), // l10n:skip
                ("PermissionRequest", hook("сообщает, что Codex ждёт вашего решения", async: false, timeout: 5)), // l10n:skip
                ("Interrupt", hook("отмечает, что работа прервана", async: false, timeout: 2)), // l10n:skip
                ("SessionEnd", hook("отмечает конец сессии", async: false, timeout: 2)), // l10n:skip
            ]
        }
    }

    // MARK: Status

    static func status(_ agent: Agent) -> Status { status(agent, mark: marker) }

    private static func status(_ agent: Agent, mark: String) -> Status {
        guard let root = try? read(agent), let hooks = root["hooks"] as? [String: Any] else { return .off }
        var ours: [(event: String, group: Int, handler: Int)] = []
        for (event, value) in hooks {
            guard let groups = value as? [[String: Any]] else { continue }
            for (index, group) in groups.enumerated() {
                for (handler, value) in ((group["hooks"] as? [[String: Any]]) ?? []).enumerated()
                where (value["command"] as? String).map({ $0.contains(mark) && !$0.contains(offMarker) }) == true {
                    ours.append((event, index, handler))
                }
            }
        }
        guard !ours.isEmpty else { return .off }
        guard agent == .codex else { return .on }
        // Codex records trust per hook as "<file>:<event_in_snake_case>:<group>:<handler>".
        let config = (try? String(contentsOf: CodexPaths.home.appendingPathComponent("config.toml"), encoding: .utf8)) ?? ""
        let untrusted = ours.filter { item in
            !config.contains("\"\(codexFile.path):\(snake(item.event)):\(item.group):\(item.handler)\"")
        }
        return untrusted.isEmpty ? .on : .needsTrust(untrusted.count)
    }

    /// Cooldown's hooks (the signals and the VPN guard) that Codex does not run yet: it waits for
    /// the person to trust them.
    static var codexUntrusted: Int {
        [status(.codex), guardStatus(.codex)].reduce(0) { sum, status in
            if case .needsTrust(let count) = status { return sum + count }
            return sum
        }
    }

    private static func snake(_ event: String) -> String {
        var result = ""
        for (index, character) in event.enumerated() {
            if character.isUppercase && index > 0 { result.append("_") }
            result.append(Character(character.lowercased()))
        }
        return result
    }

    private static func isOurs(_ group: [String: Any]) -> Bool {
        let handlers = group["hooks"] as? [[String: Any]] ?? []
        return handlers.contains(where: isOurHandler)
    }

    private static func isOurHandler(_ handler: [String: Any]) -> Bool {
        (handler["command"] as? String)?.contains(marker) == true
    }

    static func updatedGroup(_ group: [String: Any], handler: [String: Any]?) -> [String: Any]? {
        guard isOurs(group) else { return group }
        var updated = group
        let handlers = ((group["hooks"] as? [[String: Any]]) ?? []).compactMap { isOurHandler($0) ? handler : $0 }
        guard !handlers.isEmpty else { return nil }
        updated["hooks"] = handlers
        return updated
    }

    /// Another tool that also answers permission requests (Coucou/NotchBuddy is common). Both
    /// handlers will run; Cooldown shows its card, the other may answer first. The person needs to
    /// know before it looks like Cooldown's answer was ignored.
    static func foreignPermissionHook(_ agent: Agent) -> String? { foreignPermissionHooks(agent).first }

    /// Another tool is there to answer now. The hooks of an app that was quit or deleted stay in the
    /// settings and answer nothing: stepping aside for them would leave the person without buttons.
    static func foreignPermissionAnswers(_ agent: Agent) -> Bool {
        let commands = foreignPermissionHooks(agent)
        guard !commands.isEmpty else { return false }
        let running = Set(NSWorkspace.shared.runningApplications.flatMap { app in
            [app.localizedName, app.bundleURL?.deletingPathExtension().lastPathComponent,
             app.bundleIdentifier?.split(separator: ".").last.map(String.init)].compactMap { $0?.lowercased() }
        })
        return foreignAnswers(commands, running: running)
    }

    /// A plain script belongs to no app we could look for: taken as one that answers.
    static func foreignAnswers(_ commands: [String], running: Set<String>) -> Bool {
        commands.contains { command in ownerApp(command).map { running.contains($0.lowercased()) } ?? true }
    }

    /// The app a hook's command belongs to: ".../Application Support/NotchBuddy/nb-hook" → NotchBuddy,
    /// ".../Foo.app/..." → Foo; nil for a plain script.
    static func ownerApp(_ command: String) -> String? {
        let parts = command.split(separator: "/").map(String.init)
        if let app = parts.first(where: { $0.hasSuffix(".app") }) { return String(app.dropLast(4)) }
        if let index = parts.firstIndex(of: "Application Support"), index + 1 < parts.count - 1 { return parts[index + 1] }
        return nil
    }

    private static func foreignPermissionHooks(_ agent: Agent) -> [String] {
        guard let root = try? read(agent), let hooks = root["hooks"] as? [String: Any],
              let groups = hooks["PermissionRequest"] as? [[String: Any]] else { return [] }
        return foreignPermissionHooks(in: groups)
    }

    static func foreignPermissionHooks(in groups: [[String: Any]]) -> [String] {
        groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
            .filter { !isOurHandler($0) }
            .compactMap { $0["command"] as? String }
            .filter { !$0.isEmpty }
    }

    // MARK: Install / remove

    static func install(_ agent: Agent) throws {
        try writeScript()
        var root = try read(agent)
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        for item in plan(agent) {
            var groups = hooks[item.event] as? [[String: Any]] ?? []
            // Already there: brought up to date in place (same position), otherwise left alone.
            if let index = groups.firstIndex(where: isOurs) {
                if let updated = updatedGroup(groups[index], handler: item.handler) { groups[index] = updated }
                hooks[item.event] = groups
                continue
            }
            // Appended last: the groups already there keep their positions (and Codex's trust).
            groups.append(["hooks": [item.handler]])
            hooks[item.event] = groups
        }
        root["hooks"] = hooks
        try write(agent, root)
        Settings.set(plan(agent).map(\.event), forKey: "hookEvents-\(agent)")
        if agent == .codex { try installCodexAsk() }
    }

    /// What stays in place of Cooldown's handler in Codex when other tools' groups follow it:
    /// Codex trusts a hook by its position, so removing ours would cost theirs their trust.
    static let offMarker = "cooldown-hook-off"
    private static let offHandler: [String: Any] = ["type": "command", "command": "true # \(offMarker)"]

    static func uninstall(_ agent: Agent) throws {
        var root = try read(agent)
        guard var hooks = root["hooks"] as? [String: Any] else { return }
        for (event, value) in hooks {
            guard let existing = value as? [[String: Any]] else { continue }
            let othersFollow = agent == .codex && (existing.lastIndex(where: isOurs).map { $0 < existing.count - 1 } ?? false)
            let groups = existing.compactMap { updatedGroup($0, handler: othersFollow ? offHandler : nil) }
            if groups.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = groups }
        }
        root["hooks"] = hooks
        try write(agent, root)
    }

    // MARK: VPN guard hooks

    /// The guard's own hooks, kept apart from the ones above: another marker, their own groups,
    /// installed and removed only with the guard. They are the one thing here that may stop the
    /// agent: a prompt is held, or work stops between steps, while the route is wrong.
    static let guardMarker = "cooldown-guard"
    static var guardScript: URL { directory.appendingPathComponent("cooldown-guard") }

    /// `$1`: anthropic or openai; `$2`: prompt (before a prompt goes out) or step (before the
    /// next model request inside a turn). Cooldown's fresh reading first; with none (Cooldown
    /// closed, or more than 30 s old) the hook checks the route itself.
    private static let guardText = """
    #!/bin/sh
    # Cooldown VPN guard: lets the agent's request out only while its route is right.
    # The agent's JSON on stdin is not needed; it is drained in the background, so a large one
    # never meets a closed pipe.
    if [ ! -t 0 ]; then exec 3<&0; cat <&3 >/dev/null 2>&1 & exec 3<&-; fi
    dir="$HOME/Library/Application Support/Cooldown/guard"
    service="$1"; when="$2"
    # Letting it through: Antigravity wants a JSON answer even then.
    pass() { [ "$when" = invocation ] && printf '{}\n'; exit 0; }
    [ -f "$dir/on" ] || pass
    # An agent of this service at work: Cooldown checks its route more often. A builtin (no
    # fork), and not `:`: a failed redirection on a special builtin would end the script.
    true 2>/dev/null > "$dir/used-$service"
    # Claude Code (Node) follows only HTTPS_PROXY, and not a SOCKS one; Codex follows ALL_PROXY
    # too. A proxy the agent ignores is ignored here as well.
    case "$service" in
      anthropic) proxy="$HTTPS_PROXY$https_proxy"; case "$proxy" in socks*|SOCKS*) proxy="";; esac;;
      *) proxy="$HTTPS_PROXY$https_proxy$ALL_PROXY$all_proxy";;
    esac
    [ -z "$proxy" ] && export NO_PROXY='*' no_proxy='*' 
    cache="$dir/self-$service"
    # Cooldown asks Google less often (it takes frequent requests for a robot): its answer lasts longer.
    fresh=30; [ "$service" = google ] && fresh=75
    # The verdict now; lets the request through (ends the script) when the guard is off, paused
    # or gone. Run again while a step waits, so a pause or "allow" from Cooldown counts at once.
    judge() {
    [ -f "$dir/on" ] || pass
    # Turned off for this agent in Cooldown.
    [ -f "$dir/skip-$service" ] && pass
    # Cooldown's path, the end of a pause, Cooldown's process: one read of the file, no forks.
    app=""; until=""; pid=""
    { IFS= read -r app; read -r until; read -r pid; } 2>/dev/null < "$dir/on"
    # Cooldown moved to the Trash or deleted: the guard is gone, nothing is held.
    if [ -n "$app" ] && [ ! -d "$app" ]; then pass; fi
    now=$(date +%s)
    # Paused (in Cooldown, on a card or from the phone): until the time on the second line, even
    # if Cooldown is closed meanwhile.
    case "$until" in ''|*[!0-9]*) ;; *) [ "$now" -lt "$until" ] && pass;; esac
    state=""; at=0
    [ -f "$dir/$service" ] && read -r state at < "$dir/$service"
    case "$at" in ''|*[!0-9]*) at=0;; esac
    # Cooldown gone without a word (a crash): its last answer no longer counts.
    case "$pid" in ''|*[!0-9]*) ;; *) kill -0 "$pid" 2>/dev/null || { state=""; at=0; };; esac
    # A fresh answer from Cooldown counts; "unchecked" (a network just changed) is checked here,
    # and so is everything when this terminal names a proxy the agent itself takes: its route is
    # not Cooldown's.
    cached=""; cached_at=0
    [ -z "$proxy" ] && [ -f "$cache" ] && read -r cached cached_at < "$cache"
    case "$cached_at" in ''|*[!0-9]*) cached_at=0;; esac
    # Cooldown says the network just changed (or never checked it): an own answer from before
    # does not count.
    if [ "$state" = unchecked ] || { [ -n "$state" ] && [ "$at" = 0 ]; }; then cached=""; fi
    # Not from the future either: a clock set back must not make an old answer look new.
    if [ -z "$proxy" ] && [ -n "$state" ] && [ "$state" != unchecked ] && [ $((now - at)) -ge 0 ] && [ $((now - at)) -le $fresh ]; then
      verdict="$state"
    elif [ -n "$cached" ] && [ $((now - cached_at)) -ge 0 ] && [ $((now - cached_at)) -le 15 ]; then
      # This hook's own check from a moment ago: not repeated on every step.
      verdict="$cached"
    else
      case "$service" in anthropic) hosts="api.anthropic.com claude.ai";; openai) hosts="chatgpt.com api.openai.com";; google) hosts="cloudcode-pa.googleapis.com";; *) pass;; esac
      # Each address the agent talks to, IPv4 and IPv6 apart (per-site VPN rules may let one of
      # them out directly; a VPN that carries one family lets the other out), all at once.
      verdict=unchecked; unknown=""
      tmp=$(mktemp -d "${TMPDIR:-/tmp}/cooldown-guard.XXXXXX" 2>/dev/null)
      if [ -n "$tmp" ]; then
        n=0; jobs=""
        for host in $hosts; do
          for family in -4 -6; do
            n=$((n + 1))
            if [ "$service" = google ]; then
              # Google's own view (YouTube's service data names the country), along Antigravity's route.
              curl -q -s "$family" -m 3 --connect-timeout 2 --proto =https --connect-to "www.youtube.com:443:$host:443" \\
                "https://www.youtube.com/sw.js_data" 2>/dev/null \\
                | sed -n 's/.*"yt\\.sw\\.adr",null,\\[\\[\\["[^"]*","\\([A-Za-z][A-Za-z]\\)",null,"\\([0-9a-fA-F.:]*\\)".*/loc=\\1\\
    ip=\\2/p' > "$tmp/$n" &
            else
              curl -q -s "$family" -m 3 --connect-timeout 2 --proto =https "https://$host/cdn-cgi/trace" > "$tmp/$n" 2>/dev/null &
            fi
            jobs="$jobs $!"
          done
        done
        wait $jobs
        for answer in "$tmp"/*; do
          loc=$(sed -n 's/^loc=//p' "$answer" | tr '[:lower:]' '[:upper:]')
          ip=$(sed -n 's/^ip=//p' "$answer")
          [ -n "$loc" ] || continue
          if grep -qw "$loc" "$dir/forbidden" 2>/dev/null; then verdict=block; break; fi
          if [ -n "$ip" ] && grep -qxF "$ip" "$dir/refused" 2>/dev/null; then verdict=block; break; fi
          [ -n "$ip" ] && ! grep -qxF "$ip" "$dir/known" 2>/dev/null && unknown=1
          verdict=ok
        done
        # New addresses hold work (when the person asked for that): any answer from an address not
        # allowed yet, as Cooldown itself judges (an IPv6 or the second host may go another way).
        if [ "$verdict" = ok ] && [ -e "$dir/known" ] && [ -n "$unknown" ]; then verdict=new; fi
        rm -rf "$tmp"
      fi
      # Only a passing answer is kept: a slow round or a VPN that just came back must not hold the
      # next messages for 15 s when Cooldown is not there to say otherwise.
      [ -z "$proxy" ] && [ "$verdict" = ok ] && printf '%s %s' "$verdict" "$now" > "$cache" 2>/dev/null
    fi
    }
    judge
    [ "$verdict" = ok ] && pass
    if [ "$when" = step ]; then
      # In the middle of a turn the work waits instead of ending: a VPN reconnecting or a network
      # change takes Cooldown 10-20 s to confirm, and a turn stopped here is not picked up again.
      # Up to 5 minutes (the hook's own timeout is a little longer), then it stops with the reason.
      end=$((now + 300))
      while [ "$(date +%s)" -lt "$end" ]; do
        sleep 3
        judge
        [ "$verdict" = ok ] && pass
      done
    fi
    msg=$(cat "$dir/msg-$service-$verdict" 2>/dev/null)
    [ -n "$msg" ] || msg="Cooldown: the route is not confirmed, the request was held."
    if [ "$when" = step ]; then
      printf '{"continue":false,"stopReason":"%s"}\n' "$msg"
      exit 0
    fi
    if [ "$when" = invocation ]; then
      # Antigravity: the model is not called; the person sees why.
      printf '{"injectSteps":[{"errorMessage":{"userMessage":"%s"}}],"terminationBehavior":"terminate"}\n' "$msg"
      exit 0
    fi
    printf '%s\n' "$msg" >&2
    exit 2
    """

    static func writeGuardScript() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        if (try? String(contentsOf: guardScript, encoding: .utf8)) != guardText {
            try guardText.write(to: guardScript, atomically: true, encoding: .utf8)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: guardScript.path)
    }

    /// If Cooldown is removed, the command finds no script and lets everything through, so an
    /// agent is never left blocked by a guard that no longer exists.
    static func guardCommand(_ service: String, _ when: String) -> String {
        "/bin/sh -c 'f=\"$HOME/Library/Application Support/Cooldown/hooks/\(guardMarker)\"; [ -x \"$f\" ] || { [ \"\(when)\" = invocation ] && printf \"{}\\\\n\"; exit 0; }; exec \"$f\" \(service) \(when)'"
    }

    private static func guardPlan(_ agent: Agent) -> [(event: String, handler: [String: Any])] {
        switch agent {
        case .claude:
            // "block" on failure: a hook that crashed or ran out of time does not let the prompt out.
            // A step waits up to 5 minutes for the route (see the script), so its timeout is longer.
            func handler(_ when: String) -> [String: Any] {
                ["type": "command", "command": guardCommand("anthropic", when), "timeout": when == "step" ? 330 : 8, "onFailure": "block"]
            }
            return [("UserPromptSubmit", handler("prompt")), ("PostToolBatch", handler("step"))]
        case .codex:
            return [("UserPromptSubmit", ["type": "command", "command": guardCommand("openai", "prompt"), "timeout": 8,
                                          "statusMessage": "Cooldown: проверяет, что Codex выходит в сеть через VPN"])] // l10n:skip
        }
    }

    static func guardStatus(_ agent: Agent) -> Status { status(agent, mark: guardMarker) }

    /// The installed guard handlers are the ones this version writes (a newer Cooldown may change a
    /// timeout). Claude Code only: Codex would ask the person to trust a changed hook again.
    static func guardCurrent(_ agent: Agent) -> Bool {
        guard let hooks = (try? read(agent))?["hooks"] as? [String: Any] else { return false }
        return guardPlan(agent).allSatisfy { item in
            ((hooks[item.event] as? [[String: Any]]) ?? []).contains { group in
                ((group["hooks"] as? [[String: Any]]) ?? []).contains { NSDictionary(dictionary: $0).isEqual(to: item.handler) }
            }
        }
    }

    private static func isGuard(_ handler: [String: Any]) -> Bool {
        (handler["command"] as? String)?.contains(guardMarker) == true
    }

    static func installGuard(_ agent: Agent) throws {
        try writeGuardScript()
        try installOwn(agent, plan: guardPlan(agent), mine: isGuard)
    }

    /// Hooks of one of Cooldown's own features (the guard, keeping a cache warm), told apart by
    /// their marker: brought up to date in place, or appended after everything already there.
    private static func installOwn(_ agent: Agent, plan: [(event: String, handler: [String: Any])],
                                   mine isGuard: ([String: Any]) -> Bool) throws {
        var root = try read(agent)
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        for item in plan {
            var groups = hooks[item.event] as? [[String: Any]] ?? []
            if let index = groups.firstIndex(where: { (($0["hooks"] as? [[String: Any]]) ?? []).contains(where: isGuard) }) {
                var group = groups[index]
                group["hooks"] = ((group["hooks"] as? [[String: Any]]) ?? []).map { isGuard($0) ? item.handler : $0 }
                groups[index] = group
            } else {
                // Last, after everything already there: other hooks keep their places (and Codex's trust).
                groups.append(["hooks": [item.handler]])
            }
            hooks[item.event] = groups
        }
        root["hooks"] = hooks
        try write(agent, root)
    }

    static func uninstallGuard(_ agent: Agent) throws { try uninstallOwn(agent, mine: isGuard) }

    private static func uninstallOwn(_ agent: Agent, mine isGuard: ([String: Any]) -> Bool) throws {
        var root = try read(agent)
        guard var hooks = root["hooks"] as? [String: Any] else { return }
        var changed = false
        for (event, value) in hooks {
            guard let existing = value as? [[String: Any]] else { continue }
            // Codex trusts a hook by its position. A guard group with others after it stays where it
            // is (it does nothing once the guard is off), so theirs keep their places and their trust.
            if agent == .codex, let index = existing.lastIndex(where: { (($0["hooks"] as? [[String: Any]]) ?? []).contains(where: isGuard) }),
               index < existing.count - 1 {
                continue
            }
            let groups = existing.compactMap { group -> [String: Any]? in
                let handlers = (group["hooks"] as? [[String: Any]]) ?? []
                guard handlers.contains(where: isGuard) else { return group }
                changed = true
                let kept = handlers.filter { !isGuard($0) }
                guard !kept.isEmpty else { return nil }
                var updated = group
                updated["hooks"] = kept
                return updated
            }
            if groups.isEmpty { hooks.removeValue(forKey: event) } else { hooks[event] = groups }
        }
        guard changed else { return }
        // Nothing left: the file goes back to how it was before (no empty "hooks").
        if hooks.isEmpty { root.removeValue(forKey: "hooks") } else { root["hooks"] = hooks }
        try write(agent, root)
    }

    // MARK: Keeping a Claude Code session's prompt cache warm

    /// Claude Code keeps a session's context cached for an hour after its last request; past that,
    /// the next message reads the whole context again at the price of a cache write (for 200k
    /// tokens, about what forty short messages cost). This Stop hook waits quietly in the
    /// background after each turn of an interactive session. When the person presses "Продлить"
    /// on Cooldown's card, Cooldown leaves a file and the hook wakes the session once (Claude Code's
    /// `asyncRewake`): the model answers with one short line (the cache's new time), that answer reads the context from the cache, and
    /// the cache lives another hour. Nothing happens without the press.
    static let keepMarker = "cooldown-keep"
    static var keepScript: URL { directory.appendingPathComponent(keepMarker) }
    static var keepDir: URL { Settings.appSupport.appendingPathComponent("keep", isDirectory: true) }
    /// The start of every wake's message: how the woken turn is told from the person's own.
    static let keepMessage = "Cooldown: the person asked to keep this session's prompt cache warm." // l10n:skip
    /// With no line from Cooldown (a press from an older version), the short answer.
    static let keepPlain = keepMessage + " Reply with the single word ok. Do not call any tools and do nothing else." // l10n:skip
    /// The answer Cooldown asks for: the line it put in the press file (the cache's new time, in
    /// the person's language).
    static let keepAsk = keepMessage + " Reply with exactly this line and nothing else, and do not call any tools:" // l10n:skip

    /// Only an interactive session waits: `claude -p` keeps running until its background hooks
    /// end, so there it leaves at once. One waiter per session (the newest turn's); it ends when
    /// the session does, and after an hour and five minutes, when the cache is cold anyway.
    private static var keepText: String { """
    #!/bin/sh
    # Cooldown: keeps a Claude Code session's prompt cache warm, only when you press "Продлить" on
    # Cooldown's card. Waits in the background after a turn and wakes the session once on that press.
    [ "$CLAUDE_CODE_SESSION_ATTENDED" = 1 ] || exit 0
    umask 077
    dir="$HOME/Library/Application Support/Cooldown/keep"
    input=$(head -c 65536)
    # The rest of a long event is drained in the background: Claude Code must not wait on a full
    # pipe, and the wait below must not hang on a pipe that stays open.
    # (A background job's stdin would be /dev/null in sh: it is handed over on fd 3.)
    exec 3<&0; cat <&3 >/dev/null 2>&1 & exec 3<&-
    case "$input" in *'"cwd":"'"$HOME/Library/Application Support/Cooldown"*) exit 0;; esac
    sid=$(printf '%s' "$input" | sed -n 's/.*"session_id" *: *"\\([A-Za-z0-9-]*\\)".*/\\1/p' | head -n 1)
    [ -n "$sid" ] || exit 0
    mkdir -p "$dir" 2>/dev/null || exit 0
    parent=$PPID
    echo "$$" > "$dir/$sid.pid"
    # Ended with the session (its terminal closed): Cooldown must not think it still waits.
    trap '[ "$(cat "$dir/$sid.pid" 2>/dev/null)" = "$$" ] && rm -f "$dir/$sid.pid"; exit 0' HUP INT TERM
    rm -f "$dir/$sid.go"
    i=0
    while [ $i -lt 1300 ]; do
      sleep 3
      i=$((i + 1))
      # A newer turn has its own waiter.
      p=; read -r p < "$dir/$sid.pid" 2>/dev/null
      [ "$p" = "$$" ] || exit 0
      # The session ended.
      if [ "$parent" -le 1 ] || ! kill -0 "$parent" 2>/dev/null; then rm -f "$dir/$sid.pid"; exit 0; fi
      if [ -f "$dir/$sid.go" ]; then
        line=$(head -c 300 "$dir/$sid.go" 2>/dev/null | tr -d '\\r\\n')
        rm -f "$dir/$sid.go" "$dir/$sid.pid"
        if [ -n "$line" ]; then printf '%s %s\\n' "\(keepAsk)" "$line"; else printf '%s\\n' "\(keepPlain)"; fi
        exit 2
      fi
    done
    rm -f "$dir/$sid.pid"
    exit 0
    """ }

    static func writeKeepScript() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        if (try? String(contentsOf: keepScript, encoding: .utf8)) != keepText {
            try keepText.write(to: keepScript, atomically: true, encoding: .utf8)
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: keepScript.path)
    }

    /// `async` as well: a Claude Code too old for `asyncRewake` then still runs it in the
    /// background instead of waiting an hour for it. With Cooldown removed it does nothing.
    private static var keepPlan: [(event: String, handler: [String: Any])] {
        let command = "/bin/sh -c 'f=\"$HOME/Library/Application Support/Cooldown/hooks/\(keepMarker)\"; [ -x \"$f\" ] || exit 0; exec \"$f\"'"
        return [("Stop", ["type": "command", "command": command, "async": true, "asyncRewake": true, "timeout": 3960])]
    }

    static func keepStatus() -> Status { status(.claude, mark: keepMarker) }

    private static func isKeep(_ handler: [String: Any]) -> Bool {
        (handler["command"] as? String)?.contains(keepMarker) == true
    }

    static func installKeep() throws {
        try writeKeepScript()
        try installOwn(.claude, plan: keepPlan, mine: isKeep)
    }

    static func uninstallKeep() throws { try uninstallOwn(.claude, mine: isKeep) }

    /// A copy of a settings file before Cooldown changes it; the newest three are kept (they hold
    /// the person's whole settings, secrets in `env` included, so they must not pile up).
    /// Writes another tool's settings file the way a person's editor would: through a symlink
    /// (a dotfiles repo keeps its link), with the file's own permissions, and never over a file
    /// the person made read-only.
    static func writeSettings(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let target = url.resolvingSymlinksInPath()
        let permissions = (try? fm.attributesOfItem(atPath: target.path))?[.posixPermissions] as? NSNumber
        if fm.fileExists(atPath: target.path), !fm.isWritableFile(atPath: target.path) {
            throw NSError(domain: "Cooldown", code: 13, userInfo: [NSLocalizedDescriptionKey:
                L("%@ закрыт для записи, Cooldown его не трогает.", "\(url.lastPathComponent)")])
        }
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: target, options: .atomic)
        if let permissions { try? fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: target.path) }
    }

    static func backup(_ url: URL, keep: Int = 3) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        let folder = url.deletingLastPathComponent()
        let prefix = url.lastPathComponent + ".bak-cooldown-"
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        try? fm.copyItem(at: url, to: folder.appendingPathComponent(prefix + stamp))
        // The stamps sort by time as text.
        let old = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(prefix) }.sorted().dropLast(keep)
        for name in old { try? fm.removeItem(at: folder.appendingPathComponent(name)) }
    }

    private static func read(_ agent: Agent) throws -> [String: Any] {
        let url = file(agent)
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        let data = try Data(contentsOf: url)
        if data.isEmpty { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "Cooldown", code: 1, userInfo: [NSLocalizedDescriptionKey: L("%@ в неожиданном формате, Cooldown его не трогает.", "\(url.lastPathComponent)")])
        }
        return object
    }

    private static func write(_ agent: Agent, _ root: [String: Any]) throws {
        let url = file(agent)
        backup(url)
        // The same layout these files are written in (sorted keys, pretty), so other tools'
        // entries come out byte-for-byte as they were.
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try writeSettings(data, to: url)
    }
}

/// Reads what the hooks wrote and passes it on to AgentActivity.
@MainActor
final class HookEventReader {
    static let shared = HookEventReader()

    private var offset: UInt64 = 0
    private var timer: Timer?
    private var watch: FileGrowthWatch?
    private var codexThreads: [String: String] = [:]      // transcript path → conversation id
    /// Claude Code session → its name and, for a Code tab session, its Desktop id ("local_…").
    private var claudeTitles: [String: (title: String, desktop: String?)] = [:]
    /// Claude Desktop's session files by path, with the time each was last read: only a changed
    /// file is read again (a rename in Desktop, a title written after the session began).
    private var desktopFiles: [String: Date] = [:]
    /// Sessions not found among Desktop's: since when. After two minutes one is taken for a
    /// terminal session and no longer makes Cooldown look through Desktop's files.
    private var notDesktop: [String: Date] = [:]
    /// Sessions whose current turn the person started (the prompt said so): not Cooldown's wake.
    private var personTurn = Set<String>()
    /// Events in the order they came; a Stop waits for its transcript to be read off the main
    /// thread, and the events after it wait for that Stop.
    private var queue: [(agent: AgentHooks.Agent, payload: [String: Any], time: Date)] = []
    private var reading = false
    private var claudeTitlesRead = Date.distantPast
    /// Whether events came recently, per agent: then hooks are the live source.
    private(set) var lastEvent: [AgentHooks.Agent: Date] = [:]

    func start() {
        // Only what happens from now on: older lines were for a Cooldown that was not running.
        offset = size()
        // Read the moment a hook appends a line; a slow timer only as a safety net.
        watch = FileGrowthWatch(AgentHooks.events) {
            MainActor.assumeIsolated { HookEventReader.shared.poll() }
        }
        timer?.invalidate()
        timer = Timer.every(30) { _ in
            Task { @MainActor in HookEventReader.shared.poll() }
        }
    }

    private func size() -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: AgentHooks.events.path))?[.size] as? UInt64) ?? 0
    }

    private func poll() {
        let end = size()
        if end < offset {
            // The hook script moved an oversized file to .1. Read what we had not seen yet
            // before starting on the new file, otherwise a finished turn or permission can be lost.
            let old = URL(fileURLWithPath: AgentHooks.events.path + ".1")
            let oldEnd = (try? FileManager.default.attributesOfItem(atPath: old.path))?[.size] as? UInt64 ?? 0
            if oldEnd > offset, let handle = try? FileHandle(forReadingFrom: old) {
                defer { try? handle.close() }
                try? handle.seek(toOffset: offset)
                if let data = try? handle.read(upToCount: Int(min(oldEnd - offset, 4 << 20))) {
                    consume(data)
                }
            }
            offset = 0
        }
        guard end > offset, let handle = try? FileHandle(forReadingFrom: AgentHooks.events) else { return }
        defer { try? handle.close() }
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.read(upToCount: Int(min(end - offset, 4 << 20))) else { return }
        // Only whole lines; a line still being written waits for the next look.
        guard let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else { return }
        let complete = data[data.startIndex...lastNewline]
        offset += UInt64(complete.count)
        consume(Data(complete))
        // Keep the file small: once everything in it is read, start it again.
        if offset > 2 << 20, offset == size() {
            try? FileManager.default.removeItem(at: AgentHooks.events)
            offset = 0
        }
    }

    private func consume(_ data: Data) {
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let event = Self.parse(Data(line)) else { continue }
            let time = event.time ?? Date()
            guard Date().timeIntervalSince(time) < 10 * 60 else { continue }
            lastEvent[event.agent] = time
            queue.append((event.agent, event.payload, time))
        }
        drain()
    }

    private func drain() {
        while !reading, !queue.isEmpty {
            let event = queue.removeFirst()
            guard event.agent == .claude else { codex(event.payload, at: event.time); continue }
            // A Stop reads the end of its transcript (up to 2 MB): off the main thread, once.
            guard event.payload["hook_event_name"] as? String == "Stop", event.payload["agent_id"] == nil,
                  let path = event.payload["transcript_path"] as? String, !path.isEmpty else {
                claude(event.payload, at: event.time, tail: nil)
                continue
            }
            reading = true
            queue.insert(event, at: 0)
            Task.detached(priority: .userInitiated) {
                let tail = Self.tail(path)
                await MainActor.run {
                    let reader = HookEventReader.shared
                    let stop = reader.queue.removeFirst()
                    reader.claude(stop.payload, at: stop.time, tail: tail)
                    reader.reading = false
                    reader.drain()
                }
            }
            return
        }
    }

    /// One line of hook-events.jsonl. A line the hook cut at 64 KB is not valid JSON: the fields
    /// that come first (the event, the session, the transcript, the folder) are taken from it.
    nonisolated static func parse(_ line: Data) -> (agent: AgentHooks.Agent, time: Date?, payload: [String: Any])? {
        if let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
            guard let agent = (object["agent"] as? String).flatMap(AgentHooks.Agent.init(rawValue:)),
                  let payload = object["p"] as? [String: Any] else { return nil }
            return (agent, Num.date(object["t"]), payload)
        }
        let text = String(decoding: line, as: UTF8.self)
        guard let head = text.range(of: #""p":"#),
              let agent = string("agent", in: String(text[..<head.lowerBound])).flatMap(AgentHooks.Agent.init(rawValue:)) else { return nil }
        let body = String(text[head.upperBound...])
        var payload: [String: Any] = [:]
        // The long ones (a prompt, an answer) are where the cut falls: what is left of them is kept.
        for key in ["hook_event_name", "session_id", "transcript_path", "cwd", "agent_id", "notification_type",
                    "last_assistant_message", "prompt"] {
            if let value = string(key, in: body) { payload[key] = value }
        }
        guard payload["hook_event_name"] != nil else { return nil }
        let time = text.range(of: #""t":[0-9]+"#, options: .regularExpression)
            .flatMap { Double(text[$0].dropFirst(4)) }.map { Date(timeIntervalSince1970: $0) }
        return (agent, time, payload)
    }

    /// The first `"key":"value"` in a JSON text, its value unescaped; a value cut off at the end
    /// of the text is returned as far as it goes.
    private nonisolated static func string(_ key: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #""\#(key)"\s*:\s*"((?:[^"\\]|\\.)*)"#),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        let raw = text[range]
        // Cut inside an escape ("\u04"): a few characters back it decodes.
        for drop in 0...min(6, raw.count) {
            if let value = (try? JSONSerialization.jsonObject(with: Data(("\"" + raw.dropLast(drop) + "\"").utf8),
                                                             options: .fragmentsAllowed)) as? String { return value }
        }
        return nil
    }

    // MARK: Claude Code

    /// The end of a transcript (2 MB at most), read once for everything a Stop needs from it.
    nonisolated static func tail(_ path: String?, limit: UInt64 = 2 << 20) -> Data? {
        guard let path, let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > limit ? size - limit : 0)
        return try? handle.readToEnd()
    }

    /// The model of the session's latest answer, from the end of its transcript.
    nonisolated static func lastModel(_ tail: Data?) -> String? {
        guard let tail else { return nil }
        let text = String(decoding: tail.suffix(65536), as: UTF8.self)
        guard let range = text.range(of: #""model":"(claude-[^"]+)""#, options: [.regularExpression, .backwards]) else { return nil }
        let match = String(text[range]).replacingOccurrences(of: #""model":""#, with: "").dropLast()
        return String(match)
    }

    /// Background work a Claude Code turn left running: shell commands and agents started in the
    /// background (or moved there by a timeout) that have not reported back yet. Their ids, oldest first.
    nonisolated static func backgroundRunning(_ path: String?, now: Date = Date()) -> [String] {
        backgroundRunning(in: tail(path), now: now)
    }

    /// ponytail: the last 2 MB only (`tail`); a launch further back is not looked for, and the
    /// turn is then announced as before.
    nonisolated static func backgroundRunning(in data: Data?, now: Date = Date()) -> [String] {
        guard let data else { return [] }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var running: [String: Date] = [:]
        var done = Set<String>()
        // The person's last own message: work started before it belongs to an earlier request
        // (a dev server left running), work started after it is still this request's.
        var lastPrompt = Date.distantPast
        let markers = ["backgroundTaskId", "async_launched", "task-notification", "\"task_id\"", "\"kind\":\"human\"", "\"content\":\""]
            .map { Data($0.utf8) }
        for line in data.split(separator: 0x0A) {
            // Only the few lines that can matter are decoded.
            guard markers.contains(where: { line.range(of: $0) != nil }),
                  let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  object["isSidechain"] as? Bool != true else { continue }
            if Self.isPersonsPrompt(object), let at = (object["timestamp"] as? String).flatMap({ iso.date(from: $0) }) {
                lastPrompt = max(lastPrompt, at)
            }
            if object["type"] as? String == "user", let result = object["toolUseResult"] as? [String: Any] {
                let at = (object["timestamp"] as? String).flatMap { iso.date(from: $0) } ?? now
                if let id = result["backgroundTaskId"] as? String { running[id] = at }
                if result["status"] as? String == "async_launched", let id = result["agentId"] as? String { running[id] = at }
                if let id = result["task_id"] as? String, (result["message"] as? String)?.hasPrefix("Successfully stopped") == true { done.insert(id) }
                // The model read the task's end itself (its output tool): no notice follows then.
                if let task = result["task"] as? [String: Any], let id = task["task_id"] as? String,
                   let status = task["status"] as? String, !["running", "pending"].contains(status) { done.insert(id) }
            }
            // "It ended": the session's next message, or one queued for its next turn.
            let content = (object["message"] as? [String: Any])?["content"]
            let notice = (content as? String)
                ?? (content as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n")
                ?? ((object["attachment"] as? [String: Any])?["prompt"] as? String) ?? ""
            for block in notice.components(separatedBy: "<task-notification>").dropFirst() {
                if let id = tag("task-id", block), tag("status", block) != "running" { done.insert(id) }
            }
        }
        // ponytail: a task that never reports (Claude Code restarted under it) would hold the card for
        // good, so a launch older than 3 hours no longer counts.
        return running.filter { !done.contains($0.key) && $0.value >= lastPrompt && now.timeIntervalSince($0.value) < 3 * 3600 }
            .sorted { $0.value < $1.value }.map(\.key)
    }

    /// A message the person typed, not a task's notice, another agent's message or a reminder.
    /// Claude Code marks those with `origin.kind`; without it, a plain text message counts.
    nonisolated static func isPersonsPrompt(_ object: [String: Any]) -> Bool {
        guard object["type"] as? String == "user", object["isMeta"] as? Bool != true,
              object["isCompactSummary"] as? Bool != true else { return false }
        if let kind = (object["origin"] as? [String: Any])?["kind"] as? String { return kind == "human" }
        guard let text = (object["message"] as? [String: Any])?["content"] as? String else { return false }
        return !text.hasPrefix("<task-notification>") && !text.hasPrefix("<system-reminder>")
    }

    private nonisolated static func tag(_ name: String, _ text: String) -> String? {
        guard let open = text.range(of: "<\(name)>"),
              let close = text.range(of: "</\(name)>", range: open.upperBound..<text.endIndex) else { return nil }
        return text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `tail`: the end of the transcript, read off the main thread for a Stop.
    private func claude(_ p: [String: Any], at time: Date, tail: Data?) {
        guard p["agent_id"] == nil, let session = p["session_id"] as? String else { return }   // subagents: the main turn speaks
        // Cooldown's own /usage reads run Claude Code too; they are not the person's work.
        if let cwd = p["cwd"] as? String, cwd.hasPrefix(Settings.appSupport.path) { return }
        let event = p["hook_event_name"] as? String ?? ""
        let info = claudeInfo(session, cwd: p["cwd"] as? String)
        let opener: AgentActivity.Opener = info.desktop.map { .claudeCode($0) } ?? .none
        let activity = AgentActivity.shared
        let cache = ClaudeCacheWatch.shared
        // The "ok" turn that "Продлить" woke is Cooldown's, not the person's work: no "working", no
        // "finished" card, only the cache's new time. Told by its prompt when the hook carries it;
        // the time since the press only when it does not.
        var ownWake = cache.isOwnWake(session) && !personTurn.contains(session)
        if event == "UserPromptSubmit", let prompt = p["prompt"] as? String {
            ownWake = prompt.contains(AgentHooks.keepMessage)
            if ownWake { personTurn.remove(session) } else { personTurn.insert(session) }
        }
        if ["Stop", "StopFailure", "SessionEnd"].contains(event) { personTurn.remove(session) }
        switch event {
        case "UserPromptSubmit":
            guard !ownWake else { return }
            cache.prompted(session)
            activity.started(.claude, key: session, title: info.title, source: .hook, at: time)
            activity.noteTranscript(.claude, key: session, path: p["transcript_path"] as? String)
        case "Stop":
            cache.stopped(session, title: info.title, transcript: p["transcript_path"] as? String, at: time, tail: tail)
            guard !ownWake else { return }
            // The turn handed work to the background (a shell command, an agent): the session wakes
            // when that reports back, and the end of that turn is the real one. Shown at work till then.
            // A turn the limit stopped is told as such at once, background work or not.
            let message = p["last_assistant_message"] as? String ?? ""
            let running = AgentActivity.looksLikeLimit(message) ? [] : Self.backgroundRunning(in: tail, now: time)
            // Only work started since the person's last message counts (see backgroundRunning).
            if !running.isEmpty {
                AgentActivity.trace("claude \(session): \(running.count) background task(s) still running, no «finished» yet")
                activity.started(.claude, key: session, title: info.title, source: .hook, at: time)
                activity.noteTranscript(.claude, key: session, path: p["transcript_path"] as? String)
                return
            }
            activity.finished(.claude, key: session, title: info.title, message: message,
                              duration: nil, source: .hook, opener: opener, at: time,
                              project: p["cwd"] as? String, model: Self.lastModel(tail))
        case "StopFailure":
            let reason = (p["error"] as? String) ?? (p["error_message"] as? String) ?? (p["reason"] as? String) ?? ""
            // The "ok" turn "Продлить" woke failed: Cooldown's own, said as such.
            if ownWake { cache.wakeFailed(session, reason: reason); return }
            activity.failed(.claude, key: session, title: info.title, reason: reason, opener: opener)
        case "SessionEnd":
            cache.ended(session)
            notDesktop[session] = nil
            activity.ended(.claude, key: session)
        case "Notification":
            let type = p["notification_type"] as? String ?? ""
            guard ["permission_prompt", "elicitation_dialog"].contains(type) else { return }
            let message = (p["message"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? L("Нужно ваше разрешение.")
            // Cooldown already holds this question as a card with its answers (ClaudeAsks): no second one.
            activity.waiting(.claude, key: session, title: info.title, reason: message, opener: opener,
                             announce: !RequestCenter.shared.hasPending(prefix: "claude-code|"))
            activity.noteTranscript(.claude, key: session, path: p["transcript_path"] as? String)
        default:
            break
        }
    }

    /// A Claude Code session's name: the one Claude Desktop gave it (Code tab), else its folder.
    private func claudeInfo(_ session: String, cwd: String?) -> (title: String, desktop: String?) {
        let now = Date()
        // Desktop sessions are looked up again (a rename); a terminal one stops asking after a while.
        let terminal = claudeTitles[session] == nil && notDesktop[session].map { now.timeIntervalSince($0) > 120 } ?? false
        if !terminal, now.timeIntervalSince(claudeTitlesRead) > 20 {
            claudeTitlesRead = now
            loadDesktopTitles()
        }
        if let known = claudeTitles[session] { notDesktop[session] = nil; return known }
        if notDesktop[session] == nil { notDesktop[session] = now }
        let folder = cwd.map { ($0 as NSString).lastPathComponent } ?? ""
        return (folder.isEmpty ? "Claude Code" : folder, nil)
    }

    private func loadDesktopTitles() {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Claude/claude-code-sessions")
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for case let url as URL in walker where url.lastPathComponent.hasPrefix("local_") && url.pathExtension == "json" {
            // Unchanged since the last read: its titles are known already.
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if desktopFiles[url.path] == modified { continue }
            desktopFiles[url.path] = modified
            guard let data = try? Data(contentsOf: url),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let cli = object["cliSessionId"] as? String else { continue }
            let title = (object["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Claude Code"
            let desktop = object["sessionId"] as? String ?? url.deletingPathExtension().lastPathComponent
            // After a compaction or a restart the same Desktop session runs under a new CLI id.
            for id in [cli] + (object["priorCliSessionIds"] as? [String] ?? []) { claudeTitles[id] = (title, desktop) }
        }
    }

    // MARK: Codex

    private func codex(_ p: [String: Any], at time: Date) {
        let event = p["hook_event_name"] as? String ?? ""
        // The conversation id is the first line of its session file; hooks may carry another id.
        var key = p["session_id"] as? String ?? ""
        if let path = p["transcript_path"] as? String, !path.isEmpty {
            if codexThreads[path] == nil, let id = CodexFinishWatcher.meta(URL(fileURLWithPath: path)).id { codexThreads[path] = id }
            key = codexThreads[path] ?? key
        }
        guard !key.isEmpty else { return }
        if event == "Stop" || event == "PermissionRequest" { AutoResume.shared.poke(key) }
        let thread = CodexThreadIndex.thread(id: key)
        if let thread, !thread.isUser { return }                 // Codex's own reviewers and helpers
        let title = thread?.title ?? AppModel.shared.knownTitle(key) ?? CodexFinishWatcher.indexTitle(key) ?? ""
        let opener: AgentActivity.Opener = thread != nil ? .codexThread(key) : .none
        let activity = AgentActivity.shared
        switch event {
        case "UserPromptSubmit":
            activity.started(.codex, key: key, title: title, source: .hook, at: time)
        case "Stop":
            // Unknown to Codex's index (an id that is not the conversation's): the session files
            // announce this turn under the right id, so only stop showing it busy here.
            guard thread != nil else { activity.ended(.codex, key: key); return }
            activity.finished(.codex, key: key, title: title, message: p["last_assistant_message"] as? String ?? "",
                              duration: nil, source: .hook, opener: opener, at: time)
        case "PermissionRequest":
            let tool = p["tool_name"] as? String
            activity.permissionAsked(.codex, key: key, title: title,
                                     reason: tool.map { L("Codex просит разрешение: %@.", "\($0)") } ?? L("Codex просит разрешение."),
                                     opener: opener, at: time)
        case "Interrupt", "SessionEnd":
            activity.ended(.codex, key: key)
        default:
            break
        }
    }
}

/// The VPN guard in Antigravity: its global hooks file (`~/.gemini/config/hooks.json`, one named
/// entry per tool) runs a `PreInvocation` hook before every model call, in the app and in `agy`
/// alike. Cooldown's entry runs the same guard script; while Google's route is wrong it ends the
/// turn with a message instead of calling the model.
enum AntigravityGuard {
    static let name = "cooldown-guard"

    /// `COOLDOWN_GEMINI_CONFIG` points the hooks test at a copy.
    static var configFolder: URL {
        if let custom = ProcessInfo.processInfo.environment["COOLDOWN_GEMINI_CONFIG"], !custom.isEmpty { return URL(fileURLWithPath: custom) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/config", isDirectory: true)
    }

    static var file: URL { configFolder.appendingPathComponent("hooks.json") }

    /// Antigravity (or its command line) is on this Mac.
    static var present: Bool {
        AntigravityLimits.installed || FileManager.default.fileExists(atPath: configFolder.path)
    }

    static var status: AgentHooks.Status { (try? read())?[name] != nil ? .on : .off }

    static func install() throws {
        try AgentHooks.writeGuardScript()
        var root = try read()
        root[name] = ["PreInvocation": [["type": "command", "command": AgentHooks.guardCommand("google", "invocation"), "timeout": 10]]]
        try write(root)
    }

    static func uninstall() throws {
        var root = try read()
        guard root[name] != nil else { return }
        root[name] = nil
        try write(root)
    }

    private static func read() throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        let data = try Data(contentsOf: file)
        if data.isEmpty { return [:] }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "Cooldown", code: 1, userInfo: [NSLocalizedDescriptionKey: L("%@ в неожиданном формате, Cooldown его не трогает.", file.lastPathComponent)])
        }
        return object
    }

    private static func write(_ root: [String: Any]) throws {
        AgentHooks.backup(file)
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try AgentHooks.writeSettings(data, to: file)
    }
}
