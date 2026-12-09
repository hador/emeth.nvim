--- Winbar — two fungible segments (left/right) with a centered title.
--- Providers decide what goes in each segment via set_left / set_right.
--- Built-in formatters (Winbar.fmt.*) produce ready-to-use statusline strings.

local api = vim.api
local M = {}

-- ── State ──────────────────────────────────────────────────────
local spinner_frames = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local spinner_idx = 0
local spinner_timer = nil

---@type number|nil
local result_win = nil
---@type number|nil
local input_win = nil

---@alias EmethWinbarState "connecting"|"ready"|"thinking"|"generating"|"compacting"
local state = "ready" ---@type EmethWinbarState

--- Raw winbar strings (may contain %#Hl# escapes).
local left_raw = "" ---@type string
local right_raw = "" ---@type string

--- Plain-text versions for width measurement.
local left_plain = "" ---@type string
local right_plain = "" ---@type string

--- Fungible badges: provider-defined key→text pairs snapshotted into message metadata.
local badges = {} ---@type table<string, string>

--- Mode tag shown alongside the lifecycle label in the bottom bar.
--- {text=string, kind="info"|"warn"|"error"|"hint"|nil}
local mode_tag = nil ---@type {text: string, kind?: string}|nil
local session_title = "" ---@type string  identity of the session shown on the left, if any

local left_owned = false -- the integration has composed the segment at least once
local left_foreign_warned = false -- one warning per attach cycle

-- ── Color helpers ──────────────────────────────────────────────
local FALLBACK_BG = "#1e222a"
local FALLBACK_MUTED = "#5c6370"
local FALLBACK_BLUE = "#61afef"
local FALLBACK_GREEN = "#98c379"
local FALLBACK_YELLOW = "#e5c07b"
local FALLBACK_RED = "#e06c75"

local function get_hl_color(name, attr, fallback)
  local hl = api.nvim_get_hl(0, { name = name, link = false })
  return hl[attr] and string.format("#%06x", hl[attr]) or fallback
end

local blend = require("emeth.util").blend

-- ── Highlight cache ────────────────────────────────────────────
local hl_cache = {}
local function set_hl(name, val)
  local cached = hl_cache[name]
  if
    cached
    and cached.fg == val.fg
    and cached.bg == val.bg
    and cached.bold == val.bold
    and cached.italic == val.italic
  then
    return
  end
  hl_cache[name] = val
  api.nvim_set_hl(0, name, val)
end

-- ── Formatters ─────────────────────────────────────────────────
--- Built-in formatters that return winbar-ready strings with highlight escapes.
M.fmt = {}

--- Plain text in muted color.
---@param text string
---@return string raw, string plain
function M.fmt.plain(text)
  return "%#EmethWinbarInfo#" .. text, text
end

--- Text with a specific highlight group.
---@param text string
---@param hl string highlight group name
---@return string raw, string plain
function M.fmt.badge(text, hl)
  return "%#" .. hl .. "#" .. text, text
end

--- Percentage with green→yellow→red gradient.
---@param pct number 0-100
---@return string raw, string plain
function M.fmt.gradient(pct)
  local c_ok = get_hl_color("DiagnosticOk", "fg", FALLBACK_GREEN)
  local c_warn = get_hl_color("DiagnosticWarn", "fg", FALLBACK_YELLOW)
  local c_err = get_hl_color("DiagnosticError", "fg", FALLBACK_RED)
  local bg = get_hl_color("NormalFloat", "bg", FALLBACK_BG)
  local fg = pct <= 50 and blend(c_ok, c_warn, pct / 50) or blend(c_warn, c_err, (pct - 50) / 50)
  set_hl("EmethWinbarGrad", { fg = fg, bg = bg, bold = true })
  local text = string.format("%.0f%%", pct)
  return "%#EmethWinbarGrad#" .. text:gsub("%%", "%%%%"), text
end

-- ── Truncation ─────────────────────────────────────────────────
--- Strip %#...# highlight escapes to get plain text.
---@param s string
---@return string
local function strip_hl(s)
  return (s:gsub("%%#[^#]*#", ""))
end

--- Truncate a plain string to max display width, appending … if cut.
---@param s string
---@param max number
---@return string
local function trunc_plain(s, max)
  if max <= 0 then
    return ""
  end
  if vim.fn.strdisplaywidth(s) <= max then
    return s
  end
  -- Leave room for …
  local target = max - 1
  if target <= 0 then
    return "…"
  end
  local result = vim.fn.strcharpart(s, 0, target)
  -- strcharpart counts chars not display width; trim further if needed
  while vim.fn.strdisplaywidth(result) > target and #result > 0 do
    result = vim.fn.strcharpart(result, 0, vim.fn.strchars(result) - 1)
  end
  return result .. "…"
end

-- ── Rendering ──────────────────────────────────────────────────
local MIN_GAP = 2 -- minimum space between left and right when title is dropped

local function render()
  local bg = get_hl_color("NormalFloat", "bg", FALLBACK_BG)
  local fg_muted = get_hl_color("Comment", "fg", FALLBACK_MUTED)

  -- ── Result window ──
  if result_win and api.nvim_win_is_valid(result_win) then
    set_hl("EmethWinbarFill", { bg = bg })
    set_hl("EmethWinbarTitle", { fg = fg_muted, bg = bg, italic = true })
    set_hl("EmethWinbarInfo", { fg = fg_muted, bg = bg })

    local win_w = api.nvim_win_get_width(result_win)
    local left_w = vim.fn.strdisplaywidth(left_plain)
    local right_w = vim.fn.strdisplaywidth(right_plain)

    local title = require("emeth").config.show_title and "── ✦ אמת ──" or ""
    local title_w = vim.fn.strdisplaywidth(title)

    local l_out, r_out = left_raw, right_raw
    local total_content = left_w + right_w
    -- Centering the title mirror-pads the shorter segment up to the longer one,
    -- so the *rendered* width is 2*max(left,right)+title, not left+right+title.
    -- Guard tier 1 on that true width or a wide left segment overflows the
    -- window (nvim then draws its own `<` marker and the title drifts off-center).
    local centered_w = 2 * math.max(left_w, right_w)

    if centered_w + title_w + 4 <= win_w then
      -- Tier 1: title fits, centered between mirror-padded segments
      local lpad_n = math.max(0, right_w - left_w)
      local rpad_n = math.max(0, left_w - right_w)
      local lpad = lpad_n > 0 and ("%#EmethWinbarFill#" .. string.rep(" ", lpad_n)) or ""
      local rpad = rpad_n > 0 and ("%#EmethWinbarFill#" .. string.rep(" ", rpad_n)) or ""
      pcall(
        api.nvim_set_option_value,
        "winbar",
        "%#EmethWinbarFill#" .. l_out .. lpad .. "%=%#EmethWinbarTitle#" .. title .. "%=" .. rpad .. r_out,
        { win = result_win }
      )
    elseif total_content + MIN_GAP <= win_w then
      -- Tier 2: drop the title; justify segments to the edges with %= between.
      -- No mirror padding here — a single %= already fills the gap, and padding
      -- would push content past the edge for a wide segment.
      pcall(api.nvim_set_option_value, "winbar", "%#EmethWinbarFill#" .. l_out .. "%=" .. r_out, { win = result_win })
    else
      -- Tier 3: proportional truncation, no title
      local avail = math.max(0, win_w - MIN_GAP)
      if total_content > 0 and avail > 0 then
        local ratio = avail / total_content
        local new_left_w = math.floor(left_w * ratio)
        local new_right_w = math.floor(right_w * ratio)
        l_out = "%#EmethWinbarInfo#" .. trunc_plain(left_plain, new_left_w)
        r_out = "%#EmethWinbarInfo#" .. trunc_plain(right_plain, new_right_w)
      else
        l_out = ""
        r_out = ""
      end
      pcall(api.nvim_set_option_value, "winbar", "%#EmethWinbarFill#" .. l_out .. "%=" .. r_out, { win = result_win })
    end
  end

  -- ── Input separator: ──── status ──── ──
  if not input_win or not api.nvim_win_is_valid(input_win) then
    return
  end

  local label, label_hl
  local sep_fg = get_hl_color("FloatBorder", "fg", FALLBACK_MUTED)

  if state == "connecting" then
    local frame = spinner_frames[(spinner_idx % #spinner_frames) + 1]
    label = " " .. frame .. " connecting "
    label_hl = get_hl_color("DiagnosticInfo", "fg", FALLBACK_BLUE)
  elseif state == "generating" then
    local frame = spinner_frames[(spinner_idx % #spinner_frames) + 1]
    label = " " .. frame .. " generating "
    label_hl = get_hl_color("DiagnosticWarn", "fg", FALLBACK_YELLOW)
  elseif state == "thinking" then
    local frame = spinner_frames[(spinner_idx % #spinner_frames) + 1]
    label = " " .. frame .. " thinking "
    label_hl = get_hl_color("DiagnosticHint", "fg", FALLBACK_BLUE)
  elseif state == "compacting" then
    local frame = spinner_frames[(spinner_idx % #spinner_frames) + 1]
    label = " " .. frame .. " compacting "
    label_hl = get_hl_color("DiagnosticError", "fg", FALLBACK_RED)
  else
    label = " ● ready "
    label_hl = get_hl_color("DiagnosticOk", "fg", FALLBACK_GREEN)
  end

  -- Mode tag: appended to label, with its own highlight kind.
  local mode_label
  local mode_hl
  if mode_tag and mode_tag.text and mode_tag.text ~= "" then
    mode_label = "· " .. mode_tag.text .. " "
    local kind = mode_tag.kind
    if kind == "error" then
      mode_hl = get_hl_color("DiagnosticError", "fg", FALLBACK_RED)
    elseif kind == "warn" then
      mode_hl = get_hl_color("DiagnosticWarn", "fg", FALLBACK_YELLOW)
    elseif kind == "info" then
      mode_hl = get_hl_color("DiagnosticInfo", "fg", FALLBACK_BLUE)
    else
      mode_hl = get_hl_color("DiagnosticHint", "fg", FALLBACK_MUTED)
    end
  end

  -- Through the cache: this runs on every spinner tick, and an nvim_set_hl call
  -- repaints every visible line even when the value is unchanged.
  set_hl("EmethSepLine", { fg = sep_fg, bg = bg })
  set_hl("EmethSepLabel", { fg = label_hl, bg = bg, bold = true })
  if mode_hl then
    set_hl("EmethSepMode", { fg = mode_hl, bg = bg, bold = true, italic = true })
  end

  local win_w = api.nvim_win_get_width(input_win)
  local total_label = label .. (mode_label or "")
  local label_w = vim.fn.strdisplaywidth(total_label)
  local side = math.max(0, math.floor((win_w - label_w) / 2))

  local label_segment = "%#EmethSepLabel#" .. label
  if mode_label then
    label_segment = label_segment .. "%#EmethSepMode#" .. mode_label
  end

  pcall(
    api.nvim_set_option_value,
    "winbar",
    "%#EmethSepLine#" .. string.rep("─", side) .. label_segment .. "%#EmethSepLine#" .. string.rep("─", side),
    { win = input_win }
  )
end

local function start_timer()
  if spinner_timer then
    return
  end
  spinner_timer = vim.uv.new_timer()
  spinner_timer:start(
    0,
    80,
    vim.schedule_wrap(function()
      spinner_idx = spinner_idx + 1
      render()
    end)
  )
end

local function stop_timer()
  if spinner_timer then
    spinner_timer:stop()
    spinner_timer:close()
    spinner_timer = nil
  end
end

-- ── Public API ─────────────────────────────────────────────────

local resize_augroup = nil ---@type number|nil

---@param win number result window
---@param iwin? number input window
function M.attach(win, iwin)
  result_win = win
  input_win = iwin
  render()

  -- Re-render on resize so the winbar adapts to the new width instead of
  -- showing nvim's overflow arrows (</>).
  if resize_augroup then
    api.nvim_clear_autocmds({ group = resize_augroup })
  end
  resize_augroup = api.nvim_create_augroup("emeth_winbar_resize", { clear = true })
  api.nvim_create_autocmd({ "WinResized", "VimResized" }, {
    group = resize_augroup,
    callback = function()
      if not result_win and not input_win then
        return
      end
      render()
    end,
  })
  -- `:colorscheme` clears every highlight group, so the cache no longer says
  -- what is set; forget it and repaint.
  api.nvim_create_autocmd("ColorScheme", {
    group = resize_augroup,
    callback = function()
      hl_cache = {}
      if result_win or input_win then
        render()
      end
    end,
  })
end

function M.detach()
  stop_timer()
  if resize_augroup then
    api.nvim_clear_autocmds({ group = resize_augroup })
    resize_augroup = nil
  end
  if result_win and api.nvim_win_is_valid(result_win) then
    pcall(api.nvim_set_option_value, "winbar", "", { win = result_win })
  end
  if input_win and api.nvim_win_is_valid(input_win) then
    pcall(api.nvim_set_option_value, "winbar", "", { win = input_win })
  end
  result_win = nil
  input_win = nil
  left_raw = ""
  left_plain = ""
  right_raw = ""
  right_plain = ""
  left_owned = false
  left_foreign_warned = false
  badges = {}
  mode_tag = nil
  state = "ready"
  session_title = ""
end

--- An integration-provided identifier for the current session (title or short id). One of the two
--- left-segment composition inputs (with the provider's `winbar_parts`): compose_left renders it
--- between the extension parts and the model. Stores the value only — call
--- `view.integration.resync_winbar()` to recompose right away. Extension-facing public API: no
--- bundled provider sets it today BY DESIGN — emeth deliberately does not display session
--- identity in the winbar; the slot exists for out-of-tree extensions.
---@param text string|nil  pass nil/"" to clear
function M.set_session_title(text)
  session_title = text or ""
end

---@return string
function M.get_session_title()
  return session_title
end

--- Set the mode tag shown next to the lifecycle label in the bottom bar.
---@param text string|nil  pass nil/"" to clear
---@param kind? "info"|"warn"|"error"|"hint"
function M.set_mode_tag(text, kind)
  if not text or text == "" then
    mode_tag = nil
  else
    mode_tag = { text = text, kind = kind }
  end
  render()
end

function M.clear_mode_tag()
  mode_tag = nil
  render()
end

--- Set the left segment. LOW-LEVEL: the integration composes this segment
--- (compose_left) and recomposes it on every refresh — a direct write survives
--- only until the next recompose. Providers contribute via the `winbar_parts`
--- hook and `Winbar.set_session_title` (README §Winbar API). `opts.internal`
--- marks the integration's own composition writes; a foreign write while the
--- segment is owned warns once (per attach cycle). The marker is forgeable by
--- design: it catches accidents, it is not a security boundary.
---@param raw string
---@param plain? string
---@param opts? { internal?: boolean }
function M.set_left(raw, plain, opts)
  if opts and opts.internal then
    left_owned = true
  elseif left_owned and not left_foreign_warned then
    left_foreign_warned = true
    vim.notify(
      "[emeth] Winbar.set_left: the integration composes the left segment; a direct write is "
        .. "overwritten by the next recompose. Use the winbar_parts hook / Winbar.set_session_title.",
      vim.log.levels.WARN
    )
  end
  left_raw = raw
  left_plain = plain or strip_hl(raw)
  render()
end

--- Set the right segment. Accepts a raw winbar string (may contain %#Hl# escapes).
--- No ownership guard (unlike set_left): no composition owner; writers are set_context + usage_update.
---@param raw string
---@param plain? string plain-text version for width measurement (auto-stripped if omitted)
function M.set_right(raw, plain)
  right_raw = raw
  right_plain = plain or strip_hl(raw)
  render()
end

---@param s EmethWinbarState
function M.set_state(s)
  if state == s then
    return
  end
  state = s
  if s == "connecting" or s == "thinking" or s == "generating" or s == "compacting" then
    spinner_idx = 0
    start_timer()
  else
    stop_timer()
  end
  render()
end

--- Convenience: set right segment to a gradient-colored percentage.
--- Equivalent to set_right(Winbar.fmt.gradient(pct)).
---@param pct number 0-100
function M.set_context(pct)
  local raw, plain = M.fmt.gradient(pct)
  M.set_right(raw .. " ", plain .. " ")
  M.set_badge("ctx", string.format("ctx %.0f%%", pct))
end

--- Convenience: clear the right segment and the `ctx` badge (mirror of
--- set_context's write side). Call at session boundaries so a stale context %
--- doesn't survive a /new, a session switch, or a provider-less reload when
--- the next usage snapshot isn't fresh; providers re-fill on their next usage
--- update, and one that never emits usage simply stays empty.
function M.clear_context()
  M.set_right("", "")
  M.clear_badge("ctx")
end

---@return EmethWinbarState
function M.get_state()
  return state
end

---@return string
function M.get_left()
  return left_plain
end

--- Set a named badge. Badges are snapshotted into message metadata at send time.
---@param key string
---@param text string
function M.set_badge(key, text)
  badges[key] = text
end

--- Remove a named badge.
---@param key string
function M.clear_badge(key)
  badges[key] = nil
end

--- Snapshot current badges as an ordered list of strings. `exclude_keys` names badges that are transient
--- agent-state (e.g. "ask" for a pending request) rather than attributes of the moment -- a user message
--- captured at that instant shouldn't carry them.
---@param exclude_keys? table<string, boolean>
---@return string[]
function M.get_badges(exclude_keys)
  local out = {}
  for k, v in pairs(badges) do
    if not (exclude_keys and exclude_keys[k]) then
      out[#out + 1] = v
    end
  end
  return out
end

return M
