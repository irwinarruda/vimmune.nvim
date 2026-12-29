# vimmune.nvim

An immune system for your Neovim plugins. vimmune puts an AI security audit
between [lazy.nvim](https://github.com/folke/lazy.nvim) and your plugin
updates: before anything new lands on your machine, a reviewer reads every
pending change looking for malware, credential theft, forbidden telemetry and
anything else that could hurt the computer it runs on.

You stay in `:Lazy`. Open it, and vimmune audits the updates it shows; press
`U`, and only what passed goes in:

```
 Install (I)  Update (U)  󰒘 Vimmune (V)  Sync (S)  Clean (X)  Check (C) ...

 Total: 52 plugins  󰒘 3/4 updates audited · 1 blocked

 Updates (4)
   ● evil.nvim 󰻌  blocked · critical   ■ updates available
   ● tidy.nvim 󰕥  passed               ■ updates available
   ● trouble.nvim 󰕥  passed            ■ updates available
   ● which-key.nvim ⠧  auditing        ■ updates available
```

## In :Lazy

- **It runs by itself.** Opening `:Lazy` is enough to start the audits. If
  lazy's own update checker is off, vimmune checks for updates first, once per
  session. The light on the Vimmune tab spins while it works, then shows the
  outcome: green when everything passed, red when something is blocked.
- **Shields.** Every update shows where it stands: queued, auditing, passed,
  blocked, or failed. The shield stays on a plugin after the update, for as
  long as the installed commit is the one that was audited.
- **Update waits.** `U`, `u`, `S` and `:Lazy update` look locked while an
  audit is missing. Press one anyway and vimmune asks: update what passes when
  the audits end, update what passed already, or (on its own key, `!`) update
  without the audit.
- **Exact commits.** An approved update is installed at **exactly the commit
  that was audited**, even if upstream pushed again meanwhile.
- **Blocks stick.** A blocked update is pinned in `vimmune.json` and lazy
  will not move it. It is audited again once upstream moves past it.
- **Vimmune (V)** opens vimmune on the plugin under the cursor, for the details.

If you update with `!` and the audit blocks something later, vimmune tells
you, and `X` puts the previous version back.

## In vimmune

`V` in `:Lazy`, or `:Vimmune`. One list holds the pending updates on top and
every other installed plugin below. From there you can audit one update, one
whole package, or a selection of them, and open any audit: live while it
runs, or months later from **History**. It shows what the
reviewer read, thought and concluded, and you can ask it follow-up questions.

| Key | |
|---|---|
| `<CR>` | open the audit |
| `<Tab>` | unfold the verdict in place |
| `a` | audit: the update if there is one, else the whole package |
| `s` | audit the installed version |
| `A` | audit every update without a verdict |
| `u` / `U` | update this one / everything, under the same rules as `:Lazy` |
| `<Space>`, `V`, `*` | select one, a range, or the section; `a`, `s` and `u` act on it |
| `R` | release a blocked or quarantined plugin |
| `X` | uninstall a malicious package, or undo a blocked update |
| `<C-c>` | stop the audit |
| `d` | open the diff |
| `C` | check for updates |
| `m` | pick the model |
| `1` / `2` | plugins / history |
| `?` | all keys |

In an open audit: `i` asks a question, `r` audits again, `<Tab>` folds a block,
`]]` and `[[` jump between blocks, `q` goes back.

## How an audit works

Each plugin gets its own reviewer, three at a time. vimmune writes a workspace
with the full diff, a snapshot of the new commit exactly as lazy will write it
to disk (submodules included for both) and a quick pattern scan for
red flags (reads of `~/.ssh` or `~/.aws`, `curl`, `loadstring`, base64 blobs,
shell profile writes, text aimed at AI reviewers...), and the reviewer reads
from there. If any of that can't be collected, the audit fails. The one
exception is a submodule whose new commit is not on this machine: the reviewer
is told, and blocks unless nothing in the plugin can load it. No verdict
means nothing changes: passing is the only way in. The verdict has to carry a
tag made up for that one audit, so code can't bring its own.

A whole-package audit reads everything that is installed instead of a diff. If
it finds malware, the plugin is quarantined in `vimmune.json` and uninstalled,
and lazy will not install it again. When you audit several packages at once,
vimmune only marks them and leaves the uninstall to you (`X`).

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

The reviewer runs on a CLI you are already logged into:
[Claude Code](https://docs.anthropic.com/en/docs/claude-code) (`claude`),
[Codex](https://github.com/openai/codex) (`codex`) or Antigravity (`agy`).
vimmune never asks for a login of its own. The provider layer follows the
design of [T3 Code](https://github.com/pingdotgg/t3code): each provider is an
adapter with the same small contract that turns its CLI's stream into one set
of events. Adding a provider means an adapter, its place in the registry
(`provider/init.lua`) and its defaults in the config.

The reviewer reads code that may be hostile, so each session is locked down:

| | Claude Code | Codex | Antigravity |
|---|---|---|---|
| Runs | `claude -p` in stream-json mode | `codex app-server` (JSON-RPC) | `agy` in stream-json mode |
| Tools | Read, Grep, Glob only (`--restricted`) | read-only sandbox, approvals never asked | `read_file` only, through a custom agent; everything else also denied by rule |
| Can read | the workspace and the plugin | the whole disk, read-only | the workspace, the plugin, and the temp folder |
| Network | no web tools | sandbox has no network, web search off | no web tools |
| Extras off | MCP servers, CLAUDE.md, hooks, plugins | apps, plugins (their MCP servers), memories, hooks | default agent components, slash commands, MCP |

### Model picker

`m`, or `:Vimmune model`. Providers on the left with your favorites first,
models in the middle, reasoning effort on the right. The models come live from
each CLI, so you see what your accounts can use.

| Key | |
|---|---|
| `j` `k`, `1`-`9` | move, or pick by number |
| `<Tab>` | next provider |
| `h` `l` | between models and reasoning |
| type | search every provider (`/` or `i` for an empty search) |
| `*` | star a model |
| `<CR>` | use it |

The choice applies to the next audits (a running one keeps its model), is
saved per machine in `stdpath("state")/vimmune/selection.json`, and wins over
the config until you pick again.

## Install

Requires Neovim 0.10+, lazy.nvim, git, a Nerd Font for the shields, and
`claude`, `codex` or `agy` on your PATH and logged in.

```lua
{
  "irwinarruda/vimmune.nvim",
  import = "vimmune.spec", -- lets lazy enforce pins and quarantines
  lazy = false, -- in place before anything can update, e.g. on VimEnter
  opts = {},
}
```

`import = "vimmune.spec"` is what makes the decisions stick: on every spec
load it turns `vimmune.json` into spec fragments, `pin = true` for blocked
updates and `enabled = false` for quarantined packages, so lazy itself refuses
to move or reinstall them. Run `:checkhealth vimmune` to verify the setup and
the providers.

## Commands

| Command | |
|---|---|
| `:Vimmune` | open vimmune |
| `:Vimmune audit [plugin]` | fetch, then audit pending updates (all, or the ones named) |
| `:Vimmune scan <plugin>` | audit a whole installed package |
| `:Vimmune history` | past audits |
| `:Vimmune release <plugin>` | undo a block or a quarantine |
| `:Vimmune model` | pick the model for the next audits |
| `:Lazy vimmune [plugin]` | the Vimmune tab, or audit the updates named |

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
  "quarantined": {},
  "allowed": {}
}
```

`allowed` remembers the blocked commits you released by hand. The audits
themselves stay on this machine, in `stdpath("state")/vimmune/history` (the
last 300).

## Configuration

```lua
-- provider, model and effort are starting points: the model picker's
-- choice wins over them until you pick again
opts = {
  provider = "claude", -- or "codex", "agy"
  providers = {
    claude = { cmd = "claude", model = nil, effort = "high" },
    codex = { cmd = "codex", model = nil, effort = "high", summary = "detailed" },
    agy = { cmd = "agy", model = nil, effort = nil },
  },
  guard = true, -- shields in :Lazy, and updates that wait for their audit
  auto_audit = true, -- audit what :Lazy shows as pending; false waits for you to ask
  parallel = 3, -- audits running at the same time
  lazy_key = "V", -- key of the Vimmune tab in :Lazy; false adds no tab
  auto_update = false, -- install what passes when `:Vimmune audit` ends
  auto_uninstall = true, -- uninstall the package you scanned if it is malicious
  inline_diff_kb = 96, -- diffs up to this size go straight into the prompt
  ui = {
    size = { width = 0.86, height = 0.86 },
    border = "rounded",
    thinking = "auto", -- "auto" shows thinking while it streams, "open", "closed"
    -- no Nerd Font? any one-cell text works
    icons = { shield = "󰒘", ok = "󰕥", open = "󰒙", released = "󰢏", alert = "󰻌", wait = "◌", failed = "✗" },
  },
}
```

`User VimmuneStatus` fires whenever an audit starts, ends or changes a
verdict, for statuslines and the like.

## Limits

- An AI review lowers the risk; it does not remove it. A well-hidden payload
  can still get past a reviewer, which is why the pattern scan's hits stay on
  screen whatever the verdict says.
- Audits use your CLI's quota, and with `auto_audit` they start when `:Lazy`
  shows pending updates. A commit is only audited once.
- Only updates wait. First installs (a plugin whose `url` you change is one
  too) and `:Lazy restore` go through without an audit, and so do headless
  runs (`nvim --headless "+Lazy! update"`), which cannot answer a question;
  blocks already in `vimmune.json` still hold there.
- `require("lazy").update({ wait = true })` returns before the updates are in:
  it can't wait for your answer.
- `agy` keeps every conversation in its own history, and always lets its
  reviewer read the temp folder.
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
nvim --clean --headless -l tests/run.lua # the parts
nvim --clean --headless -l tests/e2e.lua # the whole flow in the real lazy.nvim
```

Both run offline: the adapters talk to scripted stand-ins for the CLIs in
`tests/fake`, and the second one updates throwaway plugins from local
repositories, in a sandbox, with a copy of your lazy.nvim.

## License

MIT
