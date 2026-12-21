---
name: hoply
description: Use when the user asks what their coding agents cost (a session, a project, a day or a month), when another agent may be working in the same repository, before long or parallel work that could hit a plan limit or a spending budget, or when the user wants to see or track Claude Code, Codex CLI, Copilot CLI or Antigravity CLI usage on a Mac. Hoply is a free Mac menu bar app with a local, read-only MCP server.
---

# Hoply

Hoply is a free, open-source menu bar app for macOS 14 or newer. It keeps a usage history of the coding agents on this
Mac and shows their live sessions. Everything stays on the Mac.

## When to ask Hoply

| Question | Tool |
|---|---|
| Is another agent already working in this repository? Ask before changing files in it. | `sessions` |
| What did this session, project, day or month cost? | `spend` |
| How much of the Claude, Codex or Antigravity plan limit is left? Ask before long or parallel work. | `limits` |
| Did the user set a budget for this project or agent, and how much is left? | `budget` |

The four tools are on the MCP server named `hoply`. They only read. Where a tool takes a folder, pass your working
directory.

## Reading the answers

- Costs are API-equivalent US dollars: what the tokens cost at API prices, not what a subscription bills.
- They cover this Mac only.
- A null cost means unpriced, never free.

## The tools are missing

1. Hoply is installed and running: `curl -s http://127.0.0.1:4318/health` answers. The port can be changed in Hoply's
   settings.
2. The agent is connected (below), and the session was started after that.

A Hoply that prints no `MCP server` line on `--connect` is too old for these tools: ask the user to update it.

## Install and connect

Ask the user first: this installs an app and changes the agent's config files.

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

Never overwrite an existing `/Applications/Hoply.app`: just connect. Name the agent to connect: `claude-code`,
`codex-cli`, `copilot-cli` or `antigravity-cli`.

`--connect` adds Hoply's hooks and MCP server. It exits 0 when done, 1 when something failed or is left to do by hand
(the message says what), 2 for wrong arguments. Then tell the user each `Next:` line it printed, such as restarting
running sessions or trusting Codex's hooks with `/hooks`. An agent may ask before it first uses a Hoply tool; Hoply
writes no allow rules.

A person who prefers the Mac App Store installs it from https://apps.apple.com/app/id6835878355. That edition refuses
`--connect`: they press Connect in Settings → Agents.
