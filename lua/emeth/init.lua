--- emeth.nvim: an ACP (Agent Client Protocol) chat sidebar for Neovim. Entry
--- point: config, the sidebar/view lifecycle, provider resolution and resume.

---@class chat_ui.ClaudeCodeConfig
---@field extra_args? table<string, string|boolean>

---@class chat_ui.KiroCliConfig
---@field mode? string  Default agent/mode for NEW kiro-cli sessions (sent as `_meta.kiro.modeId`)
---@field rewind_key? string|false  Result-buffer key for "rewind" on a user message; false disables

---@class chat_ui.Config
---@field sidebar { position: string, width: number, input_height: number }
---@field mappings table
---@field icons table
---@field resume_last_session boolean
---@field prompt_dirs string[]
---@field prompt_edit_before_send boolean
---@field default_provider string|nil
---@field fold_pasted_text boolean
---@field paste_fold_min_lines number
---@field paste_fold_min_chars number
---@field show_title? boolean
---@field slow_connect_ms number
---@field sync_remote_sessions boolean
---@field tool_header_max_chars number
---@field diff_collapse_lines number
---@field thinking_collapse_lines number
---@field claude_code? chat_ui.ClaudeCodeConfig
---@field kiro_cli? chat_ui.KiroCliConfig
---@field experimental? { strip_conceal_lines?: boolean }  opt-in behavior that may change or go away

---@class chat_ui.Module
---@field config chat_ui.Config
local M = {}

---@type chat_ui.Config
local defaults = {
  sidebar = {
    position = "right",
    width = 40,
    input_height = 8,
  },
  mappings = {
    submit = { insert = "<C-s>", normal = "<CR>" },
    -- Hides the sidebar (the session keeps running). Just `q`: <Esc> in normal
    -- mode is a reflex key, too easy to hit while meaning nothing.
    close = { normal = "q" },
    -- Hop between the result and input windows (a key or a list per mode).
    switch_window = { normal = { "<Tab>", "<S-Tab>" }, insert = { "<Tab>", "<S-Tab>" } },
    -- Open the file path under the cursor in the source window (not the chat),
    -- moving focus there. Honors a trailing :LINE(:COL) suffix.
    open_file = { normal = { "gf", "gd" } },
    -- Open the URL under the cursor (a web link's target, or a bare URL) in the browser; where none can
    -- be opened (a remote host), copy it to the clipboard instead.
    open_url = { normal = "gx" },
    -- tmux-style zoom: grow the sidebar to fill the screen and back.
    zoom = { normal = "<leader>ez" },
    -- Expand a folded paste under the cursor in the input buffer. `za`/`zo`
    -- can't work here (it's not a real vim fold — the text is held off-buffer
    -- for performance), so this provides an explicit, familiar binding.
    expand_paste = { normal = { "za", "zo" } },
  },
  icons = {
    thinking = "🤔 ",
    tool_generating = "⏳",
    tool_succeeded = "✓",
    tool_failed = "✗",
    tool_backgrounded = "↗", -- returned at once; still running in the background
  },
  resume_last_session = false,
  prompt_dirs = {},
  prompt_edit_before_send = true,
  -- Collapse large pastes in the input buffer to a single placeholder line.
  -- The raw text is held off-buffer and spliced back in at submit time, so it
  -- never sits in the live-edited (treesitter-parsed) input buffer.
  fold_pasted_text = true,
  paste_fold_min_lines = 10, -- fold pastes with at least this many lines
  paste_fold_min_chars = 1000, -- ...or at least this many chars (catches huge single-line blobs)
  show_title = true,
  -- After this many ms still connecting, post a nudge that the connect is slow
  -- and can be aborted with <C-c>. Set to 0 to disable the nudge.
  slow_connect_ms = 10000,
  -- After every successful connect or resume, ingest the agent's own
  -- `session/list` into the local index: it fills in sessions emeth never
  -- used (the agent still remembers them) and refreshes the titles and cwds
  -- of the ones we do have. Set to false to keep the index purely local.
  -- Never spawns an agent for this — it only rides the live connection.
  sync_remote_sessions = true,
  -- A collapsed tool row should read as one line, but the sidebar wraps and some
  -- agents send the whole command as the tool's title -- an inline script then
  -- costs a hundred-plus screen rows for a row that looks collapsed. Clamp the
  -- header to its first line at this many characters; `K` reveals the rest.
  -- Raise it for a wide sidebar, lower it for a narrow one.
  tool_header_max_chars = 100,
  -- Diffs render inline until they exceed this many lines, then fold behind `K`.
  -- Keeps small edit hunks visible (the useful case) while a whole-file write
  -- (empty oldText, so the entire file is one hunk) stays out of the way.
  diff_collapse_lines = 30,
  -- Thoughts render inline until they exceed this many lines, then fold to a
  -- one-line "N lines" row behind `K`. Short thoughts (a quick aside) belong
  -- in the conversation; long rambles (exploring several dead ends) don't.
  -- Note a thought never shrinks as it streams, so outgrowing the threshold
  -- mid-thought folds the block away on its own — which is the point.
  thinking_collapse_lines = 16,
  -- Times in the transcript, for long sessions: your messages carry theirs in the header; an agent
  -- reply gets a dim right-aligned time on its first line when it starts a turn (after your message)
  -- or comes after at least `gap_minutes` of quiet; a divider marks each new day. Times come from the
  -- agent when it sends them (`update.timestamp`, so a reloaded transcript keeps the real times),
  -- else from when the update arrived; replayed history without times shows none.
  timestamps = {
    enabled = true,
    format = "%H:%M", -- os.date format
    day_format = "%a %d %b",
    gap_minutes = 5,
  },
  default_provider = nil,
  -- Opt-in behavior that may change or go away.
  experimental = {
    -- Highlight the transcript with the markdown highlights query minus its `conceal_lines` (the rule
    -- that hides code-fence lines). With conceal on (render-markdown sets conceallevel=3), nvim checks
    -- that rule on every redraw by parsing each visible row separately, and each parse walks every
    -- inline injection in the buffer: streaming into a ~9k-line transcript cost ~70 ms per redraw,
    -- ~5 ms without it. render-markdown hides fence lines itself (code.border = "hide", its default),
    -- so the transcript looks the same; without render-markdown a fence shows as a blank line.
    -- Only the transcript buffer is affected; markdown files keep the stock query.
    strip_conceal_lines = false,
  },
  claude_code = {
    -- Forwarded as `--<key> <value>` to the Claude CLI on session/new and
    -- session/load via the agent SDK's `extraArgs` channel. Use `true` for
    -- boolean flags. Example:
    --   extra_args = { agent = "my-agent", verbose = true }
    -- becomes `--agent my-agent --verbose` on the underlying claude invocation.
    extra_args = nil, ---@type table<string, string|boolean>|nil
  },
  kiro_cli = {
    -- Default agent/mode for NEW kiro-cli sessions, sent as `_meta.kiro.modeId`
    -- on session/new (v3). Must be a mode the v3 engine exposes (run `/mode` to
    -- see the list; legacy-format agents need `kiro-cli agent upgrade` first).
    -- Resumed sessions keep their own mode. Example:
    --   kiro_cli = { mode = "my-agent" }
    mode = nil, ---@type string|nil
    -- Result-buffer key, on a user message, to rewind (fork at that message).
    -- Default R pairs with the transcript's r (retry): just as r is reject_once
    -- during a permission prompt and retry otherwise, R is reject_always during a
    -- prompt and rewind otherwise. Set to false to disable.
    rewind_key = "R", ---@type string|false
  },
}

M.config = vim.deepcopy(defaults)

---@type chat_ui.ChatView|nil
local _view = nil
---@type chat_ui.SidebarLayout|nil
local _sidebar = nil
---@type table|nil
M._integration = nil
---@type string|nil
M._provider = nil

---Set (or clear, with nil) the active integration. Single funnel for all
---assignments.
---@param integration table|nil
---@param provider string|nil
function M._set_integration(integration, provider)
  M._integration = integration
  M._provider = provider
end

---@param opts? table
function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", vim.deepcopy(defaults), opts or {})
  require("emeth.ui.highlights").setup()
  require("emeth.acp").setup(opts and opts.acp)
  require("emeth.commands").register_builtins()
end

---Resolve which provider to use, then call `cb` with it: explicit arg >
---`default_provider` > ask. The built-in providers are always configured, so
---without a default there is never an obvious single choice; the picker lists
---every configured provider, marking the ones whose command isn't on PATH.
---Cancelling the picker does nothing.
---@param provider? string
---@param cb fun(provider: string)
local function with_provider(provider, cb)
  provider = provider or M.config.default_provider
  if provider then
    cb(provider)
    return
  end
  local providers = require("emeth.acp").config.providers
  local names = vim.tbl_keys(providers)
  table.sort(names)
  vim.ui.select(names, {
    prompt = "Emeth provider (set default_provider to skip this):",
    format_item = function(name)
      local command = providers[name].command
      local found = type(command) == "string" and vim.fn.executable(command) == 1
      return found and name or (name .. "  (" .. tostring(command) .. " not found)")
    end,
  }, function(choice)
    if choice then
      -- After the picker has closed, so the sidebar opens on a settled layout.
      vim.schedule(function()
        cb(choice)
      end)
    end
  end)
end

---Ensure the sidebar is open with the given view.
local function ensure_sidebar_open()
  if not _view then
    _view = require("emeth.ui.chat_view"):new({ config = M.config })
  end
  if not _sidebar then
    _sidebar = require("emeth.layout.sidebar"):new(M.config)
  end
  if not _sidebar:is_open() then
    _sidebar:open(_view)
    if _sidebar.result_win then
      require("emeth.ui.winbar").attach(_sidebar.result_win, _sidebar.input_win)
      -- A window opened mid-turn has to be told where things stand.
      if M._integration and M._integration.resync_winbar then
        M._integration.resync_winbar()
      end
      local lc = vim.api.nvim_buf_line_count(_view.result_buf)
      pcall(vim.api.nvim_win_set_cursor, _sidebar.result_win, { lc, 0 })
    end
  end
end

---Open the sidebar and bring up a fresh session + integration for `provider`,
---registered as the active one. Shared by connect and resume, which differ
---only in what they ask the integration to do next.
---@param provider string
---@return table integration
local function start_integration(provider)
  ensure_sidebar_open()
  local session = require("emeth.acp").create_session(provider)
  local integration = require("emeth.integrations.acp").setup_integration(assert(_view), session)
  M._set_integration(integration, provider)
  return integration
end

---Forget a session the agent could not load. Its id is in our index but not in
---the agent's store (created and abandoned before we recorded on first prompt, or
---aged out of the agent's own retention), and it will fail identically forever.
---Only a failed *load* evicts: when the agent itself failed to start (`stage ==
---"connect"`, e.g. npx offline), the session is fine and must survive the retry.
---A provider may narrow eviction further with its `unloadable` predicate (see
---acp.ProviderConfig): with one set, only the errors it calls definitive evict.
---Defined ahead of `connect`, whose auto-resume uses it.
---@param session_id string
---@param provider? string  The session's provider; falls back to the active one
---@return fun(err: any, stage?: "connect"|"load")
local function forget_unloadable(session_id, provider)
  return function(err, stage)
    if err and stage ~= "connect" then
      provider = provider or M._provider
      local cfg = provider and require("emeth.acp").config.providers[provider]
      local unloadable = cfg and cfg.unloadable
      if not unloadable or unloadable(err) then
        require("emeth.sessions").remove(session_id)
      end
    end
  end
end

---Resume retry (T10). A load can fail because the id we hold is a handle
---whose binding is gone — the agent-side ledger trimmed its row (§2.3); the
---failure is retryable and D4 keeps the entry, so nothing is lost. When the
---entry carries a durable `agent_session_id` that differs from the id tried,
---retry the load by that id ONCE. On success the live session now runs on the
---durable id, so re-key the entry to it: the live id then equals the entry id
---and every id-keyed invariant (the active-session delete guard, the picker,
---the next resume) holds. Everything else passes through untouched: a
---connect-stage failure (the agent did not start), an entry without a
---differing durable id, and a failed retry behave exactly as before — the
---retry only turns failures into successes, never changes what a failure
---looks like, and D4 still decides eviction on the original error.
---@param integration table  the integration loading; its `connect_and_load` is the retry vehicle
---@param session_id string  the id the entry is keyed by
---@param cb fun(err: any, stage?: "connect"|"load")
---@return fun(err: any, stage?: "connect"|"load")
local function with_resume_retry(integration, session_id, cb)
  local retried = false
  return function(err, stage)
    if not err or retried or stage == "connect" or not integration.connect_and_load then
      cb(err, stage)
      return
    end
    local entry = require("emeth.sessions").get(session_id)
    local durable = entry and entry.agent_session_id
    if type(durable) ~= "string" or durable == "" or durable == session_id then
      cb(err, stage)
      return
    end
    retried = true
    integration.connect_and_load(durable, function(rerr)
      if rerr then
        -- The retry failed too: report the original failure unchanged.
        cb(err, stage)
        return
      end
      require("emeth.sessions").rekey(session_id, durable)
      cb(nil)
    end)
  end
end

---Wrap a resume callback so an optional `on_done` fires once when the
---lifecycle settles, after the wrapped callback has run. `with_resume_retry`
---calls its inner callback exactly once; the one-shot guard just pins that
---contract against future changes.
---@param cb fun(err: any, stage?: "connect"|"load")
---@param on_done fun(err?: any)?
---@return fun(err: any, stage?: "connect"|"load")
local function done_cb(cb, on_done)
  if not on_done then
    return cb
  end
  local fired = false
  return function(err, stage)
    cb(err, stage)
    if not fired then
      fired = true
      on_done(err)
    end
  end
end

---Connect to a provider, setting up the integration and session.
---@param provider string
---@param opts? { fresh?: boolean }
local function connect(provider, opts)
  opts = opts or {}
  local integration = start_integration(provider)

  local resumed = false
  if not opts.fresh and M.config.resume_last_session then
    local Sessions = require("emeth.sessions")
    local last = Sessions.list(vim.fn.getcwd(), provider)[1]
    if last then
      resumed = true
      integration.connect_and_load(
        last.session_id,
        with_resume_retry(integration, last.session_id, forget_unloadable(last.session_id, provider))
      )
    end
  end
  if not resumed then
    integration.connect()
  end
end

---Open the chat sidebar, optionally with a specific provider.
---@param provider? string
---@param opts? { fresh?: boolean }  fresh=true forces a new session (skip resume)
function M.open(provider, opts)
  opts = opts or {}

  -- Switch provider if a different one was requested
  if provider and M._integration and provider ~= M._provider then
    M._integration.disconnect()
    M._set_integration(nil, nil)
  end

  -- Already connected — start a new session if fresh was requested, else focus
  if M._integration then
    ensure_sidebar_open()
    if opts.fresh and M._integration.new_session then
      M._integration.new_session()
    end
    if _sidebar then
      _sidebar:focus_input()
    end
    return
  end

  with_provider(provider, function(resolved)
    connect(resolved, opts)
  end)
end

function M.close()
  if M._closing then
    return
  end
  M._closing = true
  if M._integration and M._integration.disconnect then
    M._integration.disconnect()
  end
  M._set_integration(nil, nil)
  if _sidebar then
    _sidebar:close()
  end
  if _view and _view.detach then
    _view:detach()
  end
  _sidebar = nil
  _view = nil
  M._closing = false
end

function M.toggle(provider)
  if _sidebar and _sidebar:is_open() then
    -- No Winbar.detach(): it resets state a still-running session owns.
    _sidebar:close()
  else
    M.open(provider)
  end
end

---Toggle tmux-style zoom of the emeth sidebar (grow to fill the screen / back).
function M.zoom()
  if _sidebar and _sidebar:is_open() then
    _sidebar:toggle_zoom()
  else
    vim.notify("[emeth] No active chat. Open one first with :Emeth", vim.log.levels.WARN)
  end
end

---Resume a specific session by ID. If the integration is already running, load
---into it; otherwise spin up the provider first (same as :Emeth + auto-resume
---but targeting a specific session instead of "most recent").
---@param session_id string
---@param provider? string
---@param opts? table  `{ on_done?: fun(err?: any) }` — fired once when the
---resume lifecycle settles (after any retry), for callers that need a
---completion hook.
function M.resume(session_id, provider, opts)
  -- A session belongs to the provider that created it. Prefer the recorded
  -- provider (over the caller's hint, over whatever is connected) so resuming by
  -- id never loads it into the wrong agent — which would fail the load and evict
  -- the entry via forget_unloadable. The history picker relies on this when the
  -- chosen session belongs to a provider other than the connected one.
  local entry = require("emeth.sessions").get(session_id)
  provider = (entry and entry.provider) or provider
  local on_done = opts and opts.on_done

  if M._integration then
    -- Wrong agent connected: tear it down so we rebuild the right one below.
    if provider and provider ~= M._provider then
      M._integration.disconnect()
      M._set_integration(nil, nil)
    elseif M._integration.load_session then
      ensure_sidebar_open()
      M._integration.load_session(
        session_id,
        with_resume_retry(M._integration, session_id, done_cb(forget_unloadable(session_id, provider), on_done))
      )
      return
    end
  end

  with_provider(provider, function(resolved)
    local integration = start_integration(resolved)
    integration.connect_and_load(
      session_id,
      with_resume_retry(integration, session_id, done_cb(forget_unloadable(session_id, resolved), on_done))
    )
  end)
end

---Pick a session from any directory and resume it there.
---
---Changes the working directory to the session's own before resuming. The agent
---is handed `getcwd()` on `session/load`, and emeth's @-mention completion globs
---it too, so both are only correct once nvim has moved -- and the session is
---meaningless outside the tree it ran in.
---
---Deliberately not gated on an active integration: the case this exists for is
---opening nvim somewhere and wanting a conversation that lived elsewhere.
function M.history()
  require("emeth.ui.session_picker").open(function(entry)
    if require("emeth.validity").is_remote(entry.provider) then
      -- The cwd is on the agent's host; there is nothing to `cd` into here.
      M.resume(entry.session_id, entry.provider)
      return
    end
    if vim.fn.isdirectory(entry.cwd or "") ~= 1 then
      vim.notify("[emeth] Directory no longer exists: " .. (entry.cwd or "?"), vim.log.levels.WARN)
      return
    end
    local ok, err = pcall(vim.cmd.cd, vim.fn.fnameescape(entry.cwd))
    if not ok then
      vim.notify("[emeth] Could not enter " .. entry.cwd .. ": " .. tostring(err), vim.log.levels.ERROR)
      return
    end
    -- `resume` honours the session's recorded provider, rebuilding the right
    -- agent when it differs from the one currently connected.
    M.resume(entry.session_id, entry.provider)
  end, { on_destroy = M.destroy_session })
end

---Delete a session everywhere emeth can reach it: always from the local index
---(authoritative for what the picker shows), and from the agent too when a live
---client of that provider is connected and advertises `session/delete`. The
---active session is refused — deleting the history out from under a live
---conversation is never what the keystroke meant.
---@param entry table
---@return boolean ok, string? reason
function M.destroy_session(entry)
  -- The active-session guard reads the integration's documented `session_id()`
  -- surface — the id is all the guard needs. It deliberately does not reach for
  -- the session object: the integration table never exposed one (T30/F1 — the
  -- old `.session` read was always nil, so neither branch below ever fired).
  local integration = M._integration
  local active_id = integration and integration.session_id and integration.session_id()
  if active_id and active_id == entry.session_id then
    return false, "cannot delete the active session"
  end
  require("emeth.sessions").remove(entry.session_id)
  -- Best-effort agent-side delete: only when the connected provider matches, and
  -- only reported on failure. The index removal above stands regardless.
  if integration and integration.delete_session and M._provider == entry.provider then
    integration.delete_session(entry.session_id, function(err)
      if err then
        vim.schedule(function()
          vim.notify("[emeth] agent-side delete failed: " .. require("emeth.util").fmt_err(err), vim.log.levels.WARN)
        end)
      end
    end)
  end
  return true
end

function M.cancel()
  if M._integration and M._integration.cancel then
    M._integration.cancel()
  end
end

---Send the current visual selection to the chat as a fenced code block, headed by a mention of where it
---came from (`@path:L10-L20`), so the agent gets the file and the exact lines along with the text.
function M.send_selection()
  if not M._integration then
    vim.notify("[emeth] No active chat. Open one first with :Emeth", vim.log.levels.WARN)
    return
  end
  local from, to = vim.fn.getpos("v"), vim.fn.getpos(".")
  local lines = vim.fn.getregion(from, to, { type = vim.fn.mode() })
  if #lines == 0 then
    return
  end
  local name = vim.api.nvim_buf_get_name(0)
  local header
  if name ~= "" and vim.fn.filereadable(name) == 1 then
    header = require("emeth.mentions").format(name, math.min(from[2], to[2]), math.max(from[2], to[2])) .. ":"
  else
    header = "From " .. (name ~= "" and vim.fn.fnamemodify(name, ":.") or "[No Name]") .. ":"
  end
  assert(_view):append_fenced({ header }, lines)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<Esc>", true, false, true), "nx", false)
  M.open()
end

---@return chat_ui.SidebarLayout|nil
function M.get_sidebar()
  return _sidebar
end

return M
