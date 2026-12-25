# Hoply

**A Mac menu bar app that shows what your AI coding agents are doing, what they cost, and when they need you.**

Hoply watches Claude Code, Codex CLI, Copilot CLI, Antigravity CLI, Copilot in JetBrains and Qwen Code, plus the model
servers you run yourself. It groups live sessions by repository, moves any session that is waiting on you to the top,
and keeps its own usage history, so you can see what each run cost and how much of your Claude plan is left. It's for
people who run several agents at once and would rather not keep checking terminals. Everything stays on your Mac.

<p align="center">
  <img src="docs/images/demo.gif" width="100%" alt="Hoply on a Mac desktop: the menu bar panel as agent sessions arrive, the ⌥Space palette searching sessions, and the Dashboard with sessions, spending, local model stats and plan limits.">
</p>

## Install

- **Mac App Store:** [Hoply – Coding Agent Hub](https://apps.apple.com/app/id6835878355). Free, sandboxed and updated
  by the App Store.
- **Or download** the DMG from [hoply.dev/download](https://hoply.dev/download), open it and drag Hoply to Applications.
- **Or use Homebrew:** `brew install --cask milos5611/hoply/hoply`

You need macOS 14 Sonoma or newer, on Apple silicon or Intel (it's one universal app); the Liquid Glass look needs
macOS 26 Tahoe. The DMG and Homebrew builds are signed with a Developer ID and notarized by Apple, so macOS asks only
its usual one-time question for an app from the internet. The App Store edition asks once for access to your agents'
folders, Resume copies the command instead of opening Terminal, and the iPhone can't start sessions on it; both
editions use port 4318, so only one runs at a time.
Hoply is free forever. [Hoply for iPhone](https://apps.apple.com/app/id6835517348), a separate $10 app on the App
Store, shows your sessions and lets you approve or reply to your agents from your phone.

**Updates.** The App Store edition is updated by the App Store; the hoply.dev and Homebrew download checks for a new
version at launch and every hour. When it finds one, the menu bar icon gets a dot,
a card at the top of the panel offers it (Later hides the card for an hour; the dot stays until you update), and one
notification says so while Hoply's notifications are on. Nothing installs until you choose it, unless you turn on
"Download and install updates automatically" in Settings → Updates: then Hoply downloads the new version in the
background, installs it the next time it quits, and the card's Restart to Update installs it right away. You can turn
the check off in Settings → Updates; "Check for Updates…" is also in the menu bar icon's right-click menu. The
Homebrew cask is marked `auto_updates`, so `brew upgrade` leaves Hoply to its own updater unless you pass `--greedy`.

**Uninstall.** First disconnect your agents in Settings → Agents, which removes Hoply's hooks and MCP server from
their config, then delete the app. `brew uninstall --zap --cask hoply` also deletes Hoply's data, usage history included, but it doesn't
remove the agent hooks or MCP entries.

## First run

1. Click the Hoply icon in the menu bar, then the gear. **Settings → Agents** lists the agents Hoply found. Press
   **Connect** on each one you use.
2. Restart any agent session that was already running, so it picks up the hooks.
3. Using Codex CLI? Open Codex, run `/hooks` and trust Hoply's hooks. Codex runs a hook only after you trust it.

That's it: start an agent and its session shows up in the panel within a second. Connect also adds Hoply's
[MCP server](#for-agents) as `hoply`, so your agents can ask Hoply questions. Here's what Connect writes:

- **Claude Code:** hooks and OpenTelemetry log settings in `~/.claude/settings.json`. The MCP server is added by
  Claude Code itself, with `claude mcp add --scope user` (it lands in `~/.claude.json`). The Mac App Store edition
  can't run `claude`, so there you copy that command and run it.
- **Codex CLI:** hooks in `~/.codex/hooks.json`, and a `[mcp_servers.hoply]` table in `~/.codex/config.toml`. Every
  other line of that file stays as it is; if Hoply can't add the table safely, it shows you the lines to add.
- **Copilot CLI:** a hooks file at `~/.copilot/hooks/hoply.json`. Disconnect renames it instead of deleting it.
  Copilot's agent in JetBrains IDEs runs the same hooks, so its sessions show up too, as Copilot CLI. The MCP server
  goes into `~/.copilot/mcp-config.json`.
- **Antigravity CLI (`agy`):** a named hook `hoply` in `~/.gemini/config/hooks.json`, next to your own named hooks.
  It reports session start, each model call, each tool before and after it runs, and the end of a turn. It answers
  `agy` with `{}`, so `agy`'s own prompt decides as usual, also when Hoply isn't running; the one exception is a tool
  call while a budget you set to deny is reached (see Rules and budgets). `agy` has no session-end hook, so Hoply ends
  the session when the `agy` process its hooks came from quits. The MCP server goes into
  `~/.gemini/config/mcp_config.json`.

If you connected an agent with an earlier version, press **Add** next to "MCP server not registered" on its row.
Disconnect removes the MCP server with the hooks. A server of your own that is also called `hoply` is left alone.

Hoply backs a file up before changing it, keeps your own hooks and settings, and touches only its own entries, so
connecting again is safe. If you change Hoply's port, the Agents card says Update, and pressing it rewrites the hooks
and the MCP entry (Codex then asks you to trust the hooks again). If your agent config lives somewhere else (`CLAUDE_CONFIG_DIR`,
`CODEX_HOME`, `COPILOT_HOME`; for Antigravity, whose `agy` has no such variable, Hoply's own `HOPLY_GEMINI_HOME`), set
the folders in Settings → History.

Copilot in JetBrains, Qwen Code, model servers and Claude plan limits take one more step each; see
[Manual setup](#manual-setup).

## What it does

- **Live sessions** for Claude Code, Codex CLI, Copilot CLI, Antigravity CLI, Copilot in JetBrains and Qwen Code,
  grouped by repository (worktrees and subfolders share a card). Each row shows the state (working, your turn, needs
  permission, limited, ended), the task, the model, the last tool, tokens and cost, plus live subagents and a
  context-window warning.
- **Waiting on you.** Sessions that need you move to the top of the panel, with a notification that says why: a
  permission prompt, a question, a finished turn, a usage limit or an error. A turn shorter than 10 seconds ends
  without one (Settings → Notifications sets the delay, or Always), and quiet hours and per-project mute keep it calm.
- **Approve from Hoply** (off by default). Allow and Deny buttons for Claude Code permission prompts, in the panel and
  on the notification. Your terminal keeps its own prompt.
- **Away mode** (off by default). Hoply holds Claude Code and Copilot CLI sessions at the end of each turn, so you can
  tell the agent what to do next from the panel or the notification's Reply field. Claude Code's permission prompts
  come to Hoply too, and the Mac stays awake.
- **Rules and budgets.** Daily and monthly caps in API-equivalent dollars for a project or an agent, with an alert
  at a share you set (80% by default) and at the cap. When a cap is reached, Hoply only tells you (the default), or
  denies new tool calls in Claude Code, Copilot CLI and Antigravity CLI until the next day or month.
- **Usage history and cost.** API-equivalent cost per project, model, day and agent, from a local database that
  outlives the agents' own records. Copilot's premium requests and AI units come straight from Copilot.
- **Local model servers.** vLLM, tensorfold, llama.cpp, SGLang, TGI, Ollama, LM Studio and other OpenAI-compatible
  servers, local or remote: speed, KV cache, running and queued requests, tokens per day, and what those tokens would
  have cost on the API.
- **Plan limits.** Claude's 5-hour and weekly windows (including model-specific weekly ones) and Codex's (5-hour and
  weekly, or 30 days on the free plan, with the plan's name): your pace against the clock, burn rate, a projection at
  reset, and alerts at 80% and 95%. Codex's come from its own session files, with no login and no network request.
  Antigravity's weekly Gemini limit comes from `agy usage` (hoply.dev and Homebrew builds only).
- **Command palette** on ⌥Space, from any app: sessions, projects, Dashboard pages and actions. Resume a finished
  session in Terminal.
- **An MCP server for your agents.** Claude Code, Codex CLI, Copilot CLI and Antigravity CLI can ask Hoply what
  something cost, who else is working in a repository, and how much of a plan limit or budget is left. See
  [For agents](#for-agents).
- **A Dashboard window** with Overview, Projects, Sessions, Spending, Local model and Limits pages.
- **Provider accounts.** Add OpenRouter or DeepSeek API keys and the Limits page shows a card for each: what an
  OpenRouter key spent today, this week and this month (UTC) and what is left of its cap, or a DeepSeek account's
  balance in its own currency. These amounts are never added to your agents' totals.
- **Storage.** A Dashboard page with a tree of what Claude Code, Copilot CLI, Codex CLI and Antigravity CLI keep on
  your Mac (scratchpads, transcripts, session files, caches, logs), largest first and linked to Hoply's sessions. Move
  what you pick to the Trash; running sessions, agent settings and databases are never touched.

### What each source reports

| Source | How Hoply hears from it | What you see |
|---|---|---|
| Claude Code | hooks for state; usage from its transcripts (its OpenTelemetry logs add live counts) | working / needs permission / your turn, task title, last tool, tokens, cost |
| Codex CLI | hooks for state; usage from its session files in `~/.codex/sessions` | working / needs permission / your turn, thread name, last tool, tokens, API-equivalent cost, subagents, context window |
| Antigravity CLI | hooks for state; usage from each conversation's `~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript.jsonl` | working / your turn (it has no permission or question event) / ended when `agy` quits, conversation title, last tool, tokens, API-equivalent cost |
| Copilot CLI (and Copilot's agent in JetBrains) | hooks for state; usage from its own `~/.copilot/session-store.db` and each session's `~/.copilot/session-state/<id>/events.jsonl` | working / needs permission / your turn, task title, model, last tool, AI units, premium requests |
| Copilot in JetBrains | OpenTelemetry, when its agent doesn't run the Copilot CLI hooks | working / idle, tokens |
| Qwen Code | OpenTelemetry, stored by Hoply | working / idle, prompt title, tokens |
| Model servers | Prometheus `/metrics` or the server's model list | model, running and queued requests, tokens/s, KV cache |
| Claude plan | your own Claude Code login, read from the Keychain | 5-hour and weekly usage, pace, reset times |
| Codex plan | the rate limits Codex writes into its session files with each response | 5-hour and weekly usage (30 days on the free plan), plan, pace, reset times |
| Antigravity plan | `agy usage --json`, run by Hoply while you use Antigravity (not in the Mac App Store edition) | weekly usage per model group (Gemini today), pace, reset time |

Anything else that talks to your model server, such as a chat app, shows up in that server's card too.

## For agents

Hoply serves a read-only [MCP](https://modelcontextprotocol.io) server at `http://127.0.0.1:4318/mcp` (Streamable
HTTP, your port if you changed it) while the app is running. It has four tools:

| Tool | Answers |
|---|---|
| `sessions` | Which agents are working right now, where, on what, and what each session has cost. Lets agents in one repository see each other. |
| `spend` | What a session, a project or a period cost, by agent and model. |
| `limits` | How much of the Claude, Codex and Antigravity plan limits is used, the pace and when each resets. |
| `budget` | The budgets you set, what is left of each, and whether it denies tool calls right now. |

Answers cover this Mac only. Costs are API-equivalent US dollars, and unpriced is never shown as $0. No tool returns
replies, tool output or file contents. Answers do hold project names, folders and branches, and the session titles
Claude Code and Antigravity CLI write themselves: a short summary of your first prompt, which can repeat a prompt of a
few words. Other titles are left out, because they can be the start of your prompt. Whatever your agent reads it may
send to its model provider. No tool changes anything. Hoply writes no allow rules, so your agent may ask you before it
first uses a tool.

### Set up from an agent

Download Hoply, then connect one agent (`claude-code`, `codex-cli`, `copilot-cli` or `antigravity-cli`). An
existing `/Applications/Hoply.app` is never overwritten.

```bash
if [ ! -d /Applications/Hoply.app ]; then
  tmp=$(mktemp -d) && mkdir "$tmp/mnt" &&
  curl -fsSL -o "$tmp/Hoply.dmg" https://hoply.dev/download &&
  hdiutil attach -nobrowse -readonly -mountpoint "$tmp/mnt" "$tmp/Hoply.dmg" &&
  cp -R "$tmp/mnt/Hoply.app" /Applications/ &&
  hdiutil detach "$tmp/mnt"
fi
open -a Hoply
/Applications/Hoply.app/Contents/MacOS/Hoply --connect claude-code
```

`--connect` prints a line for the hooks and one for the MCP server, then a `Next:` line for each step left to you:
restart running sessions, trust Codex's hooks with `/hooks`, approve the tools when your agent asks. It exits 0 when
done, 1 when a part failed or has to be done by hand, 2 for wrong arguments; `--help` lists the agents and variables.
`--disconnect` undoes it.

Prefer the [Mac App Store](https://apps.apple.com/app/id6835878355)? Install it there and press Connect in Settings →
Agents: that edition refuses `--connect`.

### Claude Code plugin

This repository is also a Claude Code plugin marketplace. The `hoply-tools` plugin adds the MCP server (on port 4318)
and a skill that tells Claude when to ask Hoply:

```
/plugin marketplace add Milos5611/hoply
/plugin install hoply-tools@hoply-app
```

It adds no hooks, so sessions still need Connect. With Connect's MCP entry at the same address, Claude Code connects
once. The skill file, [plugins/hoply-tools/skills/hoply/SKILL.md](plugins/hoply-tools/skills/hoply/SKILL.md), is a
plain Agent Skill you can copy to any agent that reads them.

## Privacy

- Hoply's listener is bound to `127.0.0.1` and turns away any connection that isn't from your Mac, and any request
  a web page in your browser sends.
- The [MCP server](#for-agents) only reads, and only answers programs on this Mac. What an agent reads from it
  becomes part of its conversation, so it may reach that agent's model provider.
- No account, no analytics, no crash reporter. Nothing your agents do is sent anywhere.
- Hoply makes five kinds of outgoing request:
  - to the **model servers you add**;
  - to the **provider accounts you add**, with your key: OpenRouter (`https://openrouter.ai/api/v1/key`) and
    DeepSeek (`https://api.deepseek.com/user/balance`). Only when you add an account, when you open the Limits page
    (at most every 5 minutes per account) or press Refresh;
  - to **Anthropic's usage endpoint**, with your own Claude Code login, for the Claude limits card. This only starts
    once you press Connect there, and macOS asks you before Hoply may read that Keychain item;
  - an **update check** at `https://hoply.dev/appcast.xml`, at launch and every hour (hoply.dev and Homebrew builds
    only, the Mac App Store edition makes no update request of its own; Settings → Updates turns it off), plus the
    download of a new version when you choose it or turn on automatic install.
  - to **Apple's iCloud**, only while Settings → iPhone is on: session titles, project names (never paths), costs and
    waiting requests go to your own private iCloud database, end-to-end encrypted, for Hoply for iPhone. When you
    open a session's conversation on the iPhone (on by default; Settings → iPhone turns it off), its prompts, replies
    and one line per tool call (no tool output or file contents) go the same way, kept fresh while it is open and
    deleted after a day. For your other Macs on the same Apple ID, each Mac also sends a summary of its usage history
    per day (each session's id, title, agent and times; project names, a hash of each project's folder and of its git
    remote; a hash of this Mac's hardware id, so one Mac is never counted twice; never paths, prompts or replies;
    tokens per model, with the cost Copilot reports itself where it has one, priced on the receiving Mac with its own
    price table) the same way, so the Dashboard can show all of them. It is on by default while the iCloud link is
    on; turning off "Share history with your other Macs" deletes this Mac's summaries from iCloud, and turning the
    link off removes the summaries other Macs sent from this Mac.
- Hoply also runs one command that goes online by itself: `agy usage --json`, the Antigravity CLI's own quota
  command, which asks Google with your own Antigravity sign-in. Hoply runs it only when `agy` is installed and an
  Antigravity conversation changed in the last 15 minutes, at most once every 10 minutes, one at a time and stopped
  after 20 seconds, and keeps only the remaining share and reset time of each bucket. The Mac App Store edition never
  runs it.
- Agent records (transcripts, Codex session files, Copilot's database and session files, Antigravity's conversation
  transcripts) are read, never changed.
  The exceptions are things you ask for: Connect writes the hook and MCP config above, and Storage moves the files and folders
  you pick to the Trash.
- Usage history lives in `~/Library/Application Support/Hoply/hoply.sqlite`, with the summaries from your other Macs
  kept apart from this Mac's own. Model-server tokens and passwords, and provider
  account keys, live in your Keychain, never in settings, URLs or logs.
- Failures (an iCloud request refused, a file Hoply can't read, the database not opening) go to macOS's own log on
  your Mac, under Hoply's bundle id: what failed and its error code, with file paths and error details hidden unless
  you enable private data. Never prompts, replies, tokens or passwords; nothing is sent anywhere.

More detail in the [privacy policy](https://hoply.dev/privacy).

## Manual setup

Settings → Agents connects Claude Code, Codex CLI, Copilot CLI and Antigravity CLI. Everything else is set up here. The
[setup guide](https://hoply.dev/guide) has the same steps with more context.

**Copilot in JetBrains.** Open Settings → Tools → GitHub Copilot → Chat, turn on the OpenTelemetry export, and set
the OTLP endpoint to `http://127.0.0.1:4318` (HTTP). JSON and protobuf both work.

**Qwen Code.** Add this to `~/.qwen/settings.json`:

```json
"telemetry": { "enabled": true, "otlpEndpoint": "http://127.0.0.1:4318", "otlpProtocol": "http" }
```

Qwen's OpenTelemetry is its only usage record, so Hoply stores it. To file usage under the right project, start Qwen
with `OTEL_RESOURCE_ATTRIBUTES=hoply.cwd=$PWD`. Without it, Hoply asks Qwen's process (`process.pid`) for its working
directory, and usage it can't place shows as "Unassigned".

**Model servers.** Settings → Model servers → **Add server…** (it opens in the Dashboard window, which stays up while
you copy a key), or **Find servers on this Mac**. Use the server's base URL without `/metrics`, for example
`http://192.168.1.20:8000`; Hoply reads `<url>/metrics` or the server's model list. Plain http works for loopback,
private-range addresses, `.local` names, Tailscale and similar local names (App Transport Security exceptions in the
app's `Info.plist`); public hosts need https. macOS asks once for Local Network access. Hoply polls each server every
5 seconds while the panel or Dashboard is open, every 30 seconds otherwise.

**Claude plan limits.** Press Connect on the Claude limits tile in the panel, or on the Dashboard's Limits page.
macOS asks once whether `security` may read the "Claude Code-credentials" Keychain item; choose Always Allow. If it
says the login expired, open Claude Code once and it refreshes the token.

**Codex plan limits** need no setup. Codex writes its 5-hour and weekly usage into its session files with each
response, and they appear on the Limits page once you use Codex. They are kept in Hoply's usage history, so the
Claude limits switch doesn't affect them.

**Antigravity plan limits** need no setup in the hoply.dev and Homebrew builds. While you use Antigravity CLI, Hoply
runs `agy usage --json` at most every 10 minutes and keeps each bucket (the weekly Gemini limit today) in its usage
history, like Codex's. The Mac App Store edition doesn't run other programs, so it shows no Antigravity limits.

**Codex OpenTelemetry (optional).** Codex's session files already give Hoply its usage. For live token counts as well,
add an `[otel]` exporter to Codex's `config.toml`: `otlp-http` with `protocol = "json"` and the endpoint
`http://127.0.0.1:4318/v1/logs`. Hoply never writes this part: its only table in `config.toml` is
`[mcp_servers.hoply]`.

**MCP server in Qwen Code.** Add this to `~/.qwen/settings.json`:

```json
"mcpServers": { "hoply": { "httpUrl": "http://127.0.0.1:4318/mcp" } }
```

**MCP server in Copilot for JetBrains.** Add this to `~/.config/github-copilot/intellij/mcp.json` (Copilot Chat, Agent
mode, the tools icon):

```json
{ "servers": { "hoply": { "url": "http://127.0.0.1:4318/mcp" } } }
```

**Check that events arrive.** The panel footer says "Listening on 127.0.0.1:4318", or why it isn't. If another
OpenTelemetry collector already has port 4318, change the port in Settings → Listener, then press Update on each
agent in Settings → Agents. From a terminal:

```bash
curl -s http://127.0.0.1:4318/health
```

## Good to know

<details>
<summary><b>How usage and cost are counted</b></summary>

Hoply keeps its own usage history in `~/Library/Application Support/Hoply/hoply.sqlite`, with one source per agent so
nothing is counted twice:

- **Claude Code:** the transcripts under `~/.claude/projects` (read-only), subagents included. So Hoply has history
  from before you installed it, and it works with OpenTelemetry off. Claude Code deletes transcripts after about 30
  days; Hoply never deletes usage rows, so its history outlives them.
- **Codex CLI:** its session files under `~/.codex/sessions` and `~/.codex/archived_sessions` (or `$CODEX_HOME`),
  read-only, so this also has history from before Hoply. A call's tokens are the growth of the session's running
  total, and a forked session's copy of its parent's calls is counted once. Prices are API-equivalent: a ChatGPT plan
  doesn't bill per token, and the files don't say whether a call ran in a faster, dearer tier.
- **Antigravity CLI:** each conversation's `transcript.jsonl` under `~/.gemini/antigravity-cli/brain/`, read-only,
  one row per model call (`PLANNER_RESPONSE`: model, uncached input, cache reads, output with thinking), keyed by
  conversation and step, so a file `agy` writes again is never counted twice. Titles and project folders come from
  `~/.gemini/antigravity-cli/cache/conversation_metadata.json` and `last_conversations.json`. Gemini 4 Hydrogen is
  priced at Google's Gemini API list price for every effort level (`gemini-4-hydrogen-low` … `-xhigh`); other models
  show as unpriced until you type a price in Settings → Pricing.
- **Copilot CLI:** its own `~/.copilot/session-store.db` (or `$COPILOT_HOME`), read-only, checked every 10 seconds,
  and each session's `~/.copilot/session-state/<id>/events.jsonl`, read as it grows. Copilot's agent in JetBrains
  writes only the session files. A session's usage comes from whichever of the two recorded it first, so it is never
  counted twice. Copilot prices each call in AI units (AIU), and 1 AIU is $0.01 at API list price, so Hoply uses
  Copilot's figure as the cost and also shows AIU and premium requests; a call without AI units (a model such as Kimi
  K3) is priced from the table, or shows as unpriced. Settings → Copilot plan sets your monthly allowance and the price
  of extra requests.
- **Copilot in JetBrains and Qwen Code:** the OpenTelemetry they send to Hoply, stored as it arrives. Re-sent batches
  are recognized by their ids and counted once.

Costs are API-equivalent list prices from a table bundled in the app. Local models (any model whose name contains
`qwen`; change it in Settings → Pricing) cost $0, and are also priced at one reference model (default
`claude-sonnet-5-5`, picked from the table in Settings → Pricing) to show what they saved. A model Hoply doesn't know
shows as unpriced, never as $0, and so does a local model whose reference model has no price (Settings warns you).
Settings → Pricing lists every unpriced model, also ones another Mac sent, and lets you price it as a model Hoply does
know or enter its input and output price per million tokens; either re-prices its history at once. A price Hoply's
table gets later takes over from one you typed and from a "Price as" choice. To add or correct a price in the table itself, put the same shape
as the bundled table in `~/Library/Application Support/Hoply/pricing.json`, in USD per million tokens:

```json
{ "models": { "claude-opus-4-5": { "input": 5, "output": 25 } } }
```

Cache prices default to 0.1× input for a read, 1.25× for a 5-minute write and 2× for a 1-hour write (also for a price
you enter in Settings, which holds input and output only and charges the model's fast-mode calls the same). You can set
`cacheRead`, `cacheWrite5m`, `cacheWrite1h`, `fast` and `longContext` per model.

A price written this way applies to all of a model's history, which is what a correction should do. When a price
changed on a date, keep the old one under `earlier`: each entry is a full price with `until`, the first UTC day it no
longer applies, and every call is priced at its own time (not for prices entered in Settings).

```json
{ "models": { "some-model": { "input": 4, "output": 20,
  "earlier": [ { "until": "2026-12-01", "input": 5, "output": 25 } ] } } }
```

</details>

<details>
<summary><b>Approve from Hoply</b></summary>

Settings → Notifications → "Approve Claude Code prompts from Hoply" (off by default) adds Allow and Deny to a Claude
Code session's permission prompt, in the panel and on its notification. It needs Hoply's current `PermissionRequest`
hook: if Settings → Agents shows Claude Code as needing an update, press Update once.

- Hoply holds the hook's reply until you click, for at most 9½ minutes. Allow answers that one request (no rule is
  saved); Deny tells Claude you declined and lets it carry on.
- The terminal prompt stays up the whole time, and whichever answers first wins. If you answer in the terminal, the
  buttons go away once Claude Code moves on or cancels the hook.
- With the setting off, or with Hoply not running, the hook returns nothing and Claude Code's own prompt decides as
  before.
- Questions (`AskUserQuestion`) and plan approval (`ExitPlanMode`) are never offered: they need your answer, not a
  yes.
- Copilot CLI and Codex CLI aren't supported: their permission hooks run before their own rules and prompt, so holding
  one would stall every tool call.
- The Allow button on a notification asks macOS to unlock first.

</details>

<details>
<summary><b>Rules and budgets</b></summary>

A budget is a daily or monthly cap in API-equivalent dollars, the cost the panel and Dashboard show, for one project
or one agent. There are none until you add one. Days and months follow your Mac's calendar, and only this Mac's usage
counts.

- Settings → Budgets lists them. Add Budget asks for Applies to (a project or an agent), Period (Daily or Monthly),
  Cap (dollars), Warn at (percent of the cap) and At the cap (Notify only or Deny new tool calls); the pencil edits
  a budget and the bin removes it. The Spending page has a Budgets card with each budget's spend, pace and state,
  and Settings → Agents says per agent whether a deny works there, needs Update, or only alerts.
- Hoply alerts once at your warning share (80% by default) and once at the cap, per budget and period, through the
  usual notifications: the master switch and quiet hours apply.
- Usage Hoply can't price never counts as $0: the budget shows "$x+" and its alerts say the real spend is higher.
- When reached, a budget either only alerts (the default) or denies new tool calls. A denied call gets the reason
  "Hoply budget reached" and the budget's name, and the agent carries on without that tool. It lasts until the day
  or month ends, or until you raise the cap, switch the budget to alerts only, or remove it.
- Deny works for Claude Code, Copilot CLI and Antigravity CLI through their pre-tool hook (`PreToolUse`,
  `preToolUse`). It needs Hoply's current hooks: if Settings → Agents shows the agent as needing an update, press
  Update once and restart running sessions. Codex CLI and Qwen Code budgets only alert.
- A Copilot CLI budget covers Copilot's agent in JetBrains too, which runs the same hooks; whether it honours the deny
  is unverified.
- Hoply answers at once and never holds the hook. With no budget reached the hook answers no decision (`{}`), so
  the agent's own permission rules and prompts decide as before. With Hoply not running or slow, the
  hook gives up after 2 seconds and the tool runs.

</details>

<details>
<summary><b>Away mode</b></summary>

Settings → Notifications → "Away mode" (off by default), or "Turn On Away Mode" in the palette. It needs Hoply's
current hooks: if Settings → Agents shows Claude Code or Copilot CLI as needing an update, press Update once and
restart running sessions.

- When a Claude Code or Copilot CLI turn ends, Hoply holds the session's turn-end hook (`Stop` or `agentStop`) and
  shows the agent's last message in the panel and on a notification with a Reply field. What you send reaches the
  agent as your next instruction and the session carries on; Done lets the turn end as usual. Claude Code shows
  "Waiting for your reply in Hoply" meanwhile; Copilot CLI's terminal shows nothing.
- Copilot's last message comes from its own session file under `~/.copilot/session-state/`; Hoply reads nothing else
  from a path a hook sends.
- Hoply waits up to 29½ minutes for each reply (the hook's timeout is 30 minutes); then the turn ends as usual.
- Claude Code's permission prompts get Allow and Deny, as with Approve from Hoply. Copilot's and Codex's aren't held.
- The Mac doesn't sleep while idle. Closing the lid on battery still puts it to sleep.
- Only at the moment a turn ends: a session that is already idle can't be woken. Codex CLI and Antigravity CLI aren't held. Copilot in
  JetBrains runs the same hooks, but whether it waits for the reply is unverified.
- Leaving Away mode, quitting Hoply or Hoply not running lets every held turn end as it would have.
- Reply on a notification asks macOS to unlock first, like Allow.

</details>

<details>
<summary><b>Command palette</b></summary>

⌥Space opens a search field over whatever app is in front: live and recent sessions, projects, Dashboard pages
and actions. Type `>` to list actions only. Return runs the highlighted row and ⌘Return its second action;
things you pick often rank higher.

- **Resume:** Return on a finished Claude Code, Codex CLI, Copilot CLI, Antigravity CLI or Qwen Code session writes a
  small `.command` script (`cd` into the session's folder, then the agent's own resume command, such as `claude
  --resume <id>`) to `~/Library/Application Support/Hoply/Resume/` and opens it in Terminal. Copilot in JetBrains
  sessions open in the Dashboard instead. A live session is never resumed.
- **Shortcut:** change it or turn the palette off in Settings → Command palette, which also shows whether the shortcut
  has fired. If ⌥Space does nothing, macOS or another app owns it; use ⌃⌥Space or record another combination. The
  panel's search button and the menu bar icon's right-click menu open the palette too.

</details>

<details>
<summary><b>Known limitations</b></summary>

- The Claude limits card uses `api.anthropic.com/api/oauth/usage`, the undocumented endpoint behind Claude Code's
  `/usage`. It can change without notice.
- Copilot in JetBrains through OpenTelemetry alone, and Qwen Code, have no hooks Hoply can use, so they show only
  working and idle, never "needs permission" or "your turn".
- OTLP over gRPC and gzip-compressed bodies aren't supported; use HTTP without compression.
- Antigravity CLI has no permission, question or session-end hook: its sessions show working and your turn, never
  "needs permission", and end when the `agy` process quits (Hoply reads the process id its hooks send; in the Mac App
  Store edition, if macOS won't let Hoply see the process, a finished conversation leaves the panel after 4 hours
  without activity). Its transcripts are an internal format; Hoply is tested against `agy` 1.5.25. Only the CLI is
  supported, not the Antigravity IDE or desktop app.
- Codex CLI's session files are an internal format that changes between versions. Hoply is tested against files from
  Codex 0.98 and 0.144.
- Codex limits move only when Codex runs on this Mac, since they come from its session files. Codex used on another
  device or in the browser shows up with your next Codex response here.
- Cursor runs the hooks in `~/.claude/settings.json` too. Hoply ignores those calls (they carry `cursor_version`)
  rather than showing them as Claude Code sessions.
- Claude Code's own `cost-state` totals include calls it never writes to the transcript (title generation, web search,
  and in subagent-heavy sessions much more), so Hoply's per-session totals are usually a few percent lower.

</details>

## Build from source

You need macOS 26 or newer and Xcode 27. There's no Xcode project; it's a Swift package.

```bash
git clone https://github.com/Milos5611/hoply.git
cd hoply
swift build
swift run Hoply           # runs unbundled; the icon appears in the menu bar
scripts/install.sh        # builds Hoply.app into ~/Applications, connects your agents, opens it
```

Builds from source never update themselves, and notifications and launch at login only work in the bundled app from
`scripts/install.sh`. [CONTRIBUTING.md](CONTRIBUTING.md) has the rest: tests, snapshots, simulated traffic and how
the code is laid out.

## Contributing

Bug reports and pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md). Found a security problem?
Please follow [SECURITY.md](SECURITY.md) and report it privately instead of opening an issue.

## License

The code is MIT; see [LICENSE](LICENSE).

**Name and icon.** The license covers the code, not the Hoply name or app icon (`Sources/Hoply/Hoply.icon` and the
matching `HoplyMark` glyph), which identify the official app. If you ship a fork or a build of your own, give it its
own name and icon, so nobody mistakes it for an official release.

Hoply is an independent project. It isn't affiliated with, endorsed by or sponsored by Anthropic, OpenAI, Google, GitHub
or Microsoft. Claude, Claude Code, Codex, GitHub, Copilot, Antigravity and Gemini are trademarks of their owners and
are named here only to say what Hoply works with.
