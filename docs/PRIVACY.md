# What Cooldown reads and where it connects

**English** · [Русский](PRIVACY.ru.md)

Cooldown runs on your Mac. It has no analytics or telemetry. It connects to the relay only if you turn on Cooldown for iPhone, and checks GitHub for updates unless you turn that off.

## Reads (read-only)

| What | Why |
|---|---|
| `~/.codex/sessions`, `~/.codex/archived_sessions` | Codex tokens, limits, when work starts and ends |
| `~/.codex/state_*.sqlite` (opened read-only) | the list of Codex conversations and where their files are |
| `~/.codex/session_index.jsonl` | conversation names |
| `~/.claude/projects` | Claude Code tokens |
| `~/Library/Application Support/Claude/plan-usage-history.json` | the limit history Claude Desktop keeps itself |
| `~/Library/Application Support/Claude/claude-code-sessions` | names of Claude Code sessions started from Claude Desktop |
| The Claude Desktop window, via Accessibility | which chat is open, whether Claude is writing an answer, the first words of the answer |
| The ChatGPT app's window, via Accessibility | names of the chats in the sidebar and which of them is working (Settings → Codex turns it off) |

## Runs

- `codex app-server` — the `account/rateLimits/read` request (Codex's official client); for auto-continue also `thread/list` and `thread/read` — read-only.
- `claude /usage` — Claude Code's limits screen (official client). Hooks, the status line and Claude
  Code's background traffic are turned off for this run.
- `agy -p /usage` — Antigravity's limits screen (its own command line), locally: no model turn, no quota.
- `codex exec` — only tasks you deferred yourself.
- With the VPN guard on: `curl` for the route checks below; `/bin/sh` for the watcher that resumes paused apps
  if Cooldown stops; `osascript` to set the time zone, only when you press that button.

## Changes (only with your consent)

- The traffic filter (Settings → VPN guard, off by default; only in builds that carry it) — a macOS
  network content filter, installed only after you approve it in System Settings. It sees connections to AI
  services (and Cloudflare's and Google's shared fronts, where it reads only the server name the app sends in
  the clear at the start of TLS), never their contents. While the VPN guard is on, it holds each new one until
  a route check and drops it if the guard would not let it out; it writes the app name, the destination and what it
  did into Cooldown's filter log on this Mac. From the
  extension it makes the same anonymous route checks as the VPN guard (below). Turning it off works at once;
  "Remove extension" uninstalls it.
- `~/.claude/settings.json` — Cooldown's status line and hooks, if you turned them on. A copy is saved
  next to the file before writing. Other tools' entries (Coucou, for example) are left untouched.
- `~/.codex/hooks.json` — Cooldown's hooks, if you turned them on. Codex runs them only after you approve them.
- `~/Library/Application Support/Claude/claude_desktop_config.json` — an optional local MCP bridge,
  only if you turn it on in Settings. Claude's other MCP servers are kept; a copy is saved first.
- The VPN guard's hooks (Settings → VPN guard, off by default) in the same two files, as entries of
  their own, and in Antigravity's `~/.gemini/config/hooks.json` (a `cooldown-guard` entry; a copy of the file
  is saved first, other entries are kept). They are the only Cooldown hooks that can stop an agent: a prompt
  is held, or work stops between steps, while the route to its service goes past the VPN. Turning the guard
  off removes them; switching it off for one agent makes that agent's hook let everything through; if
  Cooldown is deleted, they find no script and let everything through.
- The Mac's time zone — only when you press "Set time zone …" in Settings → VPN guard, with the
  administrator password macOS asks for. The automatic time zone is turned off for that time; "Restore my
  time zone" puts yours back and turns it on again.
- Only the newest three copies of each settings file Cooldown changed are kept.

The permission hooks of Claude Code and Codex are the exception: while you are away from the app running that
session, they wait for the answer you press on Cooldown's card (up to an hour) and pass it on;
at that app, or with Cooldown not running, they return at once and the agent asks as usual.

A Cooldown hook only appends one line to
`~/Library/Application Support/Cooldown/hook-events.jsonl` and exits. The file is rotated at 8 MB.
The MCP bridge only appends events Claude chose to report to `mcp-events.jsonl`.

## Sends

- With the VPN guard on: an anonymous request to `/cdn-cgi/trace` of `api.anthropic.com`, `claude.ai`,
  `chatgpt.com` and `api.openai.com` (over IPv4 and IPv6 apart, and through the system proxy if one is
  set) every 5–15 seconds and when the network changes; while a route is wrong, every 5 seconds for the
  first minute, then every 15.
  Cloudflare in front of those services answers with the country and address it sees. For Antigravity,
  Google's own view: an anonymous request for `https://www.youtube.com/sw.js_data` sent to Antigravity's
  API address `cloudcode-pa.googleapis.com`, every 15 seconds while Antigravity runs and once a minute
  otherwise (Google takes frequent requests for a robot). The request is
  `curl`'s plain one: no account, cookie or token, no app name; Cooldown has no server of its own for this. While a route is wrong, and for the moment a
  check takes after a network change or a wake from sleep, Cooldown also pauses (SIGSTOP) the agents' apps if you
  allowed it (and Claude Code, Codex and Antigravity CLI in a terminal, if you allowed that too), and lets them go
  on (SIGCONT) when the route is right. Network changes are noticed through the system's routing messages and
  proxy settings, on this Mac; nothing about them is sent anywhere.

- Answers to agents' requests (permissions, questions) — **only the button you press on a card**: to Codex through its permission hook (older Codex apps: through the app's local socket), to Claude Code through its permission hook, to a Claude Desktop chat by pressing the same button there. Before sending, Cooldown checks that the very same request is still waiting.
- Into a Codex conversation you chose — one continuation message per turn stopped by the limit, after it resets. It goes into Codex's own message queue for that conversation (`thread/queue/add` of `codex app-server`, what `codex queue` does), and a link asks the app to take it without coming to the front; a message Codex did not take is removed from the queue again. Older Codex apps get it through their local socket (`~/.codex/ipc/ipc.sock`). Cooldown approves nothing on its own. The send ledger lives in `~/Library/Application Support/Cooldown/AutoResume/` (yours only); an unconfirmed send is never repeated.

- To your iPhone — only if you turned on Cooldown for iPhone and paired a phone: cards, chat names,
  answers and the delivery log are encrypted on the Mac and opened only on your phone; the Cooldown relay passes them on without reading them. For the Live Activity it
  sees general lines ("Claude is working"), button labels and reset times. Details: [LINK.md](LINK.md).

- With the traffic filter on: the update of its AI list, `ai-list.json` from Cooldown's GitHub repository,
  at most every six hours (signed; nothing about you is sent).

## The relay and the iPhone app

The relay keeps only what it needs to pass messages: an id and a name for each paired device (the name you
gave the Mac or phone), a hash of its access token, Apple push tokens, when it was last seen, and sealed
messages waiting for an offline device (at most a day). Unpairing deletes a device and what waits for it;
a pairing unused for 180 days is deleted. IP addresses are used for rate limits and are not stored with
the pairing. The iPhone app has no account, analytics or advertising. To have data removed, unpair the
phone, or contact the developer through the project's GitHub page.

Cooldown does not use Claude Code's sign-in (the token in the Keychain): Anthropic allows it only in
its own apps.

## Stores

Everything in `~/Library/Application Support/Cooldown/`: limit and token history (45 days), daily
totals, events, chosen chats, diagnostic records (`activity.log`, up to 2 MB in two files; with an iPhone
paired, also `phone-delivery.log` — times and ids only, no text).
