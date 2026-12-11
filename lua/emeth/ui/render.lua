--- Message renderer — pure function: messages[] → Line[]

local Line = require("emeth.ui.line")
local HL = require("emeth.ui.highlights")

-- The marker before a subagent card's folded-tool count. It stays ⊳ in every
-- state but one: the leading status icon already tracks running/done/failed, so
-- the only signal it can't show is a child waiting on the user. That one gets a
-- highlighted ◆ to draw the eye; everything else is the quiet default, so the
-- common running→done path never flickers.
local SUBAGENT_MARKERS = {
  default = { glyph = "⊳" },
  requires_action = { glyph = "◆", hl = HL.TOOL_CALLING },
}

local M = {}

-- `title` and `name` come last: MCP tools rarely have the earlier keys, and without them the fallback below
-- picks an arbitrary short string (an id, an enum value) where a title or name says what the call is for.
local _preferred_keys =
  { "command", "pattern", "query", "path", "file_path", "url", "regex", "search", "glob", "title", "name" }

--- The model's own one-line summary of what a tool call is for, if it sent one.
---
--- `description` is what makes a header readable: an agent hands us the entire
--- command as a tool's title, but writes a short summary of its intent alongside
--- it ("Locate SignalPresentationAction class file"). Measured across real
--- sessions it is present on ~90% of long commands, always single-line, and never
--- over 100 characters — so it needs no clamping and beats any truncation of the
--- command itself.
---
--- Read from `rawInput`, which is the tool's own declared input, rather than from
--- a provider's `_meta`: the two carry identical text wherever both appear, and
--- `rawInput.description` covers strictly more cases. That keeps this file free of
--- provider-specific knowledge.
---@param item table tool_use content item
---@param msg chat_ui.Message
---@return string|nil
function M.get_tool_purpose(item, msg)
  local tc = msg.metadata and msg.metadata.tool_call
  local raw = tc and tc.rawInput
  local function pick(t)
    if type(t) ~= "table" then
      return nil
    end
    -- `__tool_use_purpose` is the Amazon Q / kiro tool-input convention;
    -- `description` is claude's (Bash, Task).
    local v = t.__tool_use_purpose or t.description
    return (type(v) == "string" and v ~= "" and v:find("\n") == nil) and v or nil
  end
  return pick(item.input) or pick(raw)
end

local function get_icons()
  return require("emeth").config.icons
end

--- Fallbacks so the renderer stays usable without a configured `emeth` (tests
--- stub the module with icons only).
local LIMITS = {
  tool_header_max_chars = 100,
  diff_collapse_lines = 30,
  thinking_collapse_lines = 16,
}

---@return { tool_header_max_chars: integer, diff_collapse_lines: integer, thinking_collapse_lines: integer }
local function get_limits()
  local ok, emeth = pcall(require, "emeth")
  local cfg = ok and emeth.config or {}
  return {
    tool_header_max_chars = cfg.tool_header_max_chars or LIMITS.tool_header_max_chars,
    diff_collapse_lines = cfg.diff_collapse_lines or LIMITS.diff_collapse_lines,
    thinking_collapse_lines = cfg.thinking_collapse_lines or LIMITS.thinking_collapse_lines,
  }
end

---@param text string
---@param decoration? string
---@return chat_ui.Line[]
local function text_to_lines(text, decoration)
  local result = {}
  for _, l in ipairs(vim.split(text, "\n")) do
    l = l:gsub("\27%[[%d;]*m", "")
    if decoration then
      result[#result + 1] = Line:new({ { decoration }, { l } })
    else
      result[#result + 1] = Line:new({ { l } })
    end
  end
  return result
end

---A fence longer than any backtick run in the content it has to wrap, so content
---containing its own fences can't close ours early.
---@param texts string[]
---@return string
local function fence_ticks(texts)
  local max_ticks = 2
  for _, s in ipairs(texts) do
    for run in s:gmatch("`+") do
      if #run > max_ticks then
        max_ticks = #run
      end
    end
  end
  return string.rep("`", max_ticks + 1)
end

---Wrap text in a fenced block at column 0.
---
---Column 0 matters: the transcript runs markdown treesitter, and a fence only
---opens after at most three spaces of indent. A decorated body (`│   `) can never
---be highlighted, which is why tool output used to render as literal backticks
---while diffs came out highlighted — the diff box already emits undecorated.
---@param text string
---@param lang string  fence language, "" for none
---@return chat_ui.Line[]
local function fenced_lines(text, lang)
  local ticks = fence_ticks({ text })
  local lines = { Line:new({ { ticks .. lang } }) }
  vim.list_extend(lines, text_to_lines(text))
  lines[#lines + 1] = Line:new({ { ticks } })
  return lines
end

---@param old_str string
---@param new_str string
---@param path? string  optional filename to display on the fence line
---@return chat_ui.Line[]
local function diff_to_lines(old_str, new_str, path)
  old_str = type(old_str) == "string" and old_str or ""
  new_str = type(new_str) == "string" and new_str or ""
  local lines = {}
  local old_lines = vim.split(old_str, "\n")
  local new_lines = vim.split(new_str, "\n")
  ---@diagnostic disable-next-line: assign-type-mismatch, missing-fields
  local hunks = vim.diff(old_str, new_str, { algorithm = "histogram", result_type = "indices", ctxlen = 3 })
  if #hunks == 0 then
    return lines
  end
  local ticks = fence_ticks({ old_str, new_str })
  local fence = path and (ticks .. "diff " .. path) or (ticks .. "diff")
  lines[#lines + 1] = Line:new({ { fence } })
  local prev_end_a = 0
  for _, hunk in ipairs(hunks) do
    local start_a, count_a, start_b, count_b = unpack(hunk)
    local ctx_start = math.max(prev_end_a + 1, start_a - 3)
    if ctx_start > prev_end_a + 1 then
      lines[#lines + 1] = Line:new({ { "..." } })
    end
    for i = ctx_start, start_a - 1 do
      if old_lines[i] then
        lines[#lines + 1] = Line:new({ { "  " .. old_lines[i] } }, HL.DIFF_CONTEXT)
      end
    end
    for i = start_a, start_a + count_a - 1 do
      if old_lines[i] then
        lines[#lines + 1] = Line:new({ { "- " .. old_lines[i] } }, HL.DIFF_REMOVED)
      end
    end
    for i = start_b, start_b + count_b - 1 do
      if new_lines[i] then
        lines[#lines + 1] = Line:new({ { "+ " .. new_lines[i] } }, HL.DIFF_ADDED)
      end
    end
    prev_end_a = start_a + count_a - 1
  end
  lines[#lines + 1] = Line:new({ { ticks } })
  return lines
end

---@param item chat_ui.ContentItem
---@return string icon, string hl_group
local function tool_status(item)
  local icons = get_icons()
  local s = item.status or "pending"
  if s == "completed" then
    -- A backgrounded call "completes" the moment it is launched; its work is
    -- still running, so a success tick would claim more than we know.
    if item.backgrounded then
      return icons.tool_backgrounded or "↗", HL.TOOL_BACKGROUNDED
    end
    return icons.tool_succeeded, HL.TOOL_SUCCEEDED
  elseif s == "failed" or s == "cancelled" then
    return icons.tool_failed, HL.TOOL_FAILED
  end
  return icons.tool_generating, HL.TOOL_CALLING
end

---Extract the most descriptive string param from a table for display.
---@param tbl table|nil
---@return string|nil
local function best_str_param(tbl)
  if not tbl then
    return nil
  end
  for _, k in ipairs(_preferred_keys) do
    local v = tbl[k]
    if type(v) == "string" and #v > 0 then
      return v
    end
  end
  -- Otherwise the first short string by key name. Sorted: pairs() order is not fixed, so the same call
  -- could be titled by a different argument on each render or load.
  local keys = {}
  for k, v in pairs(tbl) do
    if type(k) == "string" and type(v) == "string" and #v > 0 and #v < 200 then
      keys[#keys + 1] = k
    end
  end
  table.sort(keys)
  return keys[1] and tbl[keys[1]] or nil
end
M._best_str_param = best_str_param

---Reduce a header string to something that fits on one row.
---
---A collapsed tool row is meant to read as a single line, but the sidebar wraps
---and Bash hands us the entire command as its `title` — an inline heredoc script
---turns one "collapsed" row into a hundred-plus screen rows. Keep the first
---physical line rather than flattening newlines into it, clamp that, and report
---how many lines were withheld so the row admits there's more behind `K`.
---@param s string
---@param max integer  characters, not bytes
---@return string text, integer hidden, boolean truncated  hidden counts lines
---dropped; `truncated` is also true when only characters were cut from line one
local function clamp_header(s, max)
  local first = s:match("^[^\n]*") or s
  local hidden = 0
  if #s > #first then
    local _, newlines = s:gsub("\n", "")
    -- A trailing newline withholds nothing.
    hidden = s:sub(-1) == "\n" and newlines - 1 or newlines
  end
  local truncated = hidden > 0
  -- Byte length bounds character length, so the cheap check gates the vim call.
  if #first > max and vim.fn.strchars(first) > max then
    first = vim.fn.strcharpart(first, 0, max) .. "…"
    truncated = true
  end
  return first, hidden, truncated
end

---Resolve what the header says and what the expanded body has to make good on.
---
---Preference order for the label is intent first: the model's own summary if it
---sent one, then the title, then the tool name. A summary supersedes the command
---entirely — it is shorter, it says what the call is *for*, and the command itself
---is then shown in full in the body rather than truncated in the header.
---
---`withheld` carries the *unclamped* source of anything the header isn't showing,
---so the expanded body can show it. Without it, clamping the header would put a
---long command permanently out of reach — the header was the only place it ever
---appeared (a tool's body is its output, not its invocation).
---@return string name, string|nil param, integer hidden, string[] withheld
local function tool_display(item, msg)
  local max = get_limits().tool_header_max_chars
  local name = item.name or "unknown"
  local tc = msg.metadata.tool_call
  local title = (tc and tc.title and tc.title ~= "" and tc.title ~= name) and tc.title or nil
  local summary = M.get_tool_purpose(item, msg)
  local label = summary or title or name
  local param = best_str_param(item.input) or (tc and best_str_param(tc.rawInput))
  -- Dedupe against the *unclamped* strings. The label frequently is the command
  -- verbatim, and comparing already-clamped forms would stop matching and print
  -- the same text twice.
  if param and label:find(param, 1, true) then
    param = nil
  end
  local withheld = {}
  -- With a summary in the header the invocation isn't up there at all, so the body
  -- owes the reader the whole thing. Prefer the title, which for an `execute` tool
  -- is the command verbatim; fall back to the param.
  if summary then
    local invocation = title or param
    if invocation then
      withheld[#withheld + 1] = invocation
      -- It lives in the body now; repeating a slice of it after the summary would
      -- just re-widen the row we set out to shrink.
      param = nil
    end
  end
  -- A title can be a clamping of the very param below: `<name>: <first N chars>…`.
  -- The contains-check above cannot catch that -- a cut title never contains the
  -- full param -- so the row would print the command prefix twice. Suppress it
  -- only when the title demonstrably summarizes THIS param: the label came from
  -- the title (not a summary, not the bare name), it opens with the tool's own
  -- name, and the remainder -- minus a trailing ellipsis marker -- matches the
  -- param's first physical line as a prefix, in either direction. Everything
  -- else keeps the param: a custom or dissimilar title never hides it. As on
  -- the summary path, the withheld entry keeps the full invocation reachable
  -- under K -- the header no longer carries it, and a tool's body is its output,
  -- not its invocation.
  if param and title and not summary then
    local rest = title:match("^" .. vim.pesc(name) .. ": ([^\n]+)")
    if rest then
      -- One trailing ellipsis marker at most: `…` (what the clamps append) or a
      -- plain `...`. Stripping is safe either way -- the prefix check below has
      -- to pass before anything is suppressed.
      local bare = rest
      for _, marker in ipairs({ "…", "..." }) do
        if bare:sub(-#marker) == marker then
          bare = bare:sub(1, #bare - #marker)
          break
        end
      end
      local first = param:match("^[^\n]*")
      -- Character-wise, so a multibyte clamp boundary cannot fake a match.
      if bare ~= "" and first ~= "" then
        local rest_n, first_n = vim.fn.strchars(bare), vim.fn.strchars(first)
        if vim.fn.strcharpart(first, 0, rest_n) == bare or vim.fn.strcharpart(bare, 0, first_n) == first then
          withheld[#withheld + 1] = param
          param = nil
        end
      end
    end
  end
  local full_label, full_param = label, param
  local hidden, cut
  label, hidden, cut = clamp_header(label, max)
  if cut then
    table.insert(withheld, 1, full_label)
  end
  if param then
    local param_hidden, param_cut
    param, param_hidden, param_cut = clamp_header(param, max)
    hidden = hidden + param_hidden
    if param_cut then
      withheld[#withheld + 1] = full_param
    end
  end
  return label, param, hidden, withheld
end

---The diffs a tool call carries, in render order: the tool's own edit input
---(`input.old_str/new_str`, else `rawInput.oldString/newString`, labelled with
---the input path) and then every ACP `diff` content block (labelled with its
---own `path`). The input shapes are other agents' edit tools (`old_str` is the
---kiro/Q str_replace shape, `oldString` a camelCase variant); claude sends its
---edits as `diff` content, and none of the 337 local logs (all claude) carry
---either input shape, so they are kept for agents not exercised here. One scan that the expand default, the diff body and the header's
---path de-dup all read, so they can't disagree about what counts as a diff.
---@return { old: string, new: string, path?: string }[]
local function diff_sources(item, tc)
  local sources = {}
  local input, raw = item.input, tc and tc.rawInput
  local path = (input and input.path) or (raw and raw.path)
  if input and input.old_str and input.new_str then
    sources[#sources + 1] = { old = input.old_str, new = input.new_str, path = path }
  elseif raw and raw.oldString and raw.newString then
    sources[#sources + 1] = { old = raw.oldString, new = raw.newString, path = path }
  end
  for _, c in ipairs(tc and tc.content or {}) do
    if c.type == "diff" and c.oldText and c.newText then
      sources[#sources + 1] = { old = c.oldText, new = c.newText, path = c.path }
    end
  end
  return sources
end

---Rendered diff Line[] for `diff_sources` output.
---@param sources { old: string, new: string, path?: string }[]
---@return chat_ui.Line[]
local function collect_diffs(sources)
  local lines = {}
  for _, src in ipairs(sources) do
    vim.list_extend(lines, diff_to_lines(src.old, src.new, src.path))
  end
  return lines
end

---A thought's body as trimmed display lines, the unit both rendering faces are
---measured in.
---@param text string
---@return string[]
local function thinking_body(text)
  local lines = vim.split(text or "", "\n")
  while #lines > 0 and lines[1] == "" do
    table.remove(lines, 1)
  end
  while #lines > 0 and lines[#lines] == "" do
    table.remove(lines)
  end
  return lines
end

-- Line counts of thoughts, keyed weakly by content item: { text, n }. A thought
-- is re-measured on every render -- every chunk, and twice per render (the
-- face and `K`'s is_expanded) -- and local models think in
-- thousands of lines, so measuring must not build the line table each time.
-- `text` validates the entry: strings are interned, so an unchanged thought
-- costs one comparison.
local thinking_counts = setmetatable({}, { __mode = "k" })

---`#thinking_body(item.thinking)`, without building the lines.
---@param item chat_ui.ContentItem
---@return integer
local function thinking_count(item)
  local text = item.thinking or ""
  local hit = thinking_counts[item]
  if hit and hit.text == text then
    return hit.n
  end
  -- Same trim as thinking_body: drop the empty lines at either end, i.e. the
  -- newlines before the first other byte and after the last.
  local first = text:find("[^\n]")
  local n = 0
  if first then
    local last = #text
    while text:byte(last) == 10 do
      last = last - 1
    end
    n = 1
    local at = text:find("\n", first, true)
    while at and at < last do
      n = n + 1
      at = text:find("\n", at + 1, true)
    end
  end
  thinking_counts[item] = { text = text, n = n }
  return n
end

---Effective expand state for a thought, resolving the default when the user
---hasn't toggled it.
---
---Same shape as `expanded_for` on diffs — a thought defaults to expanded while
---it's short and to collapsed once it isn't — but a thought never shrinks as it
---streams, so a block that outgrows the threshold mid-stream folds itself away,
---exactly the point: the meander disappears, `K` still gets it back.
---@param item chat_ui.ContentItem
---@param msg chat_ui.Message
---@return boolean
local function expanded_thinking(item, msg)
  if msg.metadata._expanded ~= nil then
    return msg.metadata._expanded == true
  end
  return thinking_count(item) <= get_limits().thinking_collapse_lines
end

---Effective expand state for a tool call, resolving the default when the user
---hasn't toggled it.
---
---Diffs default to expanded while they're small — an `Edit` hunk is a few lines
---and worth reading inline — and to collapsed once they aren't. `Write` sends an
---empty `oldText`, so its entire file arrives as a single hunk; unfolded, that
---buries the conversation under hundreds of `+` lines. Everything else defaults
---to collapsed.
---@param item chat_ui.ContentItem
---@param msg chat_ui.Message
---@param diff_lines? chat_ui.Line[]  reuse the caller's, if it already has them
---@return boolean
local function expanded_for(item, msg, diff_lines)
  if msg.metadata._expanded ~= nil then
    return msg.metadata._expanded == true
  end
  local sources = diff_sources(item, msg.metadata.tool_call)
  if #sources == 0 then
    return false
  end
  diff_lines = diff_lines or collect_diffs(sources)
  return #diff_lines <= get_limits().diff_collapse_lines
end

---A message's tool call item, if it is one (a tool message carries one).
---@param msg chat_ui.Message
---@return chat_ui.ContentItem|nil
function M.tool_use(msg)
  for _, item in ipairs(msg.content or {}) do
    if item.type == "tool_use" then
      return item
    end
  end
end

---A message's thought item, if it is one (an agent's thinking streams as a
---`thinking` item).
---@param msg chat_ui.Message
---@return chat_ui.ContentItem|nil
function M.thinking_use(msg)
  for _, item in ipairs(msg.content or {}) do
    if item.type == "thinking" then
      return item
    end
  end
end

---Whether `K` folds this message through `_expanded`: a tool call or a thought,
---each with a per-kind default the renderer owns (see is_expanded).
---@param msg chat_ui.Message
---@return boolean
function M.foldable(msg)
  return M.tool_use(msg) ~= nil or M.thinking_use(msg) ~= nil
end

---The expand state `K` should toggle away from — the renderer owns the per-kind
---default, so the keymap can't just flip `_expanded` and assume it started false.
---@param msg chat_ui.Message
---@return boolean
function M.is_expanded(msg)
  local item = M.tool_use(msg)
  if item then
    return expanded_for(item, msg)
  end
  item = M.thinking_use(msg)
  if item then
    return expanded_thinking(item, msg)
  end
  return msg.metadata._expanded == true
end

---@param item chat_ui.ContentItem
---@param msg chat_ui.Message
---@return chat_ui.Line[]
local function render_tool_use(item, msg)
  local status_icon, status_hl = tool_status(item)
  -- A subagent's spawning call outlives its own tool result: the Agent call can
  -- read "completed" while the subagent is still working. Drive the icon from
  -- the subagent's live state instead, so the card isn't a green tick mid-run.
  local sub_state = msg.metadata.subagent_state
  if sub_state then
    local icons = get_icons()
    if sub_state == "idle" then
      status_icon, status_hl = icons.tool_succeeded, HL.TOOL_SUCCEEDED
    elseif sub_state == "failed" then
      status_icon, status_hl = icons.tool_failed, HL.TOOL_FAILED
    else -- running, requires_action
      status_icon, status_hl = icons.tool_generating, HL.TOOL_CALLING
    end
  end
  local tool_name, tool_param, hidden, withheld = tool_display(item, msg)
  local tc = msg.metadata.tool_call
  local lines = {}

  -- A failed tool with a known terminal reason reads better with a muted word
  -- than the bare ✗: "cancelled" (user/turn stopped it) and "denied" (policy/
  -- user refusal) aren't bugs. Plain "error" keeps the unadorned ✗.
  local fail_label = nil
  if (item.status == "failed") and (item.failure_reason == "cancelled" or item.failure_reason == "denied") then
    fail_label = { "  " .. item.failure_reason, HL.MUTED }
  end

  ---How much this row is withholding, as a muted trailing section. One counter
  ---for both causes: whatever the reason, the answer is the same keypress.
  ---@param header table[]
  ---@param count integer
  local function add_hidden(header, count)
    if count > 0 then
      header[#header + 1] = {
        ("  +%d line%s"):format(count, count == 1 and "" or "s"),
        HL.MUTED,
      }
    end
  end

  ---Whatever the header had to cut, in full. This is what `K` is *for* on a tool
  ---whose invocation didn't fit — the body below is the tool's output, so without
  ---this the command would be unreachable at any expand state.
  ---@param skip? table<string, true>  text the body already shows by other means
  local function add_withheld(skip)
    for _, full in ipairs(withheld) do
      if not (skip and skip[full]) then
        vim.list_extend(lines, text_to_lines(full))
      end
    end
  end

  local sources = diff_sources(item, tc)
  if #sources > 0 then
    -- ── Heavy box style for diffs ──
    local diff_lines = collect_diffs(sources)
    local expanded = expanded_for(item, msg, diff_lines)
    -- The fence line names the file. Repeating it as the header's param says the
    -- same path twice on one row (the title usually already carries it, relative)
    -- and a third time on the fence.
    local paths = {} ---@type table<string, true>
    for _, src in ipairs(sources) do
      if src.path then
        paths[src.path] = true
      end
    end
    if tool_param and paths[tool_param] then
      tool_param = nil
    end
    local header_parts = {
      { expanded and "┏━ " or "── " },
      { status_icon .. " ", status_hl },
      { tool_name },
    }
    if tool_param then
      header_parts[#header_parts + 1] = { ": " }
      header_parts[#header_parts + 1] = { tool_param, HL.TOOL_PARAM }
    end
    if fail_label then
      header_parts[#header_parts + 1] = fail_label
    end
    add_hidden(header_parts, hidden + (expanded and 0 or #diff_lines))
    lines[#lines + 1] = Line:new(header_parts)

    if not expanded then
      return lines
    end

    add_withheld(paths)
    vim.list_extend(lines, diff_lines)
    lines[#lines + 1] =
      Line:new({ { "┗━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" } })
  else
    -- ── Light box style for non-diff tool calls ──
    local header = {
      { "╭─ " },
      { status_icon .. " ", status_hl },
      { tool_name },
    }
    if tool_param then
      header[#header + 1] = { ": " }
      header[#header + 1] = { tool_param, HL.TOOL_PARAM }
    end
    if fail_label then
      header[#header + 1] = fail_label
    end
    -- A subagent's spawning tool stands in for everything it ran, so say how
    -- much is folded away under it — otherwise the row looks inert. The marker
    -- glyph carries the child's live state (running / needs-you / failed) so it
    -- reads at a glance without a word that would flicker as the state changes.
    local children = msg.metadata.subagent_children
    if type(children) == "number" and children > 0 then
      local marker = SUBAGENT_MARKERS[msg.metadata.subagent_state] or SUBAGENT_MARKERS.default
      header[#header + 1] = {
        ("  %s %d tool%s"):format(marker.glyph, children, children == 1 and "" or "s"),
        marker.hl or HL.MUTED,
      }
    end
    -- Collapse non-diff tool bodies by default (K to expand).
    if not expanded_for(item, msg) then
      header[1] = { "── " }
      add_hidden(header, hidden)
      lines[#lines + 1] = Line:new(header)
      return lines
    end

    add_hidden(header, hidden)
    lines[#lines + 1] = Line:new(header)

    -- A subagent's spawning tool shows the subagent's launch prompt instead of
    -- its own invocation, which is just the description already in the header.
    local subagent_prompt = msg.metadata.subagent_prompt
    if subagent_prompt then
      lines[#lines + 1] = Line:new({ { "├─ prompt", HL.MUTED } })
      vim.list_extend(lines, text_to_lines(subagent_prompt))
    else
      -- The invocation, above the output: you read what ran before what it printed.
      -- Fenced as shell for an `execute` tool (spec `kind`, so this stays provider
      -- agnostic) so it highlights as the code it is.
      local lang = (tc and tc.kind == "execute") and "bash" or ""
      for _, full in ipairs(withheld) do
        vim.list_extend(lines, fenced_lines(full, lang))
      end
    end

    -- A child that failed or was interrupted: surface the agent's reason, if it
    -- sent one, so the ✗ above isn't a mystery.
    local subagent_error = msg.metadata.subagent_error
    if type(subagent_error) == "string" and subagent_error ~= "" then
      lines[#lines + 1] = Line:new({ { "├─ ", HL.MUTED }, { subagent_error, HL.TOOL_FAILED } })
    end

    local outputs = {}
    if tc and tc.content then
      for _, c in ipairs(tc.content) do
        if c.type == "content" and c.content and c.content.text then
          outputs[#outputs + 1] = c.content.text
        end
      end
    end

    if #outputs > 0 then
      -- Only worth a divider when there's something above it to divide from.
      if #lines > 1 then
        lines[#lines + 1] = Line:new({ { "├─ output", HL.MUTED } })
      end
      for _, text in ipairs(outputs) do
        -- Agents usually send output already fenced (```console …). Emit that
        -- verbatim: re-wrapping would nest fences and highlight neither. Anything
        -- unfenced is left as-is rather than force-fenced, since it's often
        -- markdown that's worth rendering as markdown.
        vim.list_extend(lines, text_to_lines(text))
      end
    end

    -- Single-line if no body content
    if #lines <= 1 then
      lines[1].sections[1][1] = "── "
      return lines
    end

    lines[#lines + 1] = Line:new({ { "╰─  " } })
  end

  return lines
end

---@param item chat_ui.ContentItem
---@param msg chat_ui.Message
---@return chat_ui.Line[]
local function render_thinking(item, msg)
  local icons = get_icons()
  if expanded_thinking(item, msg) then
    local lines = {}
    lines[#lines + 1] = Line:new({ { icons.thinking .. "Thinking:", HL.THINKING } })
    lines[#lines + 1] = Line:new({ { "" } })
    for _, l in ipairs(thinking_body(item.thinking or "")) do
      lines[#lines + 1] = Line:new({ { "> " .. l, HL.THINKING } })
    end
    return lines
  end

  -- Collapsed face: one line, the count, recoverable with K. It reads the same
  -- live or settled: the winbar's thinking phase is what says it is still going.
  local n = thinking_count(item)
  if n == 0 then
    return { Line:new({ { icons.thinking .. "thinking", HL.MUTED } }) }
  end
  return { Line:new({ { icons.thinking .. "thinking", HL.THINKING }, { " · " .. n .. " lines", HL.MUTED } }) }
end

---@param msg chat_ui.Message
---@return chat_ui.Line[]
local function render_user_message(msg, is_first)
  local lines = {}
  -- A turn break: breathing room between the previous turn's output and this
  -- turn's header. Skipped for the first message, which has nothing above it.
  if not is_first then
    lines[#lines + 1] = Line:new({ { "" } })
  end
  -- Compact header: HH:MM · provider · N files (no time when it is unknown: replayed without one)
  local parts = {}
  local time = require("emeth.ui.timestamps").header(msg)
  if time ~= "" then
    parts[1] = time
  end
  -- A steered message cut into a turn that was already running, which is why it
  -- appears mid-stream between the agent's own output. Shown in the header rather
  -- than behind K: a marker explaining an oddity has to be visible unprompted.
  -- `steer_state` is the richer tri-state for agents that queue (kiro): the steer
  -- is "queued" until the agent confirms injection ("steered"), or ends up "not
  -- delivered" if the turn finished without picking it up. Agents that inject
  -- synchronously (claude) go straight to "steered".
  local STEER_LABEL = { queued = "⤳ queued", steered = "⤳ steered", not_delivered = "⤳ not delivered" }
  if msg.metadata.steer_state and STEER_LABEL[msg.metadata.steer_state] then
    parts[#parts + 1] = STEER_LABEL[msg.metadata.steer_state]
  end
  local files = msg.metadata.selected_files or {}
  if #files > 0 then
    parts[#parts + 1] = #files .. (#files == 1 and " file" or " files")
  end
  for _, badge in ipairs(msg.metadata.badges or {}) do
    parts[#parts + 1] = badge
  end
  lines[#lines + 1] = Line:new({
    {
      "───────────────────────────────────────",
      HL.MUTED,
    },
  })
  lines[#lines + 1] = Line:new({ { table.concat(parts, " · ") .. " ", HL.USER } })

  -- Details (hidden by default, toggled with K)
  if msg._show_details then
    if msg.metadata.model then
      lines[#lines + 1] = Line:new({ { "  model: " .. msg.metadata.model, HL.MUTED } })
    end
    if msg.metadata.mode then
      lines[#lines + 1] = Line:new({ { "  mode:  " .. msg.metadata.mode, HL.MUTED } })
    end
    for _, f in ipairs(files) do
      local rel = vim.fn.fnamemodify(f, ":~:.")
      lines[#lines + 1] = Line:new({ { "  @ " .. rel, HL.MUTED } })
    end
  end

  -- Content
  local msg_text = msg:text()
  if msg_text ~= "" then
    for _, l in ipairs(vim.split(msg_text, "\n")) do
      lines[#lines + 1] = Line:new({ { "> " .. l, HL.USER } })
    end
  end
  lines[#lines + 1] = Line:new({ { "" } })
  return lines
end

---A subagent spawn card: the Agent/Task tool call that stands in for a child
---session. Any of these markers is enough -- they arrive at different times
---(prompt and children stream in after the card is first created).
---@param msg chat_ui.Message
---@return boolean
local function is_subagent_card(msg)
  local m = msg.metadata
  return (
    m
    and (
      m.subagent_prompt ~= nil
      or m.subagent_children ~= nil
      or m.subagent_state ~= nil
      or m.subagent_session_id ~= nil
    )
  ) or false
end

---@param msg chat_ui.Message
---@return chat_ui.Line[]
local function render_assistant_message(msg)
  local lines = {}
  for _, item in ipairs(msg.content) do
    if item.type == "text" then
      vim.list_extend(lines, text_to_lines(item.text or ""))
    elseif item.type == "thinking" then
      vim.list_extend(lines, render_thinking(item, msg))
      lines[#lines + 1] = Line:new({ { "" } })
    elseif item.type == "tool_use" then
      local from = #lines + 1
      vim.list_extend(lines, render_tool_use(item, msg))
      lines[#lines + 1] = Line:new({ { "" } })
      -- Tint the spawn card (and the blank under it) so it reads as one region
      -- with the nested calls that follow -- each of those is its own child
      -- message, tinted the same in the block below. The band carries blank
      -- lines too, so the region stays continuous where a gutter would break.
      if is_subagent_card(msg) then
        for i = from, #lines do
          lines[i].line_hl = HL.SUBAGENT_NEST
        end
      end
    end
  end
  -- A subagent's nested calls: indent so they read as part of the parent, and
  -- carry the same band (every line, blanks included) so the whole group is one
  -- continuous tinted region rather than rows that drift free of the card.
  if msg.metadata and msg.metadata.parent_tool_call_id then
    for _, line in ipairs(lines) do
      line:indent("  ")
      line.line_hl = HL.SUBAGENT_NEST
    end
  end
  return lines
end

---@param msg chat_ui.Message
---@return chat_ui.Line[]
local function render_system_message(msg)
  local lines = {}
  local text = msg:text()
  for _, l in ipairs(vim.split(text, "\n")) do
    lines[#lines + 1] = Line:new({ { "  " .. l, HL.MUTED } })
  end
  return lines
end

--- Render a single message to Line[]
---@param msg chat_ui.Message
---@param messages? chat_ui.Message[]  the transcript, to tell the opening turn apart
---@return chat_ui.Line[]
function M.render_message(msg, messages)
  if msg.role == "user" then
    return render_user_message(msg, messages and messages[1] == msg)
  elseif msg.role == "assistant" then
    return render_assistant_message(msg)
  elseif msg.role == "system" then
    return render_system_message(msg)
  end
  return {}
end

return M
