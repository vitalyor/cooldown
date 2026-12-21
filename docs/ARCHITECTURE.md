# How Cooldown is built

**English** · [Русский](ARCHITECTURE.ru.md)

A Swift package, SwiftUI + AppKit, no third-party dependencies. The window is a glass panel
(`NSGlassEffectView`) under the menu bar icon.

## Modules

| Folder | What's inside |
|---|---|
| `Core/` | `AppModel` (state, timers), `AgentActivity` (who is working, waiting, finished), stores (`HistoryStore`, `DailyLog`, `TurnLog`, `EventLog`), forecast and pace, hooks, file watching |
| `Codex/` | limits via `codex app-server`, history from session files, the conversation index (`state_*.sqlite`), the finish watcher, deferred tasks |
| `Claude/` | limits (`/usage`, status line, Claude Desktop), the Claude Desktop window via Accessibility, Claude Code sessions |
| `AutoResume/` | Codex auto-continue: messages through Codex's own queue (`CodexQueue`; older apps: the local socket, follower only), the decision policy, the send ledger, the per-task watcher |
| `UI/` | the panel, tabs, cards, settings, the menu bar icon |
| `Core/PhoneLink*` | the iPhone link on the Mac: cards and state out, commands in (see [LINK.md](LINK.md)) |
| `Core/CodexLink`, `Core/AgentRestart` | noticing that Codex stopped answering Cooldown; a safe restart of Codex or Claude |
| `Sources/CooldownLink/` | the end-to-end encrypted link shared by the Mac and the iPhone app |
| `Core/RouteGuard`, `Core/NetWatch` | the VPN guard: route checks per service, network events, freezing apps (`Freezer`), the hook files, the time zone |
| `Core/TrafficFilter`, `CooldownFilter`, `CooldownFilterCore` | the traffic filter: a Network Extension content filter (system extension) that holds every new AI flow until a check of its exit (for now it only logs) |
| `Core/AntigravityLimits` | Antigravity's limits from its own `agy /usage` |

## One coordinator for events

Every source reports to `AgentActivity`: Codex session files, hooks, the windows of Claude Desktop and ChatGPT (Work chats leave nothing else on the Mac: `ChatGPTWindowWatcher` reads the "Working" mark in the sidebar).
It decides what to show: the same end of work seen by two sources is announced once; short
turns are not announced; duration and the share of the limit are counted from the start of the turn.

## Claude limits

Several sources are merged by one rule (`ClaudeLimits.merge`): for each window the current one is
taken (the latest reset time), and among readings of that window the highest wins (usage only grows
within a window). Readings more than 20 minutes older than the freshest are ignored.

## VPN guard

`RouteGuard` asks each service where a request along its route comes from: Cloudflare's `/cdn-cgi/trace`
on `api.anthropic.com`, `claude.ai`, `chatgpt.com` and `api.openai.com`; for Antigravity YouTube's service data,
fetched with `curl --connect-to` through `cloudcode-pa.googleapis.com`, so the route is Antigravity's own.
IPv4 and IPv6 apart, and through the system proxy if one is set; the worst answer counts.

- **When.** Every 5 s while an agent works or its app is in front, 15 s otherwise, 5 s for the first minute of
  a problem; Google at most every 15 s while Antigravity runs, every minute otherwise (frequent anonymous
  requests look like a robot to it). At once after a network change: `NetWatch` reads the kernel's routing
  socket and SystemConfiguration's proxy settings, and a fingerprint of the network (interface addresses,
  default routes, proxies) tells a real change from noise.
- **First launch.** On a new install `RouteGuard.allows` answers no until the question about the VPN is answered
  (`awaitsDecision`, set by `GuardOnboarding.launch` before anything is asked). The very first exit is asked about
  like any new one; an empty `known` file tells the hooks that no address is allowed yet. `--guard-first-test <dir>`
  checks this with made-up answers and no apps.
- **Holding.** A reading that is wrong, or unanswered twice, holds Cooldown's own requests (`RouteGuard.gate`)
  and the agents: hooks in Claude Code (`UserPromptSubmit`, `PostToolBatch`), Codex (`UserPromptSubmit`) and
  Antigravity (`PreInvocation` in `~/.gemini/config/hooks.json`) read the guard's files and check by themselves
  when Cooldown's answer is missing or old. `Freezer` pauses the apps with SIGSTOP and lets them go with SIGCONT;
  agents in a terminal optionally, with their shell held first so they stay the foreground job.
- **Settling.** After a network change or a wake the apps pause until the next check (usually under a second);
  an unanswered check then waits 15 s before it raises a card. Before sleep nothing is frozen (a stopped app
  would hold the sleep up).
- **Failing safe both ways.** A watcher shell started in a session of its own resumes everything within two
  seconds if Cooldown dies; a pause writes its end time into the hooks' files, so it ends even with Cooldown closed.
- **Tests.** `Cooldown --guard-test <home> <dummy.app>` runs the guard end to end on made-up answers and a
  throwaway app; `--guard-test-terminal`, `--guard-test … --tree` and `--guard-hooks-test` (on copies of the
  agents' settings) cover the rest.

## Traffic filter

Between two route checks a dropped VPN can let a request out. The traffic filter closes that window: a
content filter (`NEFilterDataProvider`) in a system extension inside the app,
`Contents/Library/SystemExtensions/com.vitalyor.cooldown.filter.systemextension`, built from the
`CooldownFilter` target. The rules it decides by live in `CooldownFilterCore`, shared with the app and its
self-test.

- **What reaches it.** `NEFilterSettings` send only AI destinations to the filter and allow the rest without
  asking it: Anthropic's networks, the fake addresses a router or VPN app hands out (`198.18.0.0/15`,
  `fc00::/18`), AI host names (TCP 443, for apps that connect by name), the shared fronts of Cloudflare and
  Google (where the name in the TLS ClientHello, read from the flow's first bytes, decides), and the canary.
- **The rule.** Every AI flow is paused until a check of the exit that started after it arrived (zero window);
  flows arriving together share one check (`ProbeBatcher`). It goes out only if the guard would let that exit
  through; a check with no answer (after one retry) drops it, and the app connects again. The route on the Mac
  decides nothing: a router that tunnels everything sends a real AI address out of Wi-Fi through its VPN. A flow to a real address
  is checked at that same address (`ExitProbe`), since a router may send the name through the VPN and the real
  address straight out; only when another company's server sits there (a file store behind a service's name, no
  trace to ask) is the host asked by name, and never so in the services' own networks. A flow to a fake address
  is checked by name. The check is the guard's (Cloudflare's trace, Google's view), at the guard's host nearest the flow's name
  (`api.anthropic.com` or `claude.ai`, `chatgpt.com` or `api.openai.com`), made from the extension,
  which does not see its own connections, and judged by the guard's settings (forbidden countries, refused and
  known exits, "hold new addresses") that the app hands over. QUIC to AI is dropped, and while the guard is on, QUIC to a fake address too, whose name it hides
  (browsers fall back to TCP). Not to a shared front: VPNs such as Cloudflare WARP tunnel over UDP 443 there, so
  QUIC from Chromium and Electron apps (own DNS, no name) straight to Cloudflare or Google goes unchecked. The guard's own curl checks, from the app and from its agent
  hooks, go at once.
- **Watching for now.** Blocking is off (`Watch.enforcing` in the extension): every flow goes at once, and the
  log says what would have happened and after how long. It goes on after another week of reading the log.
- **Settings kept.** The extension saves the guard's settings it was last handed, so after a restart of the Mac
  it judges as before until Cooldown speaks again (before the first handover: the guard's default forbidden
  countries). With the guard off, paused or off for an agent, its flows go at once.
- **The log.** Quick allows are summed per app, service and path once a minute; every drop, slow check and
  other verdict gets its own line: app, destination, class (`fakeip` / `real-ai` / `shared`), interface and
  path, what the check said, and what was done after how long. The first week of watching showed a
  hold of 0.7 s at the median (1.1 s at p90) and a check with no answer for about 1 % of flows.
- **Link.** XPC over the extension's Mach service (`NEMachServiceName`, prefixed with the app group); each side
  checks the other's code signature (`setCodeSigningRequirement`). Every 5 s the app takes the new log lines
  and hands over the guard's settings when they change.
- **Watching the filter.** Once a minute the app opens a connection to `192.0.2.1` (a documentation address);
  the filter notes and drops it. No note within 15 s, or no answer over XPC for 30 s, raises a card with
  "Turn off filter". `systemextensionsctl list` names other network extensions that are on (Little Snitch,
  proxies, VPN apps): two filters at once may conflict.
- **Lists.** A base list is built in. Updates (`ai-list.json` on `main`) are signed with the relay list's
  Ed25519 key (`scripts/sign_ai_list.swift`), marked `kind: cooldown-ai-list`, and can only add to the base,
  so a tampered list never opens a hole.
- **Off.** The toggle disables the filter at once (`NEFilterManager.isEnabled`); "Remove extension" deactivates
  the system extension. System Settings → Network → Filters works too.
- **Building it.** A system extension needs Apple's permission. `build.sh` includes the filter only when the
  Developer ID certificate and two Developer ID provisioning profiles are present (one for
  `com.vitalyor.cooldown`, one for `com.vitalyor.cooldown.filter`, found by their application identifier in
  `../private` or `COOLDOWN_PRIVATE`); it then embeds them and signs both with the entitlements in
  `Resources/Filter/`. Without them Cooldown is built as before. Releases carry the filter only with
  `COOLDOWN_FILTER=1`. The extension activates only from `/Applications`.

## Keeping resource use low

- **Events instead of polling.** Session folders are watched with FSEvents; the hook file with a
  dispatch source (`Core/FileWatch.swift`). Timers remain only as a safety net and run with tolerance,
  so macOS can group wake-ups.
- **External programs only when needed.** While Codex works, its limits come from its own files and
  `codex app-server` is not started. `claude /usage` follows Claude: every minute while it works,
  then a pause that grows by half a minute for each quiet minute up to five, every 15 minutes after
  half an hour of quiet (30 with the screen locked), every 2 minutes around a reset, and not at all
  while Claude Code's status line brings fresh numbers.
- **Auto-continue reacts, it does not poll.** A watched task is looked at when its session file
  reports an ended or failed turn, on Codex hooks, when the Codex app starts or quits and when the
  Mac wakes; while waiting for the limit, a wall-clock timer fires exactly at the reset (+15 s). A
  slow heartbeat only catches what no event reported. It runs inside Cooldown, with no extra
  processes; `codex app-server` is started only to read the limits at that moment.
- **The Claude Desktop window.** Usually only the chat address and the message box are read (a few
  dozen elements, one request per element); the whole window only when something changed or once a
  minute. All of it off the main thread.
- **Drawing.** The light on the menu bar line is a Core Animation animation; the image is not redrawn.
  The menu bar icon and frequent "still working" signals from agents don't redraw the window.
  A hidden window polls nothing.
- **History** is read in pieces as files grow; read positions survive Codex moving files between folders.

## Diagnostics

```sh
Cooldown --claude-usage            # what is read from /usage
Cooldown --hooks status            # hook state (install / uninstall)
Cooldown --menu-icon out.png       # the menu bar icon in different states
Cooldown --render --out out.png --provider codex --tab stats   # the window as a picture
Cooldown --showcase --demo 1 --tab limits --clean   # the real window on demo data, for screenshots
Cooldown --snapshot out.png --tab tasks --provider claude   # the real window on saved data, as on screen
Cooldown --settings-snapshot vpn out.png --height 760   # a settings pane on made-up data, drawn off screen
Cooldown --render --dark --cards guard,exit,request,paused --out out.png   # cards in a column (README pictures)
Cooldown --render --card request --dark   # one card; --render --menu for the menu bar picture
Cooldown --selftest                       # built-in checks
scripts/check-all.sh                      # build, self-test and unit tests
scripts/icon-preview.sh                   # every look of the app icon
scripts/readme-shots.sh                   # the README pictures, off screen, in English and Russian
```

What the sources did and why a card was or wasn't shown is in
`~/Library/Application Support/Cooldown/activity.log`.

## Localization

Interface strings are written in Russian in the code and wrapped in `L("…")`; the Russian text is the key.
`L(key, args…)` formats with `%@` placeholders in the app's locale. Plural words are keys of the form
`"one|few|many"`; each translation has as many forms as its language needs, and `AppLanguage.pluralIndex`
picks one.

Translations live in `Resources/Localization/src/<lang>.json` (key → text). To add or change strings:

```sh
python3 scripts/l10n_wrap.py keys     # list every key in the code
python3 scripts/l10n_build.py         # check coverage, placeholders and plural forms, write *.lproj
```

`l10n_build.py` must report `problems: 0` before a release. `build.sh` copies the `.lproj` folders into the app.
Check a language without switching macOS: `Cooldown --settings-window general -AppleLanguages '(de)'`.
