# emeth.nvim

[![CI](https://github.com/hador/emeth.nvim/actions/workflows/ci.yml/badge.svg)](https://github.com/hador/emeth.nvim/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Neovim](https://img.shields.io/badge/Neovim-%E2%89%A5%200.13-green.svg)](https://neovim.io)

AI chat sidebar for Neovim, powered by [ACP](https://agentclientprotocol.com).

"Emeth" (אמת, *truth*) is the word inscribed on a golem's forehead to animate it — erase the א and you get מת (*death*), returning it to clay.

![emeth.nvim screenshot](assets/2026-03-11-07-48-29.png)

## Table of Contents

- [Features](#features)
- [Requirements](#requirements)
- [Installation](#installation)
- [Configuration](#configuration)
- [Usage](#usage)
- [Statusline](#statusline)
- [Adding a Provider](#adding-a-provider)
- [Health](#health)
- [Similar Projects](#similar-projects)
- [Contributing](#contributing)
- [License](#license)

## Features

- Chat sidebar with result + input split
- Markdown rendering with treesitter highlighting
- Tool call visualization with box-drawing, inline diffs, status glyphs
- Thinking/reasoning blocks
- Subagent cards: each subagent's tool calls fold under one card showing its
  state, launch prompt and progress; `C` cancels just that subagent
- The agent can ask you questions, answered inline without stealing focus
- Steering: redirect a running turn instead of cancelling it
- Winbar with spinner, context usage %, compaction indicator
- File context as `@path[:Lstart-Lend]` mentions in the prompt, sent with that prompt only (`@` opens a picker)
- Prompt templates via `/prompts` (local `.md` files from `prompt_dirs`)
- Agent config options (model, mode, effort, …) as `/model`-style slash commands
- Session history: list, load, resume, fork; rewind to a past message (kiro-cli)
- Provider switching on the fly (`:Emeth <provider>`)
- Send visual selections to chat
- Configurable layout, keymaps, icons

## Requirements

- Neovim ≥ 0.13
- At least one ACP-compatible agent CLI (claude-code, gemini-cli, goose, codex, kiro-cli, opencode, rovo, openclaw)
- Optional: [snacks.nvim] — not required, but recommended. emeth drives its picker directly when present, which unlocks a lot: the session-history picker (`:EmethHistory`) becomes wide and columned with a preview pane, validity badges, a footer hint bar, and per-row actions (rename / forget / delete / sync). Other `vim.ui.select` prompts also pick up snacks' styling. Without it everything still works — pickers fall back to plain `vim.ui.select` (resume only).

For [Rovo CLI](https://community.atlassian.com/forums/discussion/3315222/introducing-rovo-cli-beta), run `rovo login` in a terminal before opening `:Emeth rovo`.

## Installation

### [lazy.nvim](https://github.com/folke/lazy.nvim)

Minimal:

```lua
{
  "hador/emeth.nvim",
  cmd = { "Emeth", "EmethToggle", "EmethHistory" },
  keys = {
    { "<leader>ee", "<cmd>Emeth<cr>" },
    { "<leader>et", "<cmd>EmethToggle<cr>" },
    { "<leader>eh", "<cmd>EmethHistory<cr>" },
    { "<leader>es", function() require("emeth").send_selection() end, mode = "v" },
  },
  opts = {
    default_provider = "kiro-cli",
  },
}
```

Full example:

```lua
{
  "hador/emeth.nvim",
  cmd = { "Emeth", "EmethClose", "EmethToggle", "EmethHistory" },
  keys = {
    { "<leader>ee", "<cmd>Emeth<cr>", desc = "Emeth: open chat" },
    { "<leader>et", "<cmd>EmethToggle<cr>", desc = "Emeth: toggle" },
    { "<leader>eh", "<cmd>EmethHistory<cr>", desc = "Emeth: history" },
    { "<leader>es", function() require("emeth").send_selection() end, mode = "v", desc = "Emeth: send selection" },
  },
  opts = {
    default_provider = "kiro-cli",
    resume_last_session = true,
    slow_connect_ms = 10000, -- nudge if a connect takes this long (0 disables)
    prompt_dirs = { "~/.config/prompts" },
    sidebar = {
      position = "right",
      width = 50,
      input_height = 8,
    },
    acp = {
      providers = {
        ["kiro-cli"]    = { command = "kiro-cli", args = { "acp", "--agent-engine=v3", "--auth-method=cli" } },
        ["gemini-cli"]  = { command = "gemini", args = { "--acp" } },
        ["claude-code"] = { command = "npx", args = { "-y", "@agentclientprotocol/claude-agent-acp" } },
      },
    },
  },
}
```

## Configuration

Default values:

```lua
require("emeth").setup({
  sidebar = {
    position = "right",  -- "right" | "left" | "top" | "bottom"
    width = 40,          -- columns (or % of screen for bottom)
    input_height = 8,    -- lines
  },
  mappings = {
    submit = { insert = "<C-s>", normal = "<CR>" },
    close = { normal = "q" },             -- hide the sidebar (session keeps running)
    switch_window = { normal = { "<Tab>", "<S-Tab>" }, insert = { "<Tab>", "<S-Tab>" } },
    open_file = { normal = { "gf", "gd" } },   -- open the path under the cursor next door
    open_url = { normal = "gx" },              -- open the URL under the cursor (copies it where no browser can)
    zoom = { normal = "<leader>ez" },          -- grow the sidebar to fill the screen and back
    expand_paste = { normal = { "za", "zo" } }, -- unfold a folded paste in the input
  },
  icons = {
    thinking = "🤔 ",
    tool_generating = "⏳",
    tool_succeeded = "✓",
    tool_failed = "✗",
    tool_backgrounded = "↗", -- returned at once; still running in the background
  },
  default_provider = nil,       -- nil: :Emeth asks which provider to use
  resume_last_session = false,  -- auto-resume last session on open
  prompt_dirs = {},             -- e.g. { "~/.config/prompts", ".prompts" }
  prompt_edit_before_send = true, -- paste prompt into input for editing; false = send immediately
  fold_pasted_text = true,      -- collapse large pastes to one placeholder line
  paste_fold_min_lines = 10,    -- ...pastes of at least this many lines
  paste_fold_min_chars = 1000,  -- ...or this many characters
  show_title = true,            -- the centered "✦ אמת" winbar title
  slow_connect_ms = 10000,      -- nudge when a connect takes this long (0 disables)
  sync_remote_sessions = true,  -- after connect/resume, pull the agent's own session
                                -- list into the index (never spawns an agent)
  tool_header_max_chars = 100,  -- clamp a collapsed tool row's header (K shows the rest)
  diff_collapse_lines = 30,     -- diffs longer than this start folded behind K
  thinking_collapse_lines = 16, -- thoughts longer than this start folded behind K
  timestamps = {                -- times in the transcript (see "Times" below)
    enabled = true,
    format = "%H:%M",           -- os.date format
    day_format = "%a %d %b",    -- the divider at each new day
    gap_minutes = 5,            -- an agent message after this much quiet shows its time
  },
  claude_code = {
    extra_args = nil,           -- CLI flags for claude, e.g. { agent = "my-agent" } (see below)
  },
  kiro_cli = {
    mode = nil,                 -- default mode/agent for new kiro sessions (see below)
    rewind_key = "R",           -- result-buffer rewind key on a user message; false disables
  },
  openclaw = {
    agent = "main",             -- Gateway agent named in session keys (see "openclaw" below)
  },
  acp = {
    debug = false,               -- per-session logs in stdpath("state")/emeth/logs/
    auto_approve_tools = false, -- auto-approve tool permission requests
    providers = {
      ["claude-code"] = { command = "npx", args = { "-y", "@agentclientprotocol/claude-agent-acp" } },
      ["gemini-cli"]  = { command = "gemini", args = { "--acp" } },
      ["goose"]       = { command = "goose", args = { "acp" } },
      ["codex"]       = { command = "npx", args = { "-y", "@zed-industries/codex-acp" } },
      ["kiro-cli"]    = { command = "kiro-cli", args = { "acp", "--agent-engine=v3", "--auth-method=cli" } },
      ["opencode"]    = { command = "opencode", args = { "acp" } },
      ["rovo"]        = { command = "rovo", args = { "acp" } },
      ["openclaw"]    = { command = "openclaw", args = { "acp", "--no-prefix-cwd" } },
    },
  },
})
```

Per-provider options, besides `command`, `args`, `env` and `pass_env`:

| Option | Effect |
|--------|--------|
| `auto_approve_tools` | overrides the global `acp.auto_approve_tools` for this provider |
| `expand_tools` | tool rows that start expanded: Lua patterns matched against the title, e.g. `{ "^Pass[ %d]* ·" }`, or a predicate `function(tool_call) return ... end`. Only the starting state; you can still fold them |
| `remote` | the agent runs on another host: its paths are not opened locally |
| `map_path` | `function(path, ctx)` returning where an agent's path opens (a URI, `false` for not openable, `nil` for the default) |
| `unloadable` | `function(err)` saying whether a failed load's error is definitive: the index entry is evicted only when it returns `true` (connect failures never evict). Without one, any failed load evicts |
| `integration` | name of another module under `emeth.integrations` to load as this provider's extension — the same hook contract as a provider-named module. Wins over the provider-name lookup; for a provider whose wire behaviour an existing extension already speaks (a sidecar relaying the same bridge frames, say). Must be identifier-shaped; a missing or failed module warns once and runs generic |

> **kiro-cli** must run its **v3** (Kiro Agent Server) engine — these are the
> default args emeth ships, so you only need them if you override the provider.
> See [kiro-cli (v3)](#kiro-cli-v3) below for agent selection and gotchas.

## Usage

### Commands

| Command | Description |
|---------|-------------|
| `:Emeth [provider]` | Open sidebar and connect (switch provider if different) |
| `:EmethNew [provider]` | Open with a fresh session, skipping `resume_last_session` |
| `:EmethToggle` | Toggle sidebar |
| `:EmethZoom` | Grow the sidebar to fill the screen, and back |
| `:EmethClose` | Close sidebar and disconnect |
| `:EmethHistory` | Pick and resume a previous session, from any directory |

To cancel a running request (or abort a stuck connection), press `<C-c>` in either chat window.

### Lua API

| Function | Description |
|----------|-------------|
| `require("emeth").open(provider?, { fresh? })` | Open/focus sidebar, optionally switch provider; `fresh = true` skips resume |
| `require("emeth").close()` | Close sidebar and disconnect |
| `require("emeth").toggle(provider?)` | Toggle sidebar |
| `require("emeth").zoom()` | Toggle sidebar zoom |
| `require("emeth").history()` | Pick and resume a previous session |
| `require("emeth").resume(id, provider?, opts?)` | Resume a session by id (in its recorded provider); `opts.on_done(err)` fires when the lifecycle settles |
| `require("emeth").cancel()` | Cancel current AI request (or abort a stuck connection) |
| `require("emeth").send_selection()` | Paste the visual selection into the input as a fenced block headed `@path:Lstart-Lend` |

### Provider switching

Switch providers on the fly without closing the sidebar:

```vim
:Emeth kiro-cli     " connect to kiro
:Emeth gemini-cli   " disconnect kiro, connect to gemini
:Emeth              " focus sidebar (no switch)
```

When switching, the chat clears and a fresh session starts. If `resume_last_session` is set, the last session for the new provider in this directory is resumed automatically. For openclaw, that fresh session reattaches to the project's durable Gateway session instead of forking the conversation (see [openclaw](#openclaw)).

### Slash commands

Type `/` in the input buffer to pick one.

| Command | Action |
|---------|--------|
| `/new` | Start a new session |
| `/fork` | Fork the current session into a new one (needs agent support) |
| `/new-thread` | openclaw: start a fresh parallel thread in this project (see [openclaw](#openclaw)) |
| `/prompts` | Insert a prompt from `prompt_dirs` |
| `/model`, `/mode`, `/effort`, … | One per config option the agent exposes (ACP `configOptions`); opens a picker, or flips a boolean option |
| `/mcp-auth <server>` | kiro-cli only: re-authenticate an MCP server |

Agents may also advertise their own commands (claude-code and kiro-cli surface skills this way); they appear in the same picker.

### Session history

`:EmethHistory` opens a picker over every session emeth has recorded, across all
directories and providers (newest first). Type to fuzzy-filter; the preview pane
shows the full title, directory, session id, and status. When [snacks.nvim] is
installed it renders wide and columned with a footer hint bar; otherwise it falls
back to `vim.ui.select` (resume only — the actions below need snacks).

Each row carries a **validity** badge, checked without connecting to the agent:

| Badge | Meaning |
|-------|---------|
| *(none)* | **valid** — resumable now |
| `⚠ stale` | on disk but past the retention window — the provider will prune it on its next launch (claude: `cleanupPeriodDays`, default 30) |
| `✖ gone` | not resumable — the transcript/record is gone, or its directory was deleted |

openclaw keeps no local transcripts: its entries are always valid locally, and the Gateway decides at load time whether a session still exists.

Actions act on the highlighted row. The input opens in insert mode for
type-to-filter, so press `<Esc>` first (the keys are normal-mode):

| Key | Action | Scope |
|-----|--------|-------|
| `<CR>` | **resume** | — |
| `r` | **rename** | emeth only (the title it shows; cosmetic) |
| `d` | **forget** | emeth only — drops emeth's bookmark; the session stays resumable from the provider itself |
| `D` | **delete** | agent **+** emeth — destroys the session's history everywhere, irreversible; refused for the active session |
| `S` | **sync** | pull the agent's own session list into the index (when a chat is live), then prune every `gone` row in one pass |

The difference between `d` and `D`: **forget** only removes emeth's pointer — the
underlying session is untouched and can still be resumed by the provider's own
tooling (e.g. `claude --resume`). **delete** additionally sends `session/delete`
to the agent (when a live client of that provider is connected and supports it),
removing the persisted history for good.

[snacks.nvim]: https://github.com/folke/snacks.nvim

### Input buffer

| Key | Mode | Action |
|-----|------|--------|
| `<C-s>` | Insert | Send message |
| `<CR>` | Normal | Send message |
| `<C-c>` | Insert/Normal | Cancel the current request, or abort a stuck connection |
| `<Tab>` / `<S-Tab>` | Insert/Normal | Switch between input/result |
| `za` / `zo` | Normal | Unfold the folded paste under the cursor |
| `<leader>ez` | Normal | Zoom the sidebar |
| `q` | Normal | Hide the sidebar (the session keeps running; `:EmethClose` disconnects) |

`<C-c>`, `<Tab>`/`<S-Tab>`, `<leader>ez` and `q` work in the result buffer too.

### Result buffer

Keys act on the message under the cursor.

| Key | Action |
|-----|--------|
| `K` | Expand/collapse the thing under the cursor: a tool body, a user message's details, or a subagent's nested tool calls |
| `r` | Resend the user prompt under the cursor |
| `e` | Put the user prompt under the cursor back in the input box to edit |
| `<CR>` | Answer the question under the cursor (see below); otherwise moves down a line |
| `a` `A` `r` `R` | Answer a permission request: allow once / always, reject once / always |
| `C` | Cancel the subagent whose card is under the cursor, leaving the main turn running (shown only while it is still running) |
| `R` | kiro-cli: rewind, forking the session at the user message under the cursor (`kiro_cli.rewind_key`); during a permission prompt `R` is reject-always |
| `gf` / `gd` | Open the file path under the cursor in the code window (honours `:LINE`); on a markdown link `[name](path)`, its target (`#L<n>` anchors too) |
| `gx` | Open the URL under the cursor (a web link's target, or a bare URL) in the browser; where no browser can be opened (nvim over SSH), copy it to the clipboard instead |

#### Times

Your messages carry their time in the header. An agent reply shows a dim time at the right of its first
line when it starts a turn (follows your message) or comes after `timestamps.gap_minutes` of quiet, such
as an unprompted report; replies inside a turn don't, so the transcript stays readable. A divider marks
each new day. Times are the agent's when it sends them (`update.timestamp`), so a reloaded transcript keeps
the real ones; otherwise live messages take their arrival time and replayed history without times shows
none. `timestamps.enabled = false` turns the marks off.

### Steering a running turn

Submitting while the agent is working delivers your message **into** the running
turn instead of refusing it — so you can correct a long edit part-way through
without cancelling and losing the work in flight:

> The agent is 30 seconds into a refactor. You type "use tabs, not spaces" and
> submit. It picks that up and carries on in the same turn.

Steered messages are marked in the transcript header, since they appear
mid-stream between the agent's own output:

- `⤳ steered`: the agent took it into the running turn.
- `⤳ queued`: kiro-cli accepted it into its queue; it is injected at the next
  inference boundary and then turns into `⤳ steered`.
- `⤳ not delivered`: kiro-cli's turn ended before picking it up.

With claude-code, if the turn happens to finish just as you submit, the message
is sent as an ordinary prompt instead.

Supported by claude-code and kiro-cli. Other agents keep the previous behaviour
of declining input while a turn is in flight.

### Answering the agent's questions

Agents can ask *you* things — a multiple-choice question at a decision point, an
MCP server needing input, or a consent prompt. These render inline in the
transcript rather than as a popup, so nothing steals focus or swallows keystrokes
meant for the buffer you were editing.

Put the cursor on a line and press `<CR>`:

```
❓ Which library should we use for date formatting?
  ▸ date-fns    tree-shakeable, smaller bundle
  ▸ Luxon       richer timezone handling
  ▸ type your own…
  ✗ skip
  cursor to a line and press <CR>; K expands
```

- `K` expands full option descriptions and any preview content (code snippets,
  mockups) the agent attached.
- `type your own…` claims the input box for your next submission, so you get
  normal editing rather than a single-line popup. Pick any other row to back out.
- Multi-select questions toggle with `<CR>` and have their own `⏎ submit` row.
- While a question is waiting, the winbar shows `❓ input needed`. If the sidebar
  is closed you get a notification, since the agent is blocked until you answer.

### Mentions

File context is whatever the prompt mentions: an `@path` token (`@lua/emeth/init.lua`, `@src/a.rs:L12`,
`@src/a.rs:L12-L40`; relative to the cwd, `~/`, or absolute) naming a readable file is sent to the agent as a
`resource_link` along with that prompt, and only that prompt. Nothing is attached that isn't in the text you
send, and nothing carries over to later turns. The sent message shows the file count; `K` lists them.

Typing `@` (at the start of a line or after a space) opens a picker; cancel it to type a path by hand:

| Entry | Action |
|-------|--------|
| `file` | Pick a project file; inserts `@path` |
| `current` | Inserts `@path:LINE` for the source window's file and cursor line |
| `diagnostics` | Paste the source buffer's LSP diagnostics as a fenced block |

Prompts come from the `/prompts` slash command, which reads the `.md` files in `prompt_dirs`. When `prompt_edit_before_send` is `true` (default), the prompt content is pasted into the input buffer for editing before sending.

## Statusline

emeth.nvim sets `filetype=emeth` on the result buffer. If you use a statusline plugin (lualine, etc.), add `emeth` to its disabled filetypes to keep the sidebar clean:

```lua
-- lualine example
require("lualine").setup({
  options = {
    disabled_filetypes = { statusline = { "emeth" } },
  },
})
```

## Adding a Provider

emeth.nvim works with any ACP-compatible agent CLI. Adding a new provider requires only a config entry. Provider-specific extensions are optional and loaded dynamically: from `emeth.integrations.<provider>` by default, or — for a provider whose wire behaviour another extension already speaks — from whichever module `acp.providers[<name>].integration` names.

### Minimal setup

Add an entry to `acp.providers` in your config:

```lua
require("emeth").setup({
  default_provider = "my-agent",
  acp = {
    providers = {
      ["my-agent"] = {
        command = "my-agent",
        args = { "acp" },
        env = { MY_API_KEY = os.getenv("MY_API_KEY") or "" },  -- optional, explicit values
        pass_env = { "MY_API_KEY" },                           -- optional, inherit from process
        auth_method = "my-auth",                               -- optional
      },
    },
  },
})
```

That's it. The provider will appear in the health check (`:checkhealth emeth`) and can be selected when opening a session.

### What works out of the box

Everything driven by the ACP protocol is handled generically:

- **Streaming** — `agent_message_chunk`, `agent_thought_chunk` render in the result buffer
- **Tool calls** — `tool_call` / `tool_call_update` with status glyphs, inline diffs, box-drawing
- **Slash commands** — `available_commands_update` registers commands in the `/` picker
- **Plans** — `plan` updates render as checklists
- **Session info** — `session_info_update` updates the title
- **Config options** — `configOptions` / `config_option_update` become slash commands with pickers
- **Usage** — `usage_update` drives the context % and cost
- **Questions** — `session/request_permission` and form elicitations render inline
- **Subagents** — the ACP subagents RFD (`subagent_update`, `session_message`), when the provider config advertises `capabilities = { subagents = vim.empty_dict() }`
- **Session lifecycle** — `session/load`, `close`, `fork` and `delete` when the agent advertises them
- **File writes** — buffers auto-reload when the agent writes files
- **Winbar** — spinner states (`connecting` → `thinking` → `generating` → `ready`) work for all providers. A slow connect (e.g. a launcher running updates before the handshake) can be aborted with `<C-c>`.

### Provider-specific extensions (optional)

If your provider sends custom notifications beyond the ACP spec, create a module at:

```
lua/emeth/integrations/<provider-name>.lua
```

It will be loaded automatically when a session uses that provider. The module should export a `setup` function:

```lua
local Winbar = require("emeth.ui.winbar")

local M = {}

-- What the notification handler below feeds to the winbar_parts hook.
local current_model = nil

---Extra left-segment parts: bare strings between the provider name and the
---session title. The integration recomposes the left segment from this on
---every refresh, so contributions here survive — a direct Winbar.set_left
---write would be overwritten by the next recompose.
function M.winbar_parts(session)
  return { current_model }
end

---@param session acp.Session
---@param view chat_ui.ChatView
---@return fun() cleanup  -- called on disconnect
function M.setup(session, view)
  local function on_notification(method, params)
    if method == "my_provider/context_usage" then
      vim.schedule(function()
        Winbar.set_right(Winbar.fmt.gradient(params.percentage))
      end)
    elseif method == "my_provider/model_switched" then
      vim.schedule(function()
        current_model = params.model
        -- Recompose the left segment now instead of waiting for the next
        -- refresh. resync_winbar lives on the real integration table (which
        -- exists only once setup has returned), hence the guard.
        local integration = view.integration
        if integration and integration.resync_winbar then
          integration.resync_winbar()
        end
      end)
    end
  end

  session:on("notification", on_notification)

  return function()
    session:off("notification", on_notification)
  end
end

return M
```

### Provider hooks reference

A provider extension at `lua/emeth/integrations/<provider>.lua` may export any of these optional hooks. The generic ACP integration calls them — none of them require provider-specific knowledge to live in `acp.lua` or `session.lua`.

| Hook | Signature | Called when |
|------|-----------|-------------|
| `setup` | `(session, view) → cleanup()` | Session connection — subscribe to events, register `@mention` handlers, etc. |
| `build_session_meta` | `(emeth_config, kind) → meta\|nil` | About to send `session/new` (`kind = "new"`) or `session/load` (`"load"`) — return a `_meta` payload to attach |
| `format_mode` | `(mode_id) → render_desc\|nil` | A `current_mode_update` arrives — return `{ badge?, tag?, tag_kind? }` for winbar rendering |
| `format_model` | `(model_id) → string` | Displaying the model — shorten a provider-shaped id (the core still clamps the length) |
| `winbar_parts` | `(session) → string[]\|nil` | Every left-segment composition — extra bare parts between the provider name and the session title (the left segment composes as `provider · parts · title · model`). Non-string/empty entries are skipped; `nil` leaves the composition unchanged. Must be side-effect-free and cheap: it runs on every refresh. The bundled openclaw extension reports its agent name and thinking level here. |
| `session_store` | table `{ transcript_path(entry, home) → path\|nil, is_stale?(entry, mtime, env) → bool }` | The session picker checks resumability — where this provider keeps a session's transcript, and (optionally) whether it is about to prune it. Without one, a session counts as valid while its directory exists. |

`render_desc` fields:
- `badge` — text shown in the right winbar segment as a `mode` badge. Omit/empty to clear.
- `tag` — short text shown next to the lifecycle label in the bottom bar. Omit to skip.
- `tag_kind` — `"info"`, `"warn"`, `"error"`, or `"hint"`; selects the tag's highlight color.

A provider whose sessions have a durable agent-side identity — a Gateway key, say — may record it on the session index: `require("emeth.sessions").save()` with an `agent_session_id` field stores it write-once (the bundled openclaw extension records the Gateway session key at the session's `boundary` event). Session sync then merges the agent's own list rows into the matching entry instead of duplicating it. Pair it with the `unloadable` provider option ([Configuration](#configuration)): a failed load then evicts the entry only when the predicate calls the error definitive, so transient failures (rate limits, history gaps) keep it.

#### Per-session callbacks

In addition to the module-level hooks above, an extension's `setup(session, view)` may register per-session callbacks via setters on `view.integration`:

| Setter | Callback | Purpose |
|--------|----------|---------|
| `view.integration.set_transform_update(fn)` | `fn(update) → false?` | Mutate a `session/update` payload in place before the integration consumes it; return `false` to drop it. The bundled claude-code extension lifts subagent attribution and enriches Agent/Task titles this way; the bundled openclaw extension uses the same seam to reduce the bridge's tool-call title argument dumps back to the tool name. Setting `update.timestamp` (epoch milliseconds: when the agent produced it) gives the messages the update creates that time, so a reloaded transcript shows real times (see "Times"). |
| `view.integration.set_transform_elicitation(fn)` | `fn(fields, request) → fields?` | Reshape parsed elicitation fields before they render (claude-code folds AskUserQuestion's "Other" box into its question). |
| `view.integration.set_steering(strategy)` | `{ supported, steer }` | Let a submit during a running turn steer it. `supported` is a boolean or a function; `steer(prompt, text, cb)` answers `cb(outcome, err, info?)` with `"injected"`, `"promptRequired"` or `"queued"`. A `"queued"` outcome may pass `info.message_id`, which tags the message for `set_steer_state` below. |

Pass `nil` to clear; the integration also clears registered callbacks on disconnect. The setter exists at `view.integration` from the moment `setup` is called, so the registration can happen synchronously inside `setup`.

#### Calls and events available to extensions

These are the parts of emeth an extension may rely on; anything else (`view` internals, message metadata) can change without notice.

| API | Purpose |
|-----|---------|
| `view:notice(text, opts?)` | Post a non-interactive informational notice (errors, cancellations, announcements) in the transcript; always deferred one tick, so callers never schedule themselves. `opts.check` is evaluated at append time and suppresses the notice if the condition stopped holding; `opts.metadata` attaches data to the message. Interactive prompts (tool permissions, elicitation) go through the prompt queue, not this. |
| `view.integration.set_steer_state(message_id, state, opts?) → found` | Move the steer marker of the message a `"queued"` outcome tagged: `"steered"` once the agent injects it, `"not_delivered"` if the turn ends first. `opts.only_if_queued` leaves a message that already moved on. kiro-cli uses it. |
| `view.integration.settle_turn() → settled` | End a turn the agent started on its own (no prompt in flight): the winbar returns to ready. For agents that signal that end in their own way; the generic path already settles on the result `usage_update` (the one carrying `cost`). A no-op while a prompt is in flight or nothing is running. |
| `view.integration.set_compacting(on)` | Enter/leave the compaction phase — a provider-reported state (kiro-cli reports its `summarization_*` kinds through it). Entering remembers the current activity and restores it on exit; a cancel or lifecycle transition supersedes it, and a late exit is a no-op. |
| `view.integration.session_id() → id\|nil` | The session the transcript belongs to. |
| `view.integration.is_busy() → boolean` | Whether a `session/prompt` is in flight (a turn is running). Only on the real integration table, so guard it with `and` when calling from an extension. |
| `view.integration.resync_winbar()` | Recompose the winbar's left segment and state, e.g. after `Winbar.set_session_title`. Only on the real integration table, so call it after `setup` returns (or guard it). |
| `Winbar.set_session_title(text\|nil)` / `get_session_title()` | A session identifier (title or short id) shown in the left segment. |
| `session:on(event, fn)` / `session:off(event, fn)` | Events: `update` (each `session/update`, `fn(update, session_id)`), `notification` (non-ACP notifications), `boundary` (the session id changed: connect, new, load, fork; fires after the id is assigned, so read identity there), `exit` (the agent process exited without being stopped, `fn(code, signal)`; emeth also says so in the transcript), plus `file_written`, `permission`, `elicitation`. |
| `session:request(method, params, cb)` | Send an agent-specific request (e.g. a `_provider/...` extension method). |

### Per-session metadata (`_meta`)

ACP lets clients attach a free-form `_meta` object to `session/new` and `session/load` requests. emeth.nvim exposes this via an optional `build_session_meta` export on the provider extension module — a hook that runs at session creation time and returns the meta payload to send.

```lua
-- lua/emeth/integrations/<provider>.lua

---@param emeth_config table  the resolved config (from emeth.setup)
---@return table|nil           meta payload, or nil to send no _meta
function M.build_session_meta(emeth_config)
  local cfg = emeth_config.my_provider or {}
  if not cfg.something then
    return nil
  end
  return { myProvider = { options = { something = cfg.something } } }
end
```

Whatever this returns is placed verbatim under the request's `_meta` field. The agent decides how to interpret it; everything outside the spec is provider-specific by design.

#### Example: Claude Code `extra_args`

The bundled claude-code extension uses `_meta` to forward arbitrary CLI flags to the underlying `claude` invocation via the agent SDK's `extraArgs` channel:

```lua
require("emeth").setup({
  claude_code = {
    -- Flags forwarded to the Claude CLI: each key/value becomes `--key value`.
    -- A boolean `true` (or empty string) renders as a bare `--key`.
    extra_args = {
      agent = "my-agent",
    },
  },
})
```

Result on the wire: `session/new` ships `_meta.claudeCode.options.extraArgs = { agent = "my-agent" }`, claude-acp passes it through to claude-agent-sdk, and the spawned `claude` process receives `--agent my-agent`.

Takes effect on next session start. Existing resumed sessions retain whatever flags they were created with.

### kiro-cli (v3)

emeth drives kiro-cli's **v3** engine (the Kiro Agent Server). The default args
are `acp --agent-engine=v3 --auth-method=cli` — plain `acp` would start the
legacy v2 engine, so if you override the provider keep these flags.

**Auth** is handled by kiro-cli itself (`--auth-method=cli`), not an env var or
API key. If sessions fail to start, run `kiro-cli login`.

**Selecting an agent.** In v3 the agent is a session *mode*, not a launch flag
(v3 rejects the old `--agent`). Pick one at runtime with the `/mode` slash
command, or make it the default for new sessions:

```lua
require("emeth").setup({
  kiro_cli = {
    -- Sent as `_meta.kiro.modeId` on session/new. Must be a mode the v3 engine
    -- lists (see the gotcha below). Resumed sessions keep their own mode.
    mode = "my-agent",
  },
})
```

> **Gotcha — your agent isn't in `/mode`.** The v3 engine only loads agents in
> the *universal* format. A legacy (v2) agent config — one still using
> `allowedTools`/`toolsSettings` instead of a `permissions` block — is silently
> skipped, even though `kiro-cli chat` (v2) still shows it. Upgrade it in place
> (additive; keeps a `.bak`):
>
> ```sh
> # <dir> is ~/.kiro/agents (global) or .kiro/agents (workspace); only top-level
> # *.json are rewritten, and AIM-managed agents are left untouched.
> kiro-cli agent upgrade <dir> --dry-run   # preview
> kiro-cli agent upgrade <dir>
> ```
>
> To touch only one agent, copy its `.json` into an empty dir and upgrade that.
> Then confirm it appears in `/mode`.

**MCP auth.** When a configured MCP server needs OAuth, emeth posts a notice in
the transcript; run `/mcp-auth <server>` to (re)authenticate and emeth opens the
authorization URL.

### openclaw

emeth talks to an OpenClaw Gateway through its bundled ACP bridge: the default
provider entry is `openclaw`, running `openclaw acp --no-prefix-cwd` — the
bridge's `[Working directory: …]` prompt prefix is off because the Gateway
session it materializes already carries the project's cwd. The Gateway holds
every conversation — emeth is just another client of it.

**Sessions reattach per project.** Each project maps to a durable Gateway
session key, `agent:<agent>:<slug>` (e.g. `agent:main:myapp-a1b2c3`, where the
slug is the directory basename plus a short hash, so same-named checkouts stay
distinct). Starting a "new session" in a project — `:EmethNew`, `/new`, or a
provider switch — proposes that key, so the conversation *continues* on the
project's existing Gateway session rather than forking history: the same thread
is visible and continuable from any other Gateway client (webchat, Control UI),
with a fresh view in emeth.

**Which agent.** `openclaw.agent` (default `"main"`) names the Gateway agent
baked into the key:

```lua
require("emeth").setup({
  openclaw = { agent = "my-agent" },
})
```

> **Changing the agent later orphans existing per-project keys.** Old entries
> stay under the old agent's key and reattach does not follow them; new sessions
> get keys under the new agent. Pick the agent before you rely on reattach.

**Parallel threads.** `/new-thread` starts a deliberately fresh thread in the
same project — a unique key (`agent:<agent>:<slug>-<suffix>`) that runs
alongside the durable one. Each thread is an independent Gateway session:
resumable from emeth, visible from webchat, no interleaving with the project's
main conversation.

**No rewind, no fork.** The bridge implements session `list`, `resume` and
`close` only — there is no rewind for openclaw (the result-buffer `R` is
kiro-cli's) and `/fork` needs agent support the bridge doesn't have. History
lives on the Gateway; emeth keeps no local transcripts, so entries never go
stale locally and the Gateway decides at load time whether a session still
exists.

**Rate limits.** The bridge rate-limits session creation (a fixed window —
120 requests / 10 s by default); exceeding it answers `ACP session creation
rate limit exceeded ...`. Durable keys keep creation churn low — reattach
instead of create — and a rate-limited attempt keeps the entry, so retrying
after the window is all it takes.

**Concurrent clients.** The same Gateway session can be open in emeth and
webchat at once. Streaming is bridge-driven: only the turns emeth sends stream
into emeth live, so a run you start in webchat or the Control UI doesn't appear
here in real time — it surfaces when you resume the session. emeth
never cancels or hijacks another client's run: closing or switching away in
emeth stops only what emeth itself started. Two emeth instances on one project
simply reattach to the same session.

**Remote Gateways.** When the Gateway runs on another host, mark the provider
`remote` so emeth treats its paths as remote, and optionally map them to
something openable:

```lua
acp = {
  providers = {
    ["openclaw"] = {
      command = "openclaw",
      args = { "acp", "--no-prefix-cwd" },
      remote = true,
      map_path = function(path)
        return "scp://gateway-host/" .. path -- or `false` when it can't be opened
      end,
    },
  },
}
```

A path that can't be mapped simply does not open (emeth posts a notice);
nothing is mutated, and the session entry is never evicted because of it.

**Model and thinking options.** The bridge advertises its knobs as ACP config
options — Thought level, tool verbosity, and the like — not as modes, and there
is no model selection. emeth registers a slash command per advertised option
(the `/model`-style picker); switch models on the Gateway side.

**Winbar.** The left segment shows the provider, the agent name, and the
thinking level — `openclaw · main · high` — plus the session title when there
is one; each part is shown bare and omitted when it isn't known. The right
segment shows the context percentage best-effort: it's an approximation from
the Gateway's session snapshot, appears only while the Gateway's token totals
are fresh (it may show nothing after idle or a Gateway restart), updates at
snapshot moments rather than continuously, and carries no cost data — the
bridge reports none, so there's no cost badge. The thinking level is the one
emeth last observed; change it in webchat and resume the session to refresh it.

**Session sync.** `session/list` sync is unfiltered: every Gateway session —
including ones you started in webchat — lands in the `:EmethHistory` index, and
rows keyed by a session's durable key merge into emeth's matching entry instead
of duplicating it.

### Winbar API

The winbar has two fungible segments (left and right) flanking a centered title. The winbar owns layout, padding, and graceful degradation when the sidebar is narrow. The **left segment is composed by the integration** — `provider · extension parts · session title · model` — and recomposed on every refresh (a model update, a lifecycle transition, a resync, or opening the sidebar mid-turn). Contribute to it through the composition hooks: a provider extension's [`winbar_parts`](#provider-hooks-reference) and `Winbar.set_session_title` for the identity slot. A direct `Winbar.set_left` write survives only until the next recompose. The **right segment** has no composition owner — set it directly, though an agent that reports usage overwrites it on its next usage update.

#### Segments

| Function | Description |
|----------|-------------|
| `Winbar.set_left(raw, plain?)` | Low-level: set the left segment (raw winbar string, may contain `%#Hl#` escapes). The integration owns the segment and recomposes it on every refresh — prefer the composition hooks ([`winbar_parts`](#provider-hooks-reference), `set_session_title`); a direct write is overwritten by the next recompose |
| `Winbar.set_right(raw, plain?)` | Set the right segment (raw winbar string). No composition owner, but an agent that reports usage overwrites it on its next usage update |
| `Winbar.set_state(s)` | Set input separator status: `"connecting"`, `"thinking"`, `"ready"`, `"generating"`, `"compacting"`. The compaction state is owned by the integration; providers report it via `set_compacting` rather than writing this directly |
| `Winbar.set_context(pct)` | Convenience: set right segment to a gradient-colored percentage (0–100) |
| `Winbar.clear_context()` | Convenience: clear the right segment and the `ctx` badge. The integration calls it at session boundaries (new/load) so a stale context % never survives into the next session; a provider re-fills it on its next usage update |
| `Winbar.set_session_title(text)` | Session identifier (title or short id) — one of the two left-segment composition inputs (with `winbar_parts`); `nil` clears. Stores the value only; call `view.integration.resync_winbar()` to recompose right away |

#### Badges

Badges are provider-defined strings that appear in the user message header line (e.g. `12:34 · 2 files · ctx 42%`). Timestamp and file count are always shown; badges fill the rest.

| Function | Description |
|----------|-------------|
| `Winbar.set_badge(key, text)` | Register a named badge (overwrites if key exists) |
| `Winbar.clear_badge(key)` | Remove a named badge |
| `Winbar.get_badges()` | Snapshot current badges as a list of strings |

`set_context(pct)` automatically sets a `"ctx"` badge, so kiro-cli needs no extra work. Other providers can add their own:

```lua
Winbar.set_badge("tokens", "1.2k tokens")
Winbar.set_badge("model", "gemini-2.5-pro")
-- Header: 12:34 · 2 files · 1.2k tokens · gemini-2.5-pro
```

#### Formatters

Built-in formatters return ready-to-use winbar strings (with highlight escapes). Each returns two values: `raw, plain` — pass both to `set_left`/`set_right`.

| Formatter | Description |
|-----------|-------------|
| `Winbar.fmt.plain(text)` | Muted/default color |
| `Winbar.fmt.badge(text, hl_group)` | Text in a specific highlight group |
| `Winbar.fmt.gradient(pct)` | Percentage with green→yellow→red color based on value |

Formatters are optional — you can pass any raw `%#HlGroup#text` string directly.

#### Responsive layout

The winbar adapts to sidebar width automatically:

1. **Wide** — `left  ── ✦ אמת ──  right` (title centered between segments)
2. **Narrow** — title dropped, segments fill the space
3. **Very narrow** — both segments truncated proportionally

Neither side is privileged — both shrink by the same ratio when space is tight.

#### Example: rich left segment

The left segment is composed by the integration, so a provider contributes to
it through hooks rather than a direct `Winbar.set_left` — a direct write would
be overwritten by the next recompose:

```lua
-- lua/emeth/integrations/gemini-cli.lua: extra bare parts between the
-- provider name and the session title. Consulted on every refresh, so keep it
-- side-effect-free and cheap. (The model itself already rides the composition
-- via session.extensions.model_id — don't repeat it here.)
function M.winbar_parts(session)
  return { session.extensions and session.extensions.mode_id }
end

-- The identity slot: stores the value only, so recompose to show it right away
-- (view.integration.resync_winbar() — see Calls and events available to
-- extensions).
Winbar.set_session_title("planning the rollout")
-- Composed result: gemini-cli · plan · planning the rollout  ── ✦ אמת ──
```

The right segment has no composition owner — set it directly:

```lua
Winbar.set_right(Winbar.fmt.gradient(72))
```

### Session extensions

What the agent reports about the session is kept in `session.extensions`:

- `session.extensions.config_options` — the agent's current `configOptions`, keyed by id. Each `session/new`/`load` result, `set_config_option` response and `config_option_update` replaces the whole set.
- `session.extensions.model_id` — current model, from the `model` config option (or a `models` field, for agents that still send one)
- `session.extensions.mode_id` — current mode, from the `mode` option, `modes`, or `current_mode_update`

They feed the winbar and the per-prompt details (`K` on a user message).

## Health

Run `:checkhealth emeth` to verify the plugin loaded and ACP providers are available.

## Similar Projects

- [avante.nvim](https://github.com/yetone/avante.nvim) — Cursor-style AI editing with diff previews. The original inspiration for this project.
- [codecompanion.nvim](https://github.com/olimorris/codecompanion.nvim) — Multi-adapter chat and inline completions. Broad feature set, adapter-based architecture.
- [copilot-chat.nvim](https://github.com/CopilotC-Nvim/CopilotChat.nvim) — GitHub Copilot chat integration. Copilot-only.

emeth.nvim takes a different approach: it speaks [ACP](https://agentclientprotocol.com) — a standard protocol for agent communication. Any CLI that implements ACP works as a provider with zero glue code. The plugin handles the UI; the agent handles the intelligence.

## Contributing

Contributions are welcome! Feel free to open issues and pull requests.

## License

MIT
