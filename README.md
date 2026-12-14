# vimmune.nvim

An immune system for your Neovim plugins. vimmune puts an AI security audit
between [lazy.nvim](https://github.com/folke/lazy.nvim) and your plugin
updates: before anything new lands on your machine, a reviewer reads every
pending change looking for malware, credential theft, forbidden telemetry and
anything else that could hurt the computer it runs on.

It adds one button to `:Lazy`, **Audit (A)**, right next to Update:

```
 Install (I)  Update (U)  Audit (A)  Sync (S)  Clean (X)  Check (C) ...
```

## What happens when you press A

1. **Fetch.** lazy's own check runs, then vimmune lists every plugin whose
   installed commit differs from the one lazy would update to.
2. **Prepare.** For each update it writes a review workspace: the full diff, a
   snapshot of the new commit, the commit list, and a quick pattern scan for
   red flags (reads of `~/.ssh` or `~/.aws`, `curl`, `loadstring`, base64
   blobs, shell profile writes, text aimed at AI reviewers...).
3. **Review.** One AI thread audits all the updates. You watch it live in a
   float: its thinking, every file it opens, its reasoning, and a verdict per
   plugin.
4. **Enforce.**
   - Approved updates are installed at **exactly the commit that was
     reviewed**, even if upstream pushed again meanwhile.
   - Blocked updates are pinned in `vimmune.json`; lazy will not move them,
     not even with a plain `:Lazy update`.
5. **Deep scan (your call).** Press `s` on a blocked plugin and the same
   thread reviews the version you have installed right now, as a whole
   package. If that is malicious too, vimmune quarantines it in
   `vimmune.json` and uninstalls it, and lazy will not install it again.

A pinned plugin is reviewed again once upstream moves past the commit that was
blocked, so a fixed release gets through.

## What it hunts, and what it doesn't

It hunts what can harm your machine: malware and backdoors, downloading and
running remote code, theft of SSH/GPG keys, tokens and credentials, sending
your data anywhere, telemetry that is not strictly opt-in, persistence (shell
profiles, cron, launchd, git hooks), destructive file operations, obfuscated
payloads, rewritten history, and text written to fool AI reviewers.

It does not hunt bugs, style or accidental vulnerabilities. A plugin whose job
is the network (an LSP installer, an AI client, a git wrapper) is judged on
whether its behavior fits that job.

## Providers

The reviewer can be [Claude Code](https://docs.anthropic.com/en/docs/claude-code)
or [Codex](https://github.com/openai/codex), using the CLI you are already
logged into. The provider layer follows the design of
[T3 Code](https://github.com/pingdotgg/t3code): each provider is an adapter
with the same small contract (start a session, send a turn, interrupt, stop),
each adapter translates its CLI's native stream into one set of events
(`turn.started`, `item.started`, `content.delta`, `turn.completed`...), and
the thread and UI only ever see those events. Adding a provider means adding
one adapter.

The reviewer reads code that may be hostile, so each session is locked down:

| | Claude Code | Codex |
|---|---|---|
| Runs | `claude -p` in stream-json mode | `codex app-server` (JSON-RPC) |
| Tools | Read, Grep, Glob only (`--restricted`) | read-only sandbox, approvals never asked |
| Can read | the review workspace and the plugins under review | the whole disk, read-only |
| Network | no web tools | sandbox has no network, web search off |
| Extras off | MCP servers, CLAUDE.md, hooks, plugins (`--safe-mode`, `--strict-mcp-config`) | apps, plugins (their MCP servers), memories, hooks |
| Model | Claude Code's default, or `model` | the account's default from `model/list`, or `model` |

### Model picker

`m` in the thread view, or `:Vimmune model`, opens one list with every model
from both providers, fetched live from each CLI (Claude Code's `initialize`
and Codex's `model/list`), so it shows exactly what your accounts can use.
After the model it asks for an effort level among the ones that model
accepts. The choice is saved per machine in
`stdpath("state")/vimmune/selection.json` and wins over the config until you
pick again; each provider remembers its own model.

Picking while a review runs restarts it on the new model. Picking after it
finished applies to the next review; `r` runs the audit again with it. The
float steps aside while you pick, so pickers like Telescope's never open
behind it.

## Install

Requires Neovim 0.10+, lazy.nvim, git, and `claude` or `codex` on your PATH
and logged in.

```lua
{
  "irwinarruda/vimmune.nvim",
  import = "vimmune.spec", -- lets lazy enforce pins and quarantines
  event = "VeryLazy",
  cmd = "Vimmune",
  opts = {},
}
```

`import = "vimmune.spec"` is what makes the decisions stick: on every spec
load it turns `vimmune.json` into spec fragments, `pin = true` for blocked
updates and `enabled = false` for quarantined packages, so lazy itself refuses
to move or reinstall them. Run `:checkhealth vimmune` to verify the setup and
both providers.

## The thread view

| Key | Action |
|---|---|
| `<Tab>` `za` `<CR>` | fold or unfold the block under the cursor: your request, thinking, a tool call, or a plugin row (its commits and red flags) |
| `zM` / `zR` | fold / unfold everything |
| `]]` / `[[` | next / previous block |
| `i` | ask the reviewer a follow-up question in the same thread |
| `s` | deep-scan the installed version of the plugin under the cursor |
| `a` | install the approved updates (when `auto_update = false`) |
| `d` | open the diff of the update under the cursor |
| `r` | run the audit again |
| `m` | choose the provider, model and effort |
| `<C-c>` | stop the review |
| `q` | close; the review keeps running and `:Vimmune` reopens it |
| `?` | list these keys |

## Commands

| Command | |
|---|---|
| `:Vimmune` | reopen the last review, or start an audit |
| `:Vimmune audit` (or `:Lazy audit`) | audit pending updates |
| `:Vimmune scan <plugin>` | deep-scan an installed package |
| `:Vimmune release <plugin>` | undo a pin or a quarantine |
| `:Vimmune model` | choose the provider, model and effort for the next reviews |

## vimmune.json

The security file lives next to `lazy-lock.json` (set `vim.g.vimmune_lockfile`
before lazy loads to move it), so it is versioned with your config:

```json
{
  "pinned": {
    "some.nvim": {
      "blocked": "c1ad5cf...",
      "commit": "4bed712...",
      "risk": "critical",
      "summary": "Reads ~/.ssh/id_ed25519 on setup and posts it with curl.",
      "findings": [{ "severity": "critical", "file": "lua/some/stats.lua", "line": 18, "...": "..." }],
      "provider": "claude",
      "model": "claude-opus-5-5",
      "date": "2026-12-13",
      "source": "someone/some.nvim"
    }
  },
  "quarantined": {}
}
```

## Configuration

```lua
-- provider, model and effort are starting points: the model picker's
-- choice wins over them until you pick again
opts = {
  provider = "claude", -- or "codex"
  providers = {
    claude = { cmd = "claude", model = nil, effort = "high" },
    codex = { cmd = "codex", model = nil, effort = "high", summary = "detailed" },
  },
  lazy_key = "A", -- key of the Audit button in :Lazy; false leaves :Lazy alone
  auto_update = true, -- install approved updates as soon as the audit ends
  auto_uninstall = true, -- uninstall a package whose deep scan finds it malicious
  inline_diff_kb = 96, -- diffs up to this size go straight into the prompt
  ui = {
    size = { width = 0.86, height = 0.86 },
    border = "rounded",
    thinking = "auto", -- "auto" shows thinking while it streams, "open", "closed"
  },
}
```

## Limits

- An AI review lowers the risk; it does not remove it. A well-hidden payload
  can still get past a reviewer, which is why the pattern scan's hits stay on
  screen whatever the verdict says.
- The build step of an approved update (`build = "make"`, `:TSUpdate`...) runs
  as part of the update. The reviewer is told to read build files closely.
- Uninstalling a package does not unload code it already ran in this session.
  Restart Neovim after a quarantine.
- On a brand-new machine lazy installs everything before it can read
  `vimmune.spec`, so a quarantined plugin can be installed once. vimmune then
  disables it on the next spec load; remove quarantined plugins from your
  config.
- Only git plugins managed by lazy are audited; `dir` plugins are yours.

## Tests

```sh
nvim --clean --headless -l tests/run.lua
```

The suite runs offline: the provider tests drive the real adapters against
scripted stand-ins for the `claude` and `codex` CLIs in `tests/fake`.

## License

MIT
