# keycoach.nvim

[![CI](https://github.com/ActualLearner/keycoach.nvim/actions/workflows/ci.yml/badge.svg)](https://github.com/ActualLearner/keycoach.nvim/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/tag/ActualLearner/keycoach.nvim?label=release)](https://github.com/ActualLearner/keycoach.nvim/releases)
[![License](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Local-first workflow coaching for Neovim.

![KeyCoach demo: quiet observation, recommendation card, one-keystroke apply](assets/demo.gif)

Type `:nohlsearch` or `:bprevious` day after day and never build the muscle
memory for a faster way? KeyCoach quietly watches how you edit, notices what you
repeat, and suggests a keymapping that fits your setup: one you already have but keep forgetting,
or a conflict-free new one, applied with a single keystroke.

Everything runs on your machine. KeyCoach discards content-bearing input
and shows only patterns with evidence across multiple sessions.

## What it does

- Finds frequently invoked commands and actions that already have a mapping.
- Proposes mappings for high-frequency actions that do not have one.
- Recognizes repeated action pairs and verbose native motions. Sequence
  suggestions are informational, not automatically installed.
- Checks global, mode-specific, plugin, and loaded buffer-local mappings before
  proposing a key.
- Learns leader and prefix conventions from the effective mapping inventory.
- Lets you apply, regenerate, snooze, or exclude a recommendation.
- Tracks whether an accepted recommendation becomes part of normal work.

There are no tutorials, exercises, accounts, cloud services, or required
runtime dependencies.

## How it compares

| | KeyCoach | hardtime.nvim | which-key.nvim | precognition.nvim |
| --- | --- | --- | --- | --- |
| Watches what you actually use | ✅ across sessions | ✅ key repeats | ❌ | ❌ |
| Suggests new mappings for your habits | ✅ conflict-free | ❌ (blocks + hints) | ❌ (browses existing) | ❌ (shows motions live) |
| Reminds you of mappings you forgot | ✅ | ❌ | ❌ | ❌ |
| Persists evidence over time | ✅ 30 days of detail plus aggregates | ✅ local log | ❌ | ❌ |
| Works offline, fully local | ✅ | ✅ | ✅ | ✅ |
| Never blocks your keys | ✅ pull-first dashboard | ⚠️ blocks repeats | ✅ | ✅ |

## Privacy

All analysis happens locally. Observations never contain inserted text, command
or search arguments, register contents, file contents, paths, or project names.
There is no account, cloud service, or telemetry endpoint.

KeyCoach can record exact Normal, Visual and Operator-pending keys. It skips
Select-mode replacement input. Content-bearing modes yield categories rather
than text. Commands with arguments or a bang do not count toward shortcut
suggestions. The weekly report can still show the command name, but KeyCoach
discards the arguments. For example, `:write` counts and `:write!` does not.

Under `stdpath("data")/keycoach/`, `checkpoint.json` holds evidence and
feedback. `settings.json` holds the tracking preference and mappings file
location. `:KeyCoachClear` deletes evidence and feedback after confirmation.
It keeps settings and mappings. `:KeyCoachPause` stops observation immediately.

## Requirements

- Neovim 0.10 or newer

KeyCoach uses public Neovim APIs and has no dependency on a specific
distribution or plugin manager.

## Installation

### lazy.nvim and LazyVim

```lua
{ "ActualLearner/keycoach.nvim" }
```

That is the whole setup. Tracking starts by default, as described in
[Privacy](#privacy). `:KeyCoachPause` stops it at any time, and
`:checkhealth keycoach` verifies your setup.

### packer.nvim

```lua
use({ "ActualLearner/keycoach.nvim" })
```

### vim-plug

```vim
Plug 'ActualLearner/keycoach.nvim'
```

Pass options only if you want to override defaults (see Configuration).
Pass `enabled = false` to start disabled.

Accepted mappings are appended as readable `vim.keymap.set` statements to
the chosen file, and KeyCoach loads that file itself: an applied mapping is
active immediately and on every later start. You never wire the file into
your config by hand.

## Usage

| Command | Purpose |
| --- | --- |
| `:KeyCoach` | Open ranked recommendations |
| `:KeyCoachEnable` | Turn tracking on (clears a stored refusal) |
| `:KeyCoachPause` | Pause observation immediately |
| `:KeyCoachResume` | Resume observation |
| `:KeyCoachStatus` | Show tracking and recommendation status |
| `:KeyCoachMappings` | Open the selected mappings file |
| `:KeyCoachUndo [lhs]` | Comment out a KeyCoach-added mapping (default: the last one) |
| `:KeyCoachReport` | Weekly digest of observed actions, adopted mappings, exclusions |
| `:KeyCoachData` | Inspect, export, or manage local data |
| `:KeyCoachClear` | Delete evidence and feedback, keeping settings and mappings |

Run `:checkhealth keycoach` to check data directory permissions, mappings
file writability, and current tracking status.

The dashboard is pull-first: KeyCoach does not interrupt active editing with
recommendation popups.

### Statusline

`require("keycoach").statusline()` returns a compact status string. For
lualine.nvim:

```lua
require("lualine").setup({
  sections = {
    lualine_x = {
      { require("keycoach").statusline },
    },
  },
})
```

## Configuration

<details>
<summary>Full default options</summary>

```lua
require("keycoach").setup({
  mapping_file = vim.fn.stdpath("config") .. "/lua/keycoach_mappings.lua",
  enabled = nil,
  retention_days = 30,
  session_idle_minutes = 30,
})
```

</details>

```lua
require("keycoach").setup({
  -- Uses the saved location or this default when omitted.
  mapping_file = vim.fn.stdpath("config") .. "/lua/keycoach_mappings.lua",

  -- `nil` tracks by default (honoring a stored refusal); false disables.
  enabled = nil,

  -- Detailed normalized observations expire after this many days.
  retention_days = 30,

  -- Consecutive inactivity that starts a new evidence session.
  session_idle_minutes = 30,
})
```

Accepted mappings are appended as readable `vim.keymap.set(...)` statements.
Only `:KeyCoachUndo` edits an existing line. It comments out a matching
KeyCoach statement; restart Neovim to release the key.

## FAQ

**Is this a keylogger?**
KeyCoach keeps ordered, timestamped action records, including eligible keys,
mode, filetype and buffer kind, for 30 days by default. Aggregate evidence
can last longer. See [Privacy](#privacy) for what it excludes.

**Does it send anything anywhere?**
No. There is no network code in the plugin. Everything lives in two JSON
files under `stdpath("data")/keycoach/`.

**How do I turn it off?**
`:KeyCoachPause` stops observation immediately (evidence is kept);
`enabled = false` in `setup()` starts it disabled;
`:KeyCoachClear` deletes evidence without stopping tracking.

**Why did a recommendation disappear after I applied it?**
Applying hides the card immediately. If the original action continues across
sessions without the new mapping, the card can return. Once the mapping is
adopted, the card stays retired.

**Where do applied mappings go?**
Into one readable Lua file you chose during setup (by default
`stdpath("config")/lua/keycoach_mappings.lua`), as plain
`vim.keymap.set(...)` lines. KeyCoach loads that file itself, with no config
wiring needed. `:KeyCoachUndo` comments out the last one if you change
your mind.

## Data controls

Use `:KeyCoachData` to inspect or export the saved checkpoint, restore an
exclusion, or delete evidence and feedback.

## Development

StyLua is required for `make lint`.

```sh
make test
make check
make lint
```

Tests run headlessly in Neovim without a third-party test framework. The
recommendation engine is deterministic and exercised through portable fixture
shapes so later editor adapters can reproduce its behavior.

## Documentation

- [Product specification](docs/product-spec.md): audience, product loop,
  capture boundary, and V1 scope
- [Recommendation engine design](docs/design/recommendation-engine.md):
  engine interface, reliability rationale, and invariants
- [QA checklist](docs/qa-checklist.md): the "done enough" bar for the
  v1.0.0 release
- [Architecture decision records](docs/adr/): why observation is local-only,
  why Neovim comes first, why config writes are append-only, and why the
  engine is one atomic call
- [Roadmap](docs/roadmap.md): deferred ideas and future platforms
- [Domain language](CONTEXT.md): canonical terminology

## License

[MIT](LICENSE)
