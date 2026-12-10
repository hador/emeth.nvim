--- ChatView — owns result buffer + input buffer, manages messages and rendering.

local Line = require("emeth.ui.line")
local Message = require("emeth.message") -- no deps; no cycle
local PasteFold = require("emeth.ui.paste_fold")
local Render = require("emeth.ui.render")
local Timestamps = require("emeth.ui.timestamps")
local HL = require("emeth.ui.highlights")
-- Right-aligned, but never over the text: past the end of a line too long for it (nvim 0.11+).
local RIGHT = vim.fn.has("nvim-0.11") == 1 and "eol_right_align" or "eol"

local api = vim.api

-- Keys bound once for transient prompts (permission requests, elicitations) and
-- never created or deleted at runtime: a prompt that bound its own keys and
-- deleted them on resolve would destroy whatever permanent binding shared that
-- key -- this is how answering a permission request used to delete `r`, the retry
-- binding, for the rest of the session. A prompt registers a claim instead and
-- the dispatch consults it before the key's own default.
--
-- Option slots carry a prompt's choices; the confirm key is separate because it
-- means "act on the row under the cursor", not "pick option 5".
local PROMPT_OPTION_KEYS = { "a", "A", "r", "R" }
local PROMPT_CONFIRM_KEY = "<CR>"

---@class chat_ui.ChatView
---@field result_buf number
---@field input_buf number
---@field messages chat_ui.Message[]
---@field on_submit fun(text: string)|nil
---@field integration table|nil
---@field _config chat_ui.Config
---@field _augroup integer  owns the view's buffer-local autocmds; cleared per view
---@field _ns_id number
---@field _scroll boolean
---@field _mention_at? integer[]  {row, col} (0-based) of the `@` that opened the mention picker
---@field _mention_skip_tick? integer  input changedtick of insert_mention's own edit (not a typed `@`)
---@field _pastes table<integer, { text: string, placeholder: string, mark: integer }>
---@field _paste_ns integer
---@field _paste_seq integer
---@field _line_to_msg table<integer, chat_ui.Message>  buffer row (1-based) -> message
---@field _line_to_msg_max? integer  highest row populated in _line_to_msg
---@field _prompt_key_owners { owner: string, keys: table<string, fun(): boolean?> }[]
---@field _permanent_keys table<string, true>  prompt keys bound once for the view's life
---@field _key_fallback table<string, fun()>  a permanent key's default when nothing claims it
---@field _actions? table<string, chat_ui.MessageAction>  provider actions by key
---@field _line_cache table<string, integer>  uuid -> rows it occupies in the buffer
---@field _dirty table<string, true>  uuid -> re-render on next paint
---@field _dirty_all? boolean  re-render everything on next paint
---@field _dirty_from? integer  first message index that may have changed
---@field _render_pending? boolean
---@field _render_timer? uv.uv_timer_t  a held paint waiting out its interval
---@field _holds? integer  outstanding hold_render() calls
---@field _follow_end? boolean  follow_end() asked; cleared by the first paint outside a hold
---@field _at_end? table<integer, true>  windows whose cursor was on the last row when this paint began
---@field _last_paint? integer  vim.uv.now() of the last paint
---@field _message_time? number|false  set_message_time(): the time messages added now take
local ChatView = {}
ChatView.__index = ChatView

---True if the user message has any expandable details to show on K.
---@param msg chat_ui.Message
---@return boolean
local function has_user_details(msg)
  local m = msg.metadata or {}
  return (m.selected_files and #m.selected_files > 0) or m.mode ~= nil or m.model ~= nil
end

---@param opts? { config: chat_ui.Config, on_submit?: fun(text: string) }
---@return chat_ui.ChatView
function ChatView:new(opts)
  opts = opts or {}
  local function get_or_create_buf(name)
    local existing = vim.fn.bufnr(name)
    if existing ~= -1 and api.nvim_buf_is_valid(existing) then
      return existing
    end
    local buf = api.nvim_create_buf(false, true)
    api.nvim_set_option_value("buftype", "nofile", { buf = buf })
    api.nvim_set_option_value("swapfile", false, { buf = buf })
    api.nvim_buf_set_name(buf, name)
    return buf
  end

  local result_buf = get_or_create_buf("emeth://result")
  api.nvim_set_option_value("modifiable", false, { buf = result_buf })

  local input_buf = get_or_create_buf("emeth://input")

  local view = setmetatable({
    result_buf = result_buf,
    input_buf = input_buf,
    -- The buffers above are found by name and outlive any one view (a new
    -- ChatView is built after every :EmethClose), so the view's buffer-local
    -- autocmds live in a group each new view clears. Otherwise every reopen
    -- stacks another copy, the old ones still closed over a dead view.
    _augroup = api.nvim_create_augroup("emeth_chat_view", { clear = true }),
    messages = {},
    on_submit = opts.on_submit,
    integration = nil,
    _config = opts.config,
    _ns_id = api.nvim_create_namespace("emeth_render"),
    _scroll = true,
    _line_to_msg = {},
    _line_cache = {},
    _dirty = {},
    _dirty_from = nil,
    _pastes = {}, -- id → { text, placeholder, mark } for folded large pastes
    _paste_ns = api.nvim_create_namespace("emeth_input_paste"),
    _paste_seq = 0,
  }, ChatView)

  -- Repaints the contextual help for the cursor row; assigned with the hint
  -- autocmd below. Forward-declared because K (via invalidate_msg) must redraw
  -- it after a toggle, and the hint text depends on the state K just flipped.
  local refresh_hint ---@type fun(force: boolean)|nil

  -- Re-render one message in place after K (or any local toggle) changed it.
  local function invalidate_msg(msg)
    view._dirty[msg.uuid] = true
    for i, m in ipairs(view.messages) do
      if m == msg then
        view._dirty_from = view._dirty_from and math.min(view._dirty_from, i) or i
        break
      end
    end
    view._scroll = false
    view:_render()
    view._scroll = true
    if refresh_hint and api.nvim_get_current_buf() == result_buf then
      refresh_hint(true)
    end
  end

  -- `a`/`A`/`R` need no fallback: result_buf is nomodifiable, so their normal
  -- meaning (enter insert/replace) cannot work here anyway.
  local PROMPT_KEYS = vim.list_extend({ PROMPT_CONFIRM_KEY }, PROMPT_OPTION_KEYS)
  view._prompt_key_owners = {} ---@type { owner: string, keys: table<string, fun(): boolean?> }[]

  ---Default action for a prompt key when no prompt claimed it.
  local prompt_key_fallback = {
    r = function()
      -- Retry: resend the user prompt under the cursor.
      local row = api.nvim_win_get_cursor(0)[1]
      local msg = view._line_to_msg[row]
      if msg and msg.role == "user" and view.on_submit then
        local text = msg:text()
        if text ~= "" then
          view.on_submit(text)
          vim.schedule(function()
            local lc = api.nvim_buf_line_count(result_buf)
            pcall(api.nvim_win_set_cursor, 0, { lc, 0 })
          end)
        end
      end
    end,
    ["<CR>"] = function()
      -- Preserve the builtin line-down motion when nothing is being asked.
      pcall(vim.cmd, "normal! \r")
    end,
  }

  view._key_fallback = prompt_key_fallback
  view._permanent_keys = {}
  for _, key in ipairs(PROMPT_KEYS) do
    view._permanent_keys[key] = true
    api.nvim_buf_set_keymap(result_buf, "n", key, "", {
      noremap = true,
      silent = true,
      callback = function()
        view:_dispatch_key(key)
      end,
    })
  end

  api.nvim_buf_set_keymap(result_buf, "n", "K", "", {
    noremap = true,
    silent = true,
    callback = function()
      local row = api.nvim_win_get_cursor(0)[1]
      local msg = view._line_to_msg[row]
      if not msg then
        return
      end

      -- Generic expand hook: a message can carry its own toggle (set by whoever
      -- built it) so this file doesn't need to know every expandable kind.
      if msg.metadata and type(msg.metadata.on_expand) == "function" then
        msg.metadata.on_expand(msg)
        invalidate_msg(msg)
        return
      end

      if msg.role == "user" and has_user_details(msg) then
        msg._show_details = not msg._show_details
        invalidate_msg(msg)
        return
      end

      if Render.foldable(msg) then
        -- Toggle away from what's on screen, not from `_expanded` itself: a
        -- small diff or a short thought renders expanded while still nil, so
        -- flipping the raw field would leave it expanded and make K look broken.
        msg.metadata._expanded = not Render.is_expanded(msg)
        invalidate_msg(msg)
        return
      end
    end,
  })

  -- Edit: put user prompt back in input buffer for modification
  api.nvim_buf_set_keymap(result_buf, "n", "e", "", {
    noremap = true,
    silent = true,
    callback = function()
      local row = api.nvim_win_get_cursor(0)[1]
      local msg = view._line_to_msg[row]
      if msg and msg.role == "user" then
        api.nvim_buf_set_lines(view.input_buf, 0, -1, false, vim.split(msg:text(), "\n"))
        view:focus_input()
      end
    end,
  })

  -- Contextual help: show available keybinds as virtual text on the
  -- message's "primary" line — the line where the user actually looks. For
  -- user messages that's the first content line (`> text`); for everything
  -- else it's the first row of the message.
  local help_ns = api.nvim_create_namespace("emeth_help_hints")

  ---@param msg chat_ui.Message
  ---@param cursor_row number  1-based buffer row currently under the cursor
  ---@return number  1-based buffer row to anchor the hint on
  local function primary_row_for(msg, cursor_row)
    local first = view:_first_row(msg, cursor_row)
    -- Walk forward to the message's last row.
    local last = cursor_row
    local total = api.nvim_buf_line_count(result_buf)
    while last < total and view._line_to_msg[last + 1] == msg do
      last = last + 1
    end
    -- For user messages, prefer the first `> ` content line.
    if msg.role == "user" then
      for r = first, last do
        local line = api.nvim_buf_get_lines(result_buf, r - 1, r, false)[1] or ""
        if line:sub(1, 2) == "> " then
          return r
        end
      end
    end
    return first
  end

  local last_anchor_row = nil
  ---@param force boolean  repaint even when the cursor stayed on the same message
  refresh_hint = function(force)
    local row = api.nvim_win_get_cursor(0)[1]
    local msg = view._line_to_msg[row]
    local anchor_row = msg and primary_row_for(msg, row) or nil
    if anchor_row == last_anchor_row and not force then
      return
    end
    last_anchor_row = anchor_row
    api.nvim_buf_clear_namespace(result_buf, help_ns, 0, -1)
    if not msg then
      return
    end
    local hints = {}
    if msg.role == "user" then
      hints[#hints + 1] = "r: retry"
      hints[#hints + 1] = "e: edit"
      if has_user_details(msg) then
        hints[#hints + 1] = "K: " .. (msg._show_details and "hide" or "show") .. " details"
      end
    end
    if Render.foldable(msg) then
      -- What's on screen, as K itself decides: a small diff or a short
      -- thought renders expanded while `_expanded` is still nil.
      hints[#hints + 1] = "K: " .. (Render.is_expanded(msg) and "collapse" or "expand")
    elseif msg.metadata and type(msg.metadata.on_expand) == "function" then
      -- A prompt with more to show (e.g. an elicitation's full field list);
      -- its toggle state lives with its owner, so name the action, not a state.
      hints[#hints + 1] = "K: details"
    end
    -- Provider-registered actions (e.g. kiro's rewind) contribute their hints
    -- for the messages they apply to.
    for _, a in pairs(view._actions or {}) do
      if a.hint and (not a.when or a.when(msg)) then
        hints[#hints + 1] = a.hint
      end
    end
    if #hints > 0 and anchor_row then
      api.nvim_buf_set_extmark(result_buf, help_ns, anchor_row - 1, 0, {
        virt_text = { { "  [" .. table.concat(hints, ", ") .. "]", "Comment" } },
        virt_text_pos = "eol",
      })
    end
  end
  api.nvim_create_autocmd("CursorMoved", {
    group = view._augroup,
    buffer = result_buf,
    callback = function()
      assert(refresh_hint)(false)
    end,
  })

  view:_setup_input()
  return view
end

---The time messages added from now on were produced at, until set back to nil: an update's own time
---(epoch seconds), or false when it has none and is replayed history (the arrival time would be wrong).
---nil: messages keep their creation time (Message:new), right for live content.
---@param at number|false|nil
function ChatView:set_message_time(at)
  self._message_time = at
end

---@param msg chat_ui.Message
function ChatView:_stamp(msg)
  if self._message_time ~= nil then
    msg:set_time(self._message_time or nil)
  end
end

---@param msg chat_ui.Message
function ChatView:add_message(msg)
  self:_stamp(msg)
  self.messages[#self.messages + 1] = msg
  local idx = #self.messages
  self._dirty_from = self._dirty_from and math.min(self._dirty_from, idx) or idx
  self:_schedule_render()
end

---@class chat_ui.NoticeOpts
---@field check? fun(): boolean  evaluated at append time; false suppresses the notice
---@field metadata? chat_ui.MessageMetadata
---Post a non-interactive informational notice in the transcript: errors,
---cancellation markers, rate limits, announcements. This is the single path
---for "the system says something"; INTERACTIVE prompts (tool permissions,
---elicitation) do not go through here — they ride the prompt queue.
---
---Scheduling contract: the append is always deferred one main-loop tick
---(vim.schedule), so callers may invoke it from any context and never need
---to schedule themselves. Order among notices is call order; a notice lands
---after any synchronous work the caller does in the current tick.
---@param text string  the notice body, fully composed by the caller (multi-line ok)
---@param opts? chat_ui.NoticeOpts
function ChatView:notice(text, opts)
  opts = opts or {}
  vim.schedule(function()
    if opts.check and not opts.check() then
      return -- stale: the condition the notice belonged to no longer holds
    end
    self:add_message(Message:new("system", text, opts.metadata))
  end)
end

---Insert `msg` directly after the message `after_uuid` (appends when that
---message is gone). Lets nested content stay next to its parent while the
---conversation keeps growing below it.
---@param after_uuid string
---@param msg chat_ui.Message
function ChatView:insert_message_after(after_uuid, msg)
  self:_stamp(msg)
  for i, m in ipairs(self.messages) do
    if m.uuid == after_uuid then
      table.insert(self.messages, i + 1, msg)
      -- A hidden message adds no rows (see update_message).
      if msg.visible ~= false then
        self._dirty_from = self._dirty_from and math.min(self._dirty_from, i + 1) or i + 1
        self:_schedule_render()
      end
      return
    end
  end
  self:add_message(msg)
end

---@param uuid string
---@param msg_or_fn chat_ui.Message|fun(msg: chat_ui.Message)
---@param opts? { defer_render?: boolean }  defer_render: apply the mutation and
---  mark the message dirty, but don't schedule a render -- the caller will call
---  flush() later. Lets a high-frequency streamer (e.g. a tool body arriving
---  chunk-by-chunk) coalesce many updates into one render on a timer, so the
---  visible transcript never re-renders faster than it's worth. The model is
---  still updated synchronously, so get_message() sees fresh data immediately.
function ChatView:update_message(uuid, msg_or_fn, opts)
  for i, m in ipairs(self.messages) do
    if m.uuid == uuid then
      if type(msg_or_fn) == "function" then
        msg_or_fn(m)
      else
        self.messages[i] = msg_or_fn
        -- A replacement with a new uuid inherits the old one's rows.
        if msg_or_fn.uuid ~= uuid then
          self._line_cache[msg_or_fn.uuid] = self._line_cache[uuid]
          self._line_cache[uuid] = nil
          uuid = msg_or_fn.uuid
        end
      end
      -- Dirty even when hidden: it renders nothing, but its update may have
      -- shown others (a hidden nested card expanding its children).
      self._dirty[uuid] = true
      self._dirty_from = self._dirty_from and math.min(self._dirty_from, i) or i
      if not (opts and opts.defer_render) then
        self:_schedule_render()
      end
      return
    end
  end
end

--- Render any pending deferred updates now (coalesced onto the next tick).
--- No-op if nothing is dirty. Pairs with update_message(..., {defer_render=true}).
function ChatView:flush()
  if self._dirty_from then
    self:_schedule_render()
  end
end

function ChatView:clear()
  self.messages = {}
  self._line_cache = {}
  self._dirty = {}
  self._dirty_from = nil
  self:_render()
end

function ChatView:invalidate()
  self._dirty_all = true
  self._dirty_from = 1
  self:_schedule_render()
end

---@return chat_ui.Message[]
function ChatView:get_messages()
  return self.messages
end

function ChatView:get_message(uuid)
  for _, msg in ipairs(self.messages) do
    if msg.uuid == uuid then
      return msg
    end
  end
end

---Whether the transcript is currently on screen. A prompt that blocks the agent
---is invisible when it isn't, so callers use this to nudge out of band.
---@return boolean
function ChatView:is_visible()
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == self.result_buf then
      return true
    end
  end
  return false
end

---The keys bound for transient prompts, in preference order. A prompt must claim
---from this set — a claim on anything else is never dispatched, which would leave
---whatever it was offering unanswerable. `<CR>` is excluded: it is the confirm
---key, not an option slot.
---@return string[]
function ChatView:prompt_keys()
  return vim.deepcopy(PROMPT_OPTION_KEYS)
end

---Move focus to the input box and start insert mode.
---@param insert? boolean  enter insert mode (default true)
---@return boolean focused  false when the input window isn't currently shown
function ChatView:focus_input(insert)
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == self.input_buf then
      vim.api.nvim_set_current_win(win)
      if insert ~= false then
        vim.cmd("startinsert!")
      end
      return true
    end
  end
  return false
end

---Claim keys for a transient prompt. `keys` maps a key to a handler; returning
---`false` declines the press so it falls through to the next owner or to the
---key's default. The keys must come from the set bound at construction
---(`a`, `A`, `r`, `R`, `<CR>`) — nothing is bound or unbound at runtime, so a
---prompt can never destroy a permanent binding it happens to share.
---@param owner string
---@param keys table<string, fun(): boolean?>
function ChatView:set_prompt_keys(owner, keys)
  self:clear_prompt_keys(owner)
  self._prompt_key_owners[#self._prompt_key_owners + 1] = { owner = owner, keys = keys }
end

---Drop a prompt's key claims.
---@param owner string
function ChatView:clear_prompt_keys(owner)
  for i = #self._prompt_key_owners, 1, -1 do
    if self._prompt_key_owners[i].owner == owner then
      table.remove(self._prompt_key_owners, i)
    end
  end
end

---@class chat_ui.MessageAction
---@field key string
---@field hint? string
---@field when? fun(msg: chat_ui.Message): boolean
---@field run fun(msg: chat_ui.Message)

---The single dispatch path for a result-buffer key, in priority order: an
---active transient prompt's claim (first registration wins, so two prompts
---claiming one key stay deterministic), then a provider action whose `when`
---matches the message under the cursor, then the key's own default. So `R` is
---reject_always while a permission is pending, kiro's rewind on a user message
---otherwise -- the way `r` is reject_once during a prompt and retry otherwise.
---@param key string
function ChatView:_dispatch_key(key)
  for _, entry in ipairs(self._prompt_key_owners or {}) do
    local fn = entry.keys[key]
    if fn and fn() ~= false then
      return
    end
  end
  local action = self._actions and self._actions[key]
  if action then
    local msg = self:cursor_message_line()
    if msg and (not action.when or action.when(msg)) then
      action.run(msg)
      return
    end
  end
  local fallback = self._key_fallback[key]
  if fallback then
    fallback()
  end
end

---Register a per-message transcript action: `opts.key` runs `opts.run(msg)` for
---the message under the cursor when `opts.when(msg)` holds, and `opts.hint`
---shows in the contextual help for matching messages. Lets a provider extension
---add actions (e.g. kiro's rewind) without this file knowing them. A key that is
---already one of the permanent prompt keys keeps its keymap and just gains the
---action in `_dispatch_key`; any other key gets a keymap of its own.
---@param opts chat_ui.MessageAction
function ChatView:add_action(opts)
  self._actions = self._actions or {}
  self._actions[opts.key] = opts
  if self._permanent_keys[opts.key] then
    return
  end
  if self.result_buf and vim.api.nvim_buf_is_valid(self.result_buf) then
    vim.api.nvim_buf_set_keymap(self.result_buf, "n", opts.key, "", {
      noremap = true,
      silent = true,
      callback = function()
        self:_dispatch_key(opts.key)
      end,
    })
  end
end

---Remove an action registered with `add_action` (dispatch entry + hint). A
---permanent prompt key keeps its keymap -- deleting it would strand the prompt
---slot (e.g. `R` = reject_always) for as long as the view lives, which outlasts
---a provider switch; only a keymap `add_action` created is deleted.
---@param key string
function ChatView:remove_action(key)
  if self._actions then
    self._actions[key] = nil
  end
  if self._permanent_keys[key] then
    return
  end
  if self.result_buf and vim.api.nvim_buf_is_valid(self.result_buf) then
    pcall(vim.api.nvim_buf_del_keymap, self.result_buf, "n", key)
  end
end

---The message under the cursor plus the cursor's 1-based line offset within it.
---
---Lets a caller act on a specific *line* of a multi-line message (e.g. picking
---the option the cursor sits on) without knowing where that message was laid
---out. Returns nil when the cursor isn't in the result window or is on a row no
---message owns (blank separators between messages).
---
---Only meaningful while the result buffer is the current one — it reads the
---cursor from the current window, matching the buffer-local keymaps that call it.
---@return chat_ui.Message|nil msg, integer|nil offset
function ChatView:cursor_message_line()
  if vim.api.nvim_get_current_buf() ~= self.result_buf then
    return nil, nil
  end
  local row = vim.api.nvim_win_get_cursor(0)[1]
  local msg = self._line_to_msg[row]
  if not msg then
    return nil, nil
  end
  return msg, row - self:_first_row(msg, row) + 1
end

---The buffer row where `msg` starts, walking back from a row inside it.
---@param msg chat_ui.Message
---@param row integer  1-based row known to belong to `msg`
---@return integer
function ChatView:_first_row(msg, row)
  local first = row
  while first > 1 and self._line_to_msg[first - 1] == msg do
    first = first - 1
  end
  return first
end

---Split rendered lines with embedded "\n" into one Line per buffer row.
---@param raw_lines chat_ui.Line[]
---@return chat_ui.Line[]
local function expand(raw_lines)
  local out = {}
  for _, line in ipairs(raw_lines) do
    local has_nl = false
    for _, s in ipairs(line.sections) do
      if s[1]:find("\n", 1, true) then
        has_nl = true
        break
      end
    end
    if not has_nl then
      out[#out + 1] = line
    else
      local rows = { {} }
      for _, s in ipairs(line.sections) do
        local parts = vim.split(s[1], "\n", { plain = true })
        for pi, part in ipairs(parts) do
          if pi > 1 then
            rows[#rows + 1] = {}
          end
          rows[#rows][#rows[#rows] + 1] = { part, s[2] }
        end
      end
      for _, row in ipairs(rows) do
        out[#out + 1] = Line:new(row, line.line_hl)
      end
    end
  end
  return out
end
ChatView._expand = expand

---While held, paint at most this often (ms).
ChatView.HELD_PAINT_MS = 500

function ChatView:_schedule_render()
  if self._render_pending then
    return
  end
  self._render_pending = true
  local function paint()
    self._render_timer = nil
    self._render_pending = false
    self:_render()
  end
  local wait = 0
  if (self._holds or 0) > 0 and self._last_paint then
    wait = ChatView.HELD_PAINT_MS - (vim.uv.now() - self._last_paint)
  end
  if wait > 0 then
    self._render_timer = vim.defer_fn(paint, wait)
  else
    vim.schedule(paint)
  end
end

---Paint at most every `HELD_PAINT_MS` until the returned release is called (holds nest; the
---release is idempotent). For a session load: its replay arrives as thousands of updates over
---several event-loop ticks, and every paint is followed by a redraw whose cost grows with the
---transcript (nvim's treesitter highlighter re-parses each visible row of a concealing window,
---walking every injection in the buffer, and re-parses the tree after each write). Painting per
---tick made a ~3.7k-update load cost ~8 s of CPU; painting at this interval keeps it bounded by
---the load's duration instead of its update count. The first paint is immediate, and so is the
---one after the last release.
---@return fun() release
function ChatView:hold_render()
  if (self._holds or 0) == 0 then
    self._last_paint = nil -- measured from the hold, not from a paint before it (e.g. a load's clear)
  end
  self._holds = (self._holds or 0) + 1
  local released = false
  return function()
    if released then
      return
    end
    released = true
    self._holds = self._holds - 1
    if self._holds > 0 then
      return
    end
    -- A paint waiting out the interval goes now instead.
    if self._render_timer then
      self._render_timer:stop()
      if not self._render_timer:is_closing() then
        self._render_timer:close()
      end
      self._render_timer = nil
      self._render_pending = false
    end
    if self._dirty_from then
      self:_schedule_render()
    end
  end
end

---Run `fn` with conceallevel 0 on every window showing `buf`, restoring each afterwards (without firing
---OptionSet). With conceallevel > 0, nvim's treesitter highlighter re-parses the changed rows (injections
---included) synchronously on every buffer write, for queries that hide lines via concealment, such as
---markdown's code fences: a load writes one message at a time, so a ~1k-event transcript paid seconds of
---parsing (1.2 s and 4.1 s measured with render-markdown's conceallevel=3; ~0.12 s without). Nothing
---redraws in between, so the toggle is invisible.
---@param buf integer
---@param fn fun()
local function without_conceal(buf, fn)
  local saved = {} ---@type table<integer, integer>
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    local level = api.nvim_get_option_value("conceallevel", { win = win })
    if level > 0 then
      saved[win] = level
      api.nvim_win_call(win, function()
        vim.cmd("noautocmd setlocal conceallevel=0")
      end)
    end
  end
  local ok, err = pcall(fn)
  for win, level in pairs(saved) do
    if api.nvim_win_is_valid(win) then
      api.nvim_win_call(win, function()
        vim.cmd("noautocmd setlocal conceallevel=" .. level)
      end)
    end
  end
  if not ok then
    error(err, 0)
  end
end
ChatView._without_conceal = without_conceal

---Follow the end of the transcript in every window showing it, focused or not, until a paint with no
---render hold outstanding has done so. For a session load: the transcript was just replaced, so where the
---cursor sat before means nothing, and the history should open at its end even when the transcript window
---has focus (the usual rule leaves a focused transcript alone, since its user may be reading).
function ChatView:follow_end()
  self._follow_end = true
end

function ChatView:_render()
  local buf = self.result_buf
  if not api.nvim_buf_is_valid(buf) then
    return
  end
  -- Windows whose cursor is on the last row keep following the end as rows arrive, focused or not (like
  -- `tail -f`): measured before this paint adds rows.
  local last = api.nvim_buf_line_count(buf)
  local at_end = {}
  for _, win in ipairs(api.nvim_list_wins()) do
    if api.nvim_win_get_buf(win) == buf and api.nvim_win_get_cursor(win)[1] >= last then
      at_end[win] = true
    end
  end
  self._at_end = at_end
  self._last_paint = vim.uv.now()
  without_conceal(buf, function()
    self:_render_rows()
  end)
end

---The body of `_render`: write the dirty messages' rows.
function ChatView:_render_rows()
  local buf = self.result_buf

  local dirty_from = self._dirty_from or 1
  local dirty_all = self._dirty_all
  local dirty = self._dirty
  self._dirty_from, self._dirty_all, self._dirty = nil, nil, {}
  local cache = self._line_cache
  local owners = self._line_to_msg
  local ns = self._ns_id

  -- Only dirty (or not yet shown) messages re-render, and only rows that differ
  -- are written: a replaced row loses every extmark on it even if its text is
  -- unchanged, which stripped render-markdown's decorations below a busy card.
  local modifiable = false
  ---Make rows [row, row + n_old) read `texts`, writing only rows that differ.
  local function write(row, n_old, texts)
    local old = n_old > 0 and api.nvim_buf_get_lines(buf, row, row + n_old, false) or {}
    local n_new = #texts
    local head = 0
    while head < n_old and head < n_new and old[head + 1] == texts[head + 1] do
      head = head + 1
    end
    local foot = 0
    while foot < n_old - head and foot < n_new - head and old[n_old - foot] == texts[n_new - foot] do
      foot = foot + 1
    end
    if head == n_old - foot and head == n_new - foot then
      return
    end
    if not modifiable then
      api.nvim_set_option_value("modifiable", true, { buf = buf })
      modifiable = true
    end
    api.nvim_buf_set_lines(buf, row + head, row + n_old - foot, false, vim.list_slice(texts, head + 1, n_new - foot))
  end

  -- Messages before dirty_from are untouched; only their row counts matter.
  local row = 0
  for i = 1, dirty_from - 1 do
    row = row + (cache[self.messages[i].uuid] or 0)
  end
  -- Times: whether a message shows one depends on the top-level message before it and on the last
  -- known time before it (see emeth.ui.timestamps).
  local ts_cfg = Timestamps.config()
  local prev, prev_at
  for i = dirty_from - 1, 1, -1 do
    local m = self.messages[i]
    if Timestamps.counts(m) then
      prev = prev or m
      if m.at then
        prev_at = m.at
        break
      end
    end
  end
  ---@param m chat_ui.Message
  local function passed(m)
    if Timestamps.counts(m) then
      prev = m
      prev_at = m.at or prev_at
    end
  end

  -- Visit every message from dirty_from on (a lookup when clean): expanding a
  -- card flips its children's `visible` without dirtying them.
  local shifted = false -- a row count changed above; owners below must move
  for i = dirty_from, #self.messages do
    local msg = self.messages[i]
    local uuid = msg.uuid
    local n_old = cache[uuid]
    if msg.visible == false then
      if n_old then
        api.nvim_buf_clear_namespace(buf, ns, row, row + n_old)
        write(row, n_old, {})
        cache[uuid] = nil
        shifted = true
      end
    elseif n_old and not dirty_all and not dirty[uuid] then
      if shifted then
        for j = row + 1, row + n_old do
          owners[j] = msg
        end
      end
      row = row + n_old
      passed(msg)
    else
      local lines = expand(Render.render_message(msg, self.messages))
      local texts = {}
      for k, line in ipairs(lines) do
        texts[k] = tostring(line)
      end
      -- Clear first, or a deletion collapses them onto the next message's row.
      if n_old then
        api.nvim_buf_clear_namespace(buf, ns, row, row + n_old)
      end
      write(row, n_old or 0, texts)
      for k, line in ipairs(lines) do
        line:set_highlights(ns, buf, row + k - 1)
        owners[row + k] = msg
      end
      if #lines > 0 then
        local marks = Timestamps.marks(msg, prev, prev_at, ts_cfg)
        if marks.right then
          api.nvim_buf_set_extmark(buf, ns, row, 0, {
            virt_text = { { marks.right, HL.MUTED } },
            virt_text_pos = RIGHT,
            hl_mode = "combine",
          })
        end
        if marks.day then
          api.nvim_buf_set_extmark(buf, ns, row, 0, {
            virt_lines = { { { "── " .. marks.day .. " ──", HL.MUTED } } },
            virt_lines_above = true,
          })
        end
      end
      passed(msg)
      if #lines ~= (n_old or 0) then
        shifted = true
      end
      -- Count only: keeping every Line[] dominated memory in long sessions.
      cache[uuid] = #lines
      row = row + #lines
    end
  end

  -- Rows past the last message: the initial empty line, or a cleared view's.
  local total = api.nvim_buf_line_count(buf)
  if total > row and not (row == 0 and total == 1 and api.nvim_buf_get_lines(buf, 0, 1, false)[1] == "") then
    api.nvim_buf_clear_namespace(buf, ns, row, -1)
    if not modifiable then
      api.nvim_set_option_value("modifiable", true, { buf = buf })
      modifiable = true
    end
    api.nvim_buf_set_lines(buf, row, -1, false, {})
  end
  if modifiable then
    api.nvim_set_option_value("modifiable", false, { buf = buf })
  end

  for j = row + 1, self._line_to_msg_max or 0 do
    owners[j] = nil
  end
  self._line_to_msg_max = row

  local at_end = self._at_end or {}
  self._at_end = nil
  if self._scroll then
    -- A follow_end() request holds until a paint outside any render hold (the load's last one) has run.
    local force = self._follow_end == true
    if force and (self._holds or 0) == 0 then
      self._follow_end = nil
    end
    vim.schedule(function()
      local cur_buf = api.nvim_get_current_buf()
      for _, win in ipairs(api.nvim_list_wins()) do
        if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
          if cur_buf ~= buf or force or at_end[win] then
            local line_count = api.nvim_buf_line_count(buf)
            -- Moving the cursor re-evaluates concealed lines too (see without_conceal).
            without_conceal(buf, function()
              pcall(api.nvim_win_set_cursor, win, { line_count, 0 })
            end)
          end
        end
      end
    end)
  end
end

--- Forget all folded-paste state and remove their placeholder extmarks.
--- Called whenever the input buffer's contents are discarded.
function ChatView:_clear_pastes()
  PasteFold.clear(self)
end

--- `lines` with every intact paste placeholder expanded back to its content.
---@param lines string[]
---@return string[]
function ChatView:_expand_pastes(lines)
  return PasteFold.expand(self, lines)
end

--- Expand the folded paste on the cursor line in place (input buffer).
---@return boolean expanded
function ChatView:expand_paste_at_cursor()
  return PasteFold.expand_at_cursor(self)
end

function ChatView:_setup_input()
  local Commands = require("emeth.commands")
  local config = self._config
  local buf = self.input_buf

  local function submit()
    if not api.nvim_buf_is_valid(buf) then
      return
    end
    local lines = self:_expand_pastes(api.nvim_buf_get_lines(buf, 0, -1, false))
    local text = vim.trim(table.concat(lines, "\n"))
    if text == "" then
      return
    end
    api.nvim_buf_set_lines(buf, 0, -1, false, {})
    self:_clear_pastes()

    local cmd_name, cmd_args = text:match("^/(%S+)%s*(.*)")
    if cmd_name then
      local cmd = Commands.get(cmd_name)
      if cmd then
        -- Deferred: the insert-mode submit keymap issues a `stopinsert` that
        -- only applies once control returns to the main loop. A command that
        -- opens a picker (vim.ui.select) synchronously would mount it while
        -- still in insert mode — its own `startinsert!` no-ops — and then the
        -- pending stopinsert kicks the user back to normal mode. One tick
        -- later, the mode has settled and the picker opens in insert mode.
        vim.schedule(function()
          cmd.execute(cmd_args, { view = self, integration = self.integration })
        end)
        return
      end
    end

    if self.on_submit then
      self.on_submit(text)
    end
  end

  local insert_key = config.mappings.submit.insert
  if insert_key then
    api.nvim_buf_set_keymap(buf, "i", insert_key, "", {
      noremap = true,
      silent = true,
      callback = function()
        vim.cmd("stopinsert")
        submit()
      end,
    })
  end

  local normal_key = config.mappings.submit.normal
  if normal_key then
    api.nvim_buf_set_keymap(buf, "n", normal_key, "", {
      noremap = true,
      silent = true,
      callback = submit,
    })
  end

  -- Expand a folded paste under the cursor back into the buffer in place. The
  -- block isn't a real vim fold (the text lives off-buffer), so za/zo/zM-style
  -- commands can't act on it — bind an explicit key instead.
  local expand_keys = config.mappings.expand_paste and config.mappings.expand_paste.normal
  for _, key in ipairs(type(expand_keys) == "table" and expand_keys or { expand_keys }) do
    if key then
      api.nvim_buf_set_keymap(buf, "n", key, "", {
        noremap = true,
        silent = true,
        callback = function()
          self:expand_paste_at_cursor()
        end,
      })
    end
  end

  ---@type table<string, { handler: fun(), desc: string }>
  self._mention_handlers = {}

  ---Build a markdown preview body for a command (used by the snacks-native
  ---picker on the side pane).
  ---@param name string command name (without leading /)
  ---@param cmd emeth.Command
  ---@return string
  local function command_preview_text(name, cmd)
    local lines = { "# /" .. name, "" }
    if cmd.desc and cmd.desc ~= "" then
      lines[#lines + 1] = cmd.desc
      lines[#lines + 1] = ""
    end
    if cmd.hint and cmd.hint ~= "" then
      lines[#lines + 1] = "**Args:** `" .. cmd.hint .. "`"
      lines[#lines + 1] = ""
    end
    if cmd.source then
      lines[#lines + 1] = "_source: " .. cmd.source .. "_"
    end
    return table.concat(lines, "\n")
  end

  ---Run the command picker. Uses snacks.picker.pick directly when available
  ---(two-pane layout with description preview); falls back to vim.ui.select.
  ---@param cmds { name: string, desc: string, source: string }[]
  ---@param on_pick fun(name: string)
  local function pick_command(cmds, on_pick)
    local has_snacks, SnacksPicker = pcall(require, "snacks.picker")
    if has_snacks then
      local items = {}
      for _, c in ipairs(cmds) do
        local cmd = Commands.get(c.name)
        items[#items + 1] = {
          text = "/" .. c.name,
          cmd = c.name,
          preview = cmd and { text = command_preview_text(c.name, cmd), ft = "markdown" } or nil,
        }
      end
      SnacksPicker.pick({
        source = "emeth_commands",
        title = "emeth commands",
        items = items,
        format = "text",
        preview = "preview",
        confirm = function(picker, item)
          picker:close()
          if item and item.cmd then
            on_pick(item.cmd)
          end
        end,
      })
      return
    end
    -- Fallback: vim.ui.select with name + truncated desc on one line
    vim.ui.select(cmds, {
      prompt = "/",
      format_item = function(c)
        return "/" .. c.name .. "  " .. c.desc
      end,
    }, function(choice)
      if choice then
        on_pick(choice.name)
      end
    end)
  end

  -- Intercept "/" before it enters the buffer so completion plugins
  -- never see it and don't trigger path completion over the command picker.
  api.nvim_create_autocmd("InsertCharPre", {
    group = self._augroup,
    buffer = buf,
    callback = function()
      if vim.v.char ~= "/" then
        return
      end
      local row = api.nvim_win_get_cursor(0)[1]
      if row ~= 1 then
        return
      end
      local line = api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""
      if line ~= "" then
        return
      end
      local cmds = Commands.list()
      if #cmds == 0 then
        return
      end
      vim.v.char = ""
      vim.schedule(function()
        pick_command(cmds, function(name)
          -- Deferred: on_pick runs inside the command picker's confirm
          -- callback, i.e. still within an insert-mode mapping whose pending
          -- `stopinsert` (from the picker teardown) applies once the mapping
          -- returns — clobbering any `startinsert!` a follow-up picker or the
          -- prefill issues synchronously. One tick later the mode has settled.
          vim.schedule(function()
            local cmd = Commands.get(name)
            if not cmd then
              return
            end
            if cmd.has_picker or cmd.immediate then
              -- Provider-driven picker, or fire-and-forget: execute directly.
              api.nvim_buf_set_lines(buf, 0, -1, false, {})
              self:_clear_pastes()
              cmd.execute("", { view = self, integration = self.integration })
            else
              -- Default: pre-fill `/cmd ` (and the hint as a real-text
              -- placeholder if the command provides one). Description is
              -- visible in the picker's preview pane, so we don't render
              -- it in the input window.
              self:prefill_command(name, cmd.hint)
            end
          end)
        end)
      end)
    end,
  })

  api.nvim_create_autocmd("TextChangedI", {
    group = self._augroup,
    buffer = buf,
    callback = function()
      local row = api.nvim_win_get_cursor(0)[1]
      local line = api.nvim_buf_get_lines(buf, row - 1, row, false)[1] or ""

      -- The `@` a cancelled pick put back is not a new one being typed (see insert_mention).
      if self._mention_skip_tick == api.nvim_buf_get_changedtick(buf) then
        return
      end
      if line == "@" or line:match("%s@$") then
        local triggers = vim.tbl_keys(self._mention_handlers)
        table.sort(triggers)
        if #triggers == 0 then
          return
        end
        local col = #line - 1
        api.nvim_buf_set_text(buf, row - 1, col, row - 1, #line, { "" })
        -- Where a handler's `insert_mention` puts its token.
        self._mention_at = { row - 1, col }
        vim.schedule(function()
          vim.ui.select(triggers, {
            prompt = "@",
            format_item = function(t)
              local entry = self._mention_handlers[t]
              return entry.desc and (t .. "  " .. entry.desc) or t
            end,
          }, function(choice)
            if choice and self._mention_handlers[choice] then
              self._mention_handlers[choice].handler()
            else
              self:insert_mention(nil) -- cancelled: give the `@` back, so a path can be typed by hand
            end
          end)
        end)
      end
    end,
  })

  self:_install_paste_fold(buf)
end

---@param buf integer input buffer handle
function ChatView:_install_paste_fold(buf)
  PasteFold.install(self, buf)
end

--- Tear down view-global side effects (the `vim.paste` override).
function ChatView:detach()
  PasteFold.detach()
end

---@param header_or_lines string[]
---@param body? string[]
function ChatView:append_fenced(header_or_lines, body)
  local header = body and header_or_lines or {}
  local lines = body or header_or_lines
  local buf = self.input_buf
  if not api.nvim_buf_is_valid(buf) then
    return
  end
  local existing = api.nvim_buf_get_lines(buf, 0, -1, false)
  local to_append = {}
  if #existing > 0 and existing[#existing] ~= "" then
    to_append[#to_append + 1] = ""
  end
  vim.list_extend(to_append, header)
  to_append[#to_append + 1] = "```"
  vim.list_extend(to_append, lines)
  to_append[#to_append + 1] = "```"
  to_append[#to_append + 1] = ""
  api.nvim_buf_set_lines(buf, -1, -1, false, to_append)
end

---Put `token` and a space where the `@` that opened the mention picker was (the end of the input when
---there is no such spot), or put the `@` back when `token` is nil (the pick was cancelled), then resume
---typing right after it. Focus and insert mode are deferred past the picker's close, as in
---`prefill_command`.
---@param token? string  e.g. "@lua/emeth/init.lua:L12" (see emeth.mentions)
function ChatView:insert_mention(token)
  local buf = self.input_buf
  if not api.nvim_buf_is_valid(buf) then
    return
  end
  local at = self._mention_at
  self._mention_at = nil
  local text = token and (token .. " ") or "@"
  local last = api.nvim_buf_line_count(buf) - 1
  local row = (at and at[1] <= last) and at[1] or last
  local line = api.nvim_buf_get_lines(buf, row, row + 1, false)[1] or ""
  local col = (at and at[1] <= last) and math.min(at[2], #line) or #line
  api.nvim_buf_set_text(buf, row, col, row, col, { text })
  -- Our own edit reaches TextChangedI once insert mode resumes; a put-back `@` must not reopen the picker.
  self._mention_skip_tick = api.nvim_buf_get_changedtick(buf)
  local at_eol = col >= #line -- nothing after the insertion: append (`A`) rather than insert before a char
  vim.schedule(function()
    local win = vim.fn.bufwinid(buf)
    if win == -1 then
      return
    end
    api.nvim_set_current_win(win)
    pcall(api.nvim_win_set_cursor, win, { row + 1, col + #text })
    vim.cmd(at_eol and "startinsert!" or "startinsert")
  end)
end

---Pre-fill the input buffer with `/<name> ` (and the hint as a real-text
---placeholder if provided) and focus the input window in insert mode.
---When a hint is present, the cursor is placed at the start of the hint so
---a visual-mode select-replace is one keystroke away (`v$c`) — but the user
---can also just keep typing to append, or hit backspace to clear and replace.
---
---The mode switch is deferred via `vim.schedule` so it survives the picker
---plugin's close-time focus shuffling.
---@param name string command name without leading slash
---@param hint? string argument hint (e.g. "<model_id>"); inserted as real text
function ChatView:prefill_command(name, hint)
  local buf = self.input_buf
  if not api.nvim_buf_is_valid(buf) then
    return
  end

  local prefix = "/" .. name .. " "
  local has_hint = hint and hint ~= ""
  local line = has_hint and (prefix .. hint) or prefix
  api.nvim_buf_set_lines(buf, 0, -1, false, { line })
  self:_clear_pastes()

  local cursor_col = #prefix
  if not has_hint then
    cursor_col = #prefix
  end

  -- Defer focus + cursor + insert-mode entry to next tick. Picker plugins
  -- (snacks, telescope, etc.) close their UI synchronously on confirm and
  -- can leave focus or mode in unexpected states; scheduling lets that
  -- settle before we apply our intent.
  vim.schedule(function()
    if not api.nvim_buf_is_valid(buf) then
      return
    end
    for _, win in ipairs(api.nvim_list_wins()) do
      if api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
        api.nvim_set_current_win(win)
        break
      end
    end
    pcall(api.nvim_win_set_cursor, 0, { 1, cursor_col })
    vim.cmd("startinsert")
  end)
end

return ChatView
