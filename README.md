<p align="center">
  <picture>
    <source media="(prefers-color-scheme: light)" srcset="docs/images/hero-light.png">
    <img alt="Pitwall: Claude Code agents, a live diff and a dev server on one canvas" src="docs/images/hero.png" width="100%">
  </picture>
</p>

<h1 align="center">Pitwall</h1>

<p align="center"><b>Every agent, one wall.</b><br>
A native macOS canvas for running many AI coding agents side by side, and knowing at a glance which one needs you.</p>

<p align="center">
  <a href="https://github.com/exception/pitwall/releases/latest"><b>Download for macOS</b></a> ·
  <a href="https://github.com/exception/pitwall/releases/download/v0.1.0/Pitwall-demo.mp4">Watch the 45-second tour</a>
</p>

---

When you run five Claude Code or Codex sessions at once, the hard part isn't the agents. It's the tabs. Which one is waiting on a permission? Which one finished ten minutes ago? Which branch was that on?

Pitwall puts every agent on an infinite canvas as a real terminal tile, reads their state from Claude Code's own hooks, and turns the one that needs you amber. Approve it from the Inbox without hunting for the tab. Everything else, like diffs, dev servers, tests and pull requests, lives on the same wall, connected to the agent it belongs to.

## Highlights

**Agents that tell you how they're doing.** Each tile shows whether the agent is working, needs you, is done or failed, with its cost, context use and model, read from Claude Code hooks and its status line rather than guessed from the screen. Zoom out and tiles turn into cards that summarize the last reply.

**One Inbox for everything that needs you.** Permission requests, questions and finished agents from every board, newest first. Allow, always allow or deny with a keystroke (`⌘I`, then `A` / `⇧A` / `D`). Pitwall answers Claude Code's real `PermissionRequest` hook, so the agent continues immediately.

<p align="center"><img alt="The Inbox with a pending permission request" src="docs/images/inbox.png" width="85%"></p>

**Real terminals.** Tiles are [Ghostty](https://ghostty.org) terminals (libghostty), GPU-rendered at any zoom without reflowing. Sessions live in a small background service, so quitting or updating Pitwall never kills an agent: reopen it and every screen comes back exactly as it was.

**Worktrees by default.** Start an agent from the dispatch bar and it gets its own git worktree and branch. Fan a task out to up to five agents at once (`×N`) and pick the best attempt from a Compare tile.

**Agents that work together.** Draw a link between two tiles and the agents can message each other through Pitwall's MCP server. Turn a link into a hand-off and one agent's result becomes the next one's task. Link a note to an agent and it becomes shared context on every prompt. "Review with a new agent" starts a reviewer on the same checkout.

**Portals between repos.** When one project spans two boards (say `api` and `web`), right-click an agent → **Open portal to ▸** the other board to start an agent there, in its own worktree of that repo, or to connect to an agent already on it. Agents can do it themselves with `open_portal`. The two agents message each other through the portal, a vortex on each tile shows where it leads, and clicking its badge jumps you through. Opening one never moves your view.

**Start sessions from your phone.** Start Remote Control on a board (File > Start Remote Control…, or `pitwall rc`) and Pitwall runs `claude remote-control` for the folder, with a QR code to pair your phone. Every session you start from the Claude app or claude.ai opens as a tile next to it: the conversation live, tool calls as they run, and approvals you can answer on the tile or in the Inbox.

**Everything around the agent.**
- **Diff tiles** follow a checkout live, with one click to open a PR.
- **Watch tiles** run tests, builds or deploys and turn red when they fail, and the failure can go straight back to the agent.
- **Pull request tiles** follow CI checks, reviews and comments through `gh`. With Auto-fix on, failing jobs (the relevant part of the log) and new review comments are sent to the linked agent.
- **Dev servers** restart when they crash, and the first local URL they print opens in a browser tile next to them.
- Notes, code, images and browser tiles for everything else.

**Organize the wall.** Boards per project, frames to group tiles (new tiles land inside them, collapse a frame to a strip that still shows who needs you), saved layouts (`⌃1`–`⌃9`), and search across the full history of every terminal on every board (`⌘F`, text or `/regex/`).

<p align="center"><img alt="Searching every terminal's history" src="docs/images/search.png" width="85%"></p>

<p align="center"><img alt="A whole board zoomed out: frames, agent cards, diff, tests and a dev server" src="docs/images/overview.png" width="85%"></p>

## Workspace settings and Harness

Right-click a workspace in the rail and choose **Workspace settings**. General controls its name, monogram, color, project folder and sidebar grouping. Existing chats keep their working folders. Agents lets you set Claude and Codex defaults separately. A chat override takes precedence over an agent override, followed by the workspace and app defaults. Chat permissions and per-chat limits apply in Harness. Git & commands sets the worktree defaults for each mode, branch prefix, starting branch and project commands. Use **Save changes** to apply the settings.

Open **Settings → MCP & tools** to see the servers configured for Claude Code and Codex. Select a folder and agent, then choose **Check servers**. The agent may start local commands and contact remote servers. **Sign in** uses the agent’s own login flow and checks its servers again. A server can be connected in one agent and need a sign-in in the other. To choose which servers a chat loads, use **Loadout → Integrations**.

A delegated chat follows its parent’s current permissions, including Auto across Claude and Codex. A child can keep a stricter setting. Read-only reviews always stay read-only. If you switch a parent to Auto while a Codex child is waiting for approval, Pitwall resumes the work in a new turn with the updated permissions.

In Harness, open the model picker to continue with another provider. Pitwall creates a linked chat in the same folder and includes a bounded excerpt of the previous conversation with the first message. The chat menu also offers a read-only second opinion. To compare implementations, type a draft and choose **Try both providers**. Each provider gets its own worktree starting from the configured base or HEAD. Uncommitted files stay in the original checkout.

Press ⌘N in Harness to write the first message, choose an agent, model, reasoning level and permissions, or attach files. Each workspace keeps its own unsent draft. Pitwall creates the chat and optional Git worktree when you send. Long conversations open at the latest turns. Scroll up to read earlier messages.

Click a draft image or the speech bubble on a sent image. Click a detail or drag around a region, type a comment, then press Return. Click a numbered pin to edit or delete its comment, or drag the pin to move it. **Attach feedback** puts a copy in the composer. When you send it, the agent gets the numbered image, your comments and their pixel coordinates. Reopen the copy to revise your comments. **Draw** also has a pen, highlighter, shapes, arrows and labels. The original image and previous messages stay intact.

Type `@` to reference a tracked file, quote a chat preview or delegate a task. The plus menu stashes prompts. Hold Option and Space to dictate on a Mac that supports on-device recognition for your language.

Click a subagent, background command or delegated chat to open it beside the chat that started it. Drag the divider, switch sides with F6, and press Esc to close the pane; its work carries on. Each chat remembers what was open beside it until you quit Pitwall. Requests are answered in the pane that shows them, and in a narrow window the two become tabs.

Open **Review changes** on an agent report to inspect its work beside the parent chat. Turn edits come from provider edit records. Uncommitted and Branch include shell edits and untracked files in that checkout. Select lines to collect feedback, then send it to the agent. Staging, committing, fast-forwarding the workspace and pushing a branch for a pull request each require confirmation. Pull requests use the GitHub CLI.

## Workflows

Choose **Workflows** or type `/workflow` followed by a saved name. Start with the build and review template, import agent handoffs from Code, or connect your own Claude, Codex, command and approval steps. Linked steps can run on success, on failure or whenever their dependencies finish. The template uses the workspace test command if configured and checks patch whitespace otherwise.

Check the folder and commands before starting a run. All steps share the workspace checkout. A command step runs directly on your Mac, and linked agents receive excerpts of earlier results. After restarting Pitwall, check **Latest run** and confirm any uncertain command outcomes before resuming. Stopping a run leaves its changes in place.

**Insights → Usage** shows reported cost, token totals, provider limits when available and live agent memory. Workflow activity recording and scheduled suggestions are optional. The activity counters stay local.

## Install

Pitwall needs **macOS 14 or later** on Apple silicon.

Download the latest `Pitwall-<version>.dmg` from [Releases](https://github.com/exception/pitwall/releases/latest), open it and drag Pitwall to Applications. Releases are signed and notarized.

Optional: **Pitwall › Install Command Line Tool…** adds `pitwall` to your PATH.

You'll want [Claude Code](https://docs.claude.com/en/docs/claude-code) (or Codex) installed. For pull request tiles, install and sign in to the [GitHub CLI](https://cli.github.com) (`gh auth login`). Pitwall passes its own `--settings` and `--mcp-config` to the agents it starts and doesn't change your Claude Code configuration. The only exception is a rule you choose to "always allow", which Claude Code saves itself.

## Keyboard

| | |
|---|---|
| `⌘N` | New agent (dispatch bar) |
| `⌘T` | New terminal |
| Double-click canvas | New tile picker: **A**gent, **T**erminal, **B**rowser, **N**ote, **F**ile, **D**iff, **W**atch, **P**ull request, Dev **S**erver, Frame (**G**) |
| `⌘I` | Inbox. `A` allow, `⇧A` always allow, `D` deny, `↩` go to |
| `⌘J` | Jump to the next agent that needs you |
| `⌘F` | Search every terminal |
| `⌘1`–`⌘9` | Switch board |
| `⌥⌘S`, `⌃1`–`⌃9` | Save / restore a layout |
| `⌘↩` / `⇧⌘F` | Center the focused tile / fill the window with it |
| `⌘0`, `⇧⌘0`, `⌘\` | Actual size, zoom to fit, overview |

## Command line and MCP

Everything you can do on the canvas, agents (and scripts) can do too.

```sh
pitwall agent "Fix the flaky login test" --worktree      # start an agent
pitwall agent "Try three approaches" --count 3          # fan out
pitwall watch --auto-send -- npm test                   # red when it fails; failures go to the calling agent
pitwall server -- npm run dev                           # restarts on crash, opens a browser tile
pitwall sso staging && ./deploy.sh                      # AWS SSO approved from your phone, then deploy
pitwall rc --worktree                                   # Remote Control: phone sessions open as tiles
pitwall pr                                              # follow this branch's pull request
pitwall search "/ECONNREFUSED|timeout/"                 # search every terminal's history
pitwall link <tile> <tile> --handoff                    # pipeline two agents
pitwall portal web "Add the /v2/orders checkout"        # an agent on another board, connected
pitwall portals                                         # this agent's portals
pitwall layout save "Review"                            # and: pitwall layout Review
pitwall help                                            # everything else
```

Agents started by Pitwall get an MCP server with tools for the canvas: `list_tiles`, `open_terminal`, `open`, `read_tile`, `set_status`, `list_links`, `send_message` / `read_messages` (to linked and portal-connected agents), `list_boards`, `open_portal` / `close_portal`, `watch_command`, `follow_pr`, `search_terminals` and `close_tile`.

## Build from source

```sh
scripts/bootstrap.sh     # once: pinned Ghostty (needs zig), web assets, Xcode project (xcodegen)
xcodebuild -project Pitwall.xcodeproj -scheme Pitwall -configuration Debug -derivedDataPath build/dd build
scripts/install.sh       # copy the build to /Applications
scripts/release.sh       # signed + notarized DMG (needs a Developer ID and a notarytool profile)
```

Tests:

```sh
xcodebuild -project Pitwall.xcodeproj -scheme Pitwall -derivedDataPath build/dd test   # unit tests
scripts/ui-test.sh                                                                      # end-to-end UI scenarios
```

UI scenarios drive a separate Pitwall instance (`PITWALL_HOME=build/ui-test/home`) with its own boards, sessions and preferences, so they never touch the copy you use. `scripts/demo.sh` stages the board in the screenshots above using real Claude Code agents on a throwaway repo.

| Path | What |
|---|---|
| `Pitwall/` | macOS app (AppKit + SwiftUI): canvas, tiles, Inbox, services |
| `CLI/` | `pitwall` helper: session service (pty + libghostty-vt mirror), attach client, hooks, MCP server, CLI |
| `Shared/` | Code shared by the app and helper |
| `scripts/` | Bootstrap, install, UI tests, demo |

## License

Pitwall is source-available under the [Functional Source License 1.1, MIT Future License](LICENSE.md) (FSL-1.1-MIT). You can read, run and modify it for any purpose except offering a competing product. Each version becomes MIT-licensed two years after its release.

Pitwall embeds [Ghostty](https://github.com/ghostty-org/ghostty) (MIT). Ghostty's shell-integration scripts, bundled with the terminal, carry their own licenses.
