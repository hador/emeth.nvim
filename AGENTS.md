# Agent Guide — emeth.nvim

ACP (Agent Client Protocol) chat sidebar for Neovim ≥ 0.13. Talks to coding agents
as ACP clients: they are spawned as subprocesses, communicate over JSON-RPC, and emeth
renders their transcripts in a split sidebar with an edit-able input buffer.
[README](README.md) is the user-facing source of truth — supported CLIs
(§Requirements), commands and Lua API (§Usage), configuration, and the whole extension
surface. This guide keeps only what an agent needs to work in the repo and points at
README for everything else.

## Public repository (hard rule)

This repo is public. Nothing from the author's employer may appear in it -- not in code,
comments, tests, fixtures, docs, or commit messages. That covers internal product, package,
service and tool names; internal hosts, URLs and ticket systems; work-machine paths; and
work identities. Write generic stand-ins instead (`acme`, `/home/me/code/...`,
`myagent://...`), even when the real case is what prompted the change. Commits are authored
as `Andrea Fagiani <andfagiani@gmail.com>` (set in this clone's local git config).

No git hooks enforce this: in this working clone `core.hooksPath` is unset and no guard is
installed, and none is expected to be. Enforcement is **manual** -- before every commit, check
every staged line, the commit message, the author identity, and (before pushing) the full diff
against the rule above. If offending text is already committed, rewrite those commits before
pushing (a rebase covers rewritten history too). The deny-list itself stays private even if a
guard is ever installed somewhere.

## Commands

All from the repo root:

| Task | Command |
|---|---|
| Everything (lint + test + typecheck) | `make all` |
| Tests | `make test` |
| Lint (stylua + luacheck) | `make lint` |
| Typecheck | `make typecheck` |
| Human-readable render timings | `make bench` |

- Tests are a single headless nvim process: `nvim --headless -u tests/minimal_init.lua -c "lua dofile('tests/run.lua')"`.
- To run one test file, swap the last part: `-c "lua dofile('tests/test_chat_view.lua')"`.
- `tests/run.lua` dofile's every `tests/test_*.lua` in sorted (alphabetical) order in
  that one process — test files must not leave globals behind.
- **CI vs local drift:** CI checks `stylua --check lua/` only and `luacheck lua/ plugin/`
  (see `.github/workflows/ci.yml`); local `make lint` additionally covers `tests/`. A
  `make all` failure in `tests/` lint can still be CI-green.
- Typecheck uses `lua-language-server --check . --checklevel=Warning` with `.luarc.json`;
  that config sets `workspace.ignoreDir: ["tests"]`, so `tests/` is **not** typechecked.

## Architecture

Four layers, roughly top-to-bottom:

```
plugin/emeth.lua          User commands — the full set is in README §Usage › Commands
lua/emeth/init.lua        Top level: config defaults (M.config), sidebar/view
                          lifecycle, provider resolution, resume/history.
                          Public Lua API: README §Usage › Lua API; internal-only
                          additions: destroy_session, get_sidebar. Module state:
                          file-locals _view/_sidebar, exported fields
                          M._integration/M._provider/M._closing.
lua/emeth/ui/*, layout/*  Rendering: ChatView (result + input buffers), prompt queue,
                          paste folding, winbar, pickers, sidebar layout
lua/emeth/acp/*           ACP core: JSON-RPC client, Session API, elicitations, types
lua/emeth/integrations/*  Glue between Session and ChatView + per-provider extensions
```

Support modules: `sessions.lua` (local session index), `message.lua` (protocol-agnostic
message model), `commands.lua` (slash-command registry), `mentions.lua` (`@path[:Lx-Ly]`
tokens; README §Mentions owns the semantics), `target.lua` (source-window
routing for file opens), `util.lua`, `validity.lua` (can an indexed session still be
resumed), `health.lua` (provider PATH check; `:checkhealth emeth` resolves to
`require("emeth.health").check()` via Neovim's `lua/**/emeth/health.lua` rtp lookup
— so the command works out of the box as long as the plugin dir is on the runtimepath).

### ACP core (`lua/emeth/acp/`)

- `init.lua` — provider registry `M.config.providers` plus the global `debug` and
  `auto_approve_tools` (default **false**) knobs. The provider fields users configure are
  the ones enumerated in [README §Configuration](README.md#configuration) (per-provider
  options table) — keep that table in sync; beyond it the registry carries two
  protocol-level fields: `capabilities` and `capabilities_meta`, merged into the
  `clientCapabilities` advertised at `initialize`.
- `client.lua` — JSON-RPC transport and session methods: `initialize`, `authenticate`,
  `session/new`, `session/load`, `session/prompt`, `session/cancel` (notification),
  `session/close`, `session/delete`, `session/fork`, `session/set_config_option`, plus
  generic `request`; inbound handlers for `session/update`, `session/request_permission`,
  `elicitation/create`, `fs/read_text_file`, `fs/write_text_file`, with fallback routing
  to provider extension `on_request`/`on_notification`.
- `session.lua` — `Session` class: lifecycle and event emitter. The events it emits are
  the extension-facing `session:on` list in [README §'Calls and events available to
  extensions'](README.md#calls-and-events-available-to-extensions) — keep it in sync.
- `elicitation.lua` — elicitation schema logic (pure spec, no UI knowledge).
- `types.lua` — `---@meta` type definitions for the protocol.

### Integration layer (`lua/emeth/integrations/`)

`acp.lua` is the generic glue: `M.setup_integration(view, session) → integration`,
assigned to `view.integration`. The extension-facing part of that table (`session_id`,
`is_busy`, `resync_winbar`, `set_steer_state`, `settle_turn`, and the setters a provider
extension populates) is documented in [README §'Calls and events available to
extensions'](README.md#calls-and-events-available-to-extensions) and [§'Per-session
callbacks'](README.md#per-session-callbacks); that README surface is the public one — keep
it in sync when any of these change. Everything else on the table is internal, called by
emeth core rather than extensions: `connect`, `load_session`, `connect_and_load`,
`new_session`, `fork`, `rewind(meta)`, `disconnect`, `cancel`, and
`sync_remote_session_list` (ingests the agent's `session/list` — the picker's `S` key, and
after every connect/resume while the `sync_remote_sessions` config option is on).
Session boundaries (`new_session`, `load_session`) also call `Winbar.clear_context()`
([README §Winbar API](README.md#winbar-api)).

Provider extensions are **optional hooks** loaded from
`lua/emeth/integrations/<provider>.lua` (only `claude-code.lua`, `opencode.lua`,
`kiro-cli.lua`, `openclaw.lua` exist). The full hook set — and the per-session callback
setters — is documented in [README §'Provider hooks
reference'](README.md#provider-hooks-reference) and [§'Per-session
callbacks'](README.md#per-session-callbacks); that README surface is the public one, keep
it in sync when the hook surface changes. The bundled `openclaw.lua` is the most involved
extension; [README §openclaw](README.md#openclaw) documents all of its behavior
user-facing. Code-level facts README doesn't spell out: its `session_store` is marked
`always_valid` (the provider keeps no local artifacts, so the agent's `session/load` alone
decides resumability), and the lack of a rewind surface for it is deliberate.
The generic layer knows only this shape — it knows nothing about specific agents.

Split-out submodules: `acp_updates.lua` (one handler per `sessionUpdate` type),
`acp_prompts.lua` (permission + elicitation prompt rendering).

### UI (`lua/emeth/ui/`, `lua/emeth/layout/`)

- `chat_view.lua` — owns two buffers named `emeth://result` (transcript) and
  `emeth://input` (editable prompt). Dirty rendering via
  `_line_cache`, `_dirty`, `_dirty_all`, `_dirty_from`.
- `prompt_queue.lua` — one FIFO mechanism behind *both* tool permissions and agent
  elicitations; only the head prompt is live.
- `paste_fold.lua` — collapses large pastes in the input buffer to one placeholder line.
- `render.lua` — pure message renderer: `render_message(msg, messages) → Line[]` (testable without a window).
- `winbar.lua`, `session_picker.lua`, `timestamps.lua` (when a transcript message shows
  its time — pure, asked per message as the view paints), `line.lua`, `highlights.lua`;
  `layout/sidebar.lua` arranges the result/input split.

## Invariants & gotchas (verified against the code)

- **One live client at a time.** `client.lua` keeps a module-global `active_client`;
  starting a new client stops the previous one. Two concurrent provider sessions are
  not supported.
- **Auto-approve is decided in exactly one place**: `auto_approve_choice` in
  `acp/session.lua` (the single source of truth). It answers `allow_always` first,
  then `allow_once`, else `options[1]`; returns `nil` (ask the user) when
  `auto_approve_tools` is off, when the request `kind == "switch_mode"` (a plan-mode
  gate is never auto-approved), or when no options are offered. Do not add a second
  policy in the UI layer.
- **Prompt keys are claimed, not bound.** `prompt_queue.lua` calls
  `view:set_prompt_keys(spec.owner, claims)` at activation and
  `view:clear_prompt_keys(spec.owner)` on close/drain. The view owns the keymaps
  permanently; releasing a claim must restore the previous binding, not remove the
  mapping.
- **Paste text never lives in the input buffer.** `paste_fold.lua` stores raw text in
  `ChatView._pastes` (id → `{text, placeholder, mark}`) with an extmark per placeholder;
  a placeholder is honored only while its line text exactly equals the placeholder.
  It works by overriding the *global* `vim.paste` while the view is up — teardown must
  restore the true original (tracked so re-install wraps the original, not a wrapper).
- **Session index** is `stdpath("state")/emeth/sessions.json` (`sessions.lua`), entries:
  `{ session_id, provider, cwd, title?, title_source?, forked_from?, agent_session_id?, created_at,
  updated_at }` (entries written before workspace roots were removed may still carry
  an ignored `additional_directories`). `forked_from` and `agent_session_id` are **write-once**
  (lineage and the durable provider-side id must survive later lazy saves). It is the *only*
  cross-directory source of sessions — the agent's own `session/list` is per-cwd and needs a live
  connection. `M.import` also matches a row against an entry's `agent_session_id` (provider-scoped),
  so an agent-side list row merges into its handle-keyed entry instead of duplicating it; and the
  resume retry re-keys an entry onto its durable id via `M.rekey` when a handle-keyed load fails and
  the retry by that id succeeds.
- **Tests share one process.** `tests/minimal_init.lua` sandboxes
  `XDG_STATE_HOME`/`XDG_DATA_HOME`/`XDG_CACHE_HOME` to a temp dir — but `stdpath("config")`
  is *not* sandboxed; don't write there in tests. `tests/acp_harness.lua` mutates
  globals (Winbar, keymaps) and requires each test file to use `install()` and call its
  returned restore — leaking the stubs breaks `test_winbar.lua`, which runs later
  (alphabetically) and asserts against the *real* Winbar.
- **Rewind = fork + reload** (`integrations/acp.lua`): rewind forks at a
  provider-specific point (`meta` rides the fork's `_meta`), saves the new entry with
  `forked_from`, then clears the transcript and `session/load`s the fork — the old
  transcript stays on screen until the replay is ready.

## Conventions

- **stylua** (`stylua.toml`): 120 cols, 2-space indent, `AutoPreferDouble` quotes,
  always parens, Unix line endings. Run `make lint` before committing.
- **luacheck** (`.luacheckrc`): `std = "luajit"`, `globals = { "vim" }`, ignores
  `212/self` and `631` (line length).
- Comments are prose-heavy and explain *why*; preserve that style when touching
  adjacent code. LuaDoc annotations use `chat_ui.*`, `acp.*`, `emeth.*` type families.
- Keep the generic/provider split: agent-specific knowledge belongs in the provider
  extension module, reached only through the optional hooks above. If a hook doesn't
  exist, add one to `acp.lua`'s hook surface rather than special-casing the provider
  name in the generic path (opencode subagents and kiro's `_kiro/*` namespace are
  existing examples of this boundary).
