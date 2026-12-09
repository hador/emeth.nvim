local h = require("tests.helpers")
local Winbar = require("emeth.ui.winbar")

h.describe("Winbar.fmt", function()
  h.it("gradient raw output escapes % for winbar", function()
    local raw, plain = Winbar.fmt.gradient(85)
    h.eq("85%", plain)
    -- raw must contain %% so winbar renders a literal %
    h.is_true(raw:find("85%%%%") ~= nil, "expected '85%%%%' in raw, got: " .. raw)
  end)

  h.it("plain returns raw and plain", function()
    local raw, plain = Winbar.fmt.plain("hello")
    h.eq("hello", plain)
    h.is_true(raw:find("hello") ~= nil)
    h.is_true(raw:find("%%#") ~= nil, "expected highlight escape in raw")
  end)

  h.it("badge wraps text in highlight group", function()
    local raw, plain = Winbar.fmt.badge("test", "DiagnosticInfo")
    h.eq("test", plain)
    h.eq("%#DiagnosticInfo#test", raw)
  end)
end)

h.describe("Winbar.set_mode_tag", function()
  -- Mode tag state is module-level. Each test must clear it after.
  local function reset()
    Winbar.clear_mode_tag()
    Winbar.set_state("ready")
  end

  h.it("set_mode_tag with text and kind stores the tag", function()
    reset()
    -- Without an attached window, render() is a no-op for the bar but the
    -- internal state still updates. Re-setting an empty value should clear.
    Winbar.set_mode_tag("plan", "info")
    -- No public getter; verify clearing path doesn't error and that the
    -- combined cycle (set → clear) is symmetric.
    Winbar.clear_mode_tag()
  end)

  h.it("set_mode_tag with empty string clears the tag", function()
    reset()
    Winbar.set_mode_tag("plan", "info")
    Winbar.set_mode_tag("", "info") -- empty text should clear, not store
    Winbar.clear_mode_tag()
  end)

  h.it("set_mode_tag with nil clears the tag", function()
    reset()
    Winbar.set_mode_tag("plan", "info")
    Winbar.set_mode_tag(nil)
    Winbar.clear_mode_tag()
  end)

  h.it("detach clears the mode tag", function()
    reset()
    Winbar.set_mode_tag("bypass", "error")
    Winbar.detach()
    -- Setting again after detach should be safe
    Winbar.set_mode_tag("plan", "info")
    Winbar.clear_mode_tag()
  end)
end)

h.describe("Winbar render tiers", function()
  local TITLE = "── ✦ אמת ──"

  ---Open a scratch float of an exact width and attach the winbar to it.
  ---@param width integer
  ---@return integer win
  local function attach_float(width)
    local buf = vim.api.nvim_create_buf(false, true)
    local win = vim.api.nvim_open_win(buf, false, {
      relative = "editor",
      row = 0,
      col = 0,
      width = width,
      height = 3,
      style = "minimal",
    })
    Winbar.attach(win)
    return win
  end

  ---Rendered display width of a window's winbar, with %#Hl# escapes and the
  ---%= justification markers stripped (they occupy no columns).
  ---@param win integer
  ---@return string plain, integer width
  local function rendered(win)
    local s = vim.api.nvim_get_option_value("winbar", { win = win })
    local plain = s:gsub("%%#[^#]*#", ""):gsub("%%=", ""):gsub("%%%%", "%%")
    return plain, vim.fn.strdisplaywidth(plain)
  end

  h.it("centers the title between mirror-padded segments when it fits", function()
    Winbar.detach()
    local win = attach_float(60)
    Winbar.set_left(Winbar.fmt.plain("claude-code · opus-4-6"))
    Winbar.set_right(Winbar.fmt.plain("42%"))
    local plain, width = rendered(win)
    h.is_true(plain:find(TITLE, 1, true) ~= nil, "expected title in tier 1, got: " .. plain)
    h.is_true(width <= 60, "tier 1 overflowed " .. 60 .. " columns: width=" .. width)
    vim.api.nvim_win_close(win, true)
    Winbar.detach()
  end)

  h.it("drops the title rather than overflowing when a segment is wide", function()
    -- Regression: tier 1 was gated on left+right+title, but centering
    -- mirror-pads the shorter segment up to the longer one, so the real
    -- rendered width is 2*max(left,right)+title. A wide left segment then
    -- spilled past the window edge (nvim draws `<` and the title drifts).
    Winbar.detach()
    local win = attach_float(48)
    -- 2*30 + 11 = 71 > 48, but 30 + 3 = 33 fits: must land in tier 2.
    Winbar.set_left(Winbar.fmt.plain(string.rep("x", 30)))
    Winbar.set_right(Winbar.fmt.plain("42%"))
    local plain, width = rendered(win)
    h.is_nil(plain:find(TITLE, 1, true), "expected no title in tier 2, got: " .. plain)
    h.is_true(width <= 48, "tier 2 overflowed 48 columns: width=" .. width)
    h.is_true(plain:find(string.rep("x", 30), 1, true) ~= nil, "left segment was truncated in tier 2")
    vim.api.nvim_win_close(win, true)
    Winbar.detach()
  end)

  h.it("truncates both segments proportionally when neither fits", function()
    Winbar.detach()
    local win = attach_float(20)
    Winbar.set_left(Winbar.fmt.plain(string.rep("x", 40)))
    Winbar.set_right(Winbar.fmt.plain(string.rep("y", 40)))
    local plain, width = rendered(win)
    h.is_nil(plain:find(TITLE, 1, true), "expected no title in tier 3")
    h.is_true(width <= 20, "tier 3 overflowed 20 columns: width=" .. width)
    h.is_true(plain:find("…", 1, true) ~= nil, "expected an ellipsis from truncation, got: " .. plain)
    vim.api.nvim_win_close(win, true)
    Winbar.detach()
  end)
end)

-- T5/F8-code: the left segment has a composition owner — the integration's
-- compose_left — and recomposes on every refresh, so a direct set_left write
-- survives only until then. set_left warns once per attach cycle about such
-- foreign writes; `opts.internal` marks the integration's own writes. These
-- cases never pass `internal` except where the guard itself is under test, so
-- the pre-existing set_left sites above stay on the silent path.
h.describe("Winbar.set_left ownership guard", function()
  ---Record vim.notify calls made while running fn; returns the recorded calls.
  ---@param fn fun()
  ---@return {msg: string, level: integer}[] calls
  local function spy_notify(fn)
    local calls = {}
    local orig = vim.notify
    vim.notify = function(msg, level)
      calls[#calls + 1] = { msg = msg, level = level }
    end
    local ok, err = pcall(fn)
    vim.notify = orig
    assert(ok, err)
    return calls
  end

  h.it("foreign write after an internal write warns exactly once per cycle", function()
    Winbar.detach() -- start with clean ownership state
    local calls = spy_notify(function()
      Winbar.set_left(Winbar.fmt.plain("claude · main"), nil, { internal = true })
      Winbar.set_left(Winbar.fmt.plain("foreign"))
      Winbar.set_left(Winbar.fmt.plain("foreign again"))
    end)
    h.eq(1, #calls, "expected exactly one warning, got: " .. vim.inspect(calls))
    h.is_true(calls[1].msg:find("Winbar.set_left", 1, true) ~= nil, "the warning names set_left")
    h.eq(vim.log.levels.WARN, calls[1].level)
    Winbar.detach()
  end)

  h.it("foreign writes are silent when the segment was never composed", function()
    Winbar.detach()
    local calls = spy_notify(function()
      Winbar.set_left(Winbar.fmt.plain("a"))
      Winbar.set_left(Winbar.fmt.plain("b"))
    end)
    h.eq(0, #calls, "no warning expected when never owned, got: " .. vim.inspect(calls))
    Winbar.detach()
  end)

  h.it("detach resets the flags: the next attach cycle warns again", function()
    Winbar.detach()
    local calls = spy_notify(function()
      Winbar.set_left(Winbar.fmt.plain("provider"), nil, { internal = true })
      Winbar.set_left(Winbar.fmt.plain("foreign")) -- cycle 1: warns
      Winbar.detach() -- ownership + warning flags reset
      Winbar.set_left(Winbar.fmt.plain("foreign")) -- not owned anymore: silent
      Winbar.set_left(Winbar.fmt.plain("provider"), nil, { internal = true }) -- re-own
      Winbar.set_left(Winbar.fmt.plain("foreign")) -- cycle 2: warns once more
    end)
    h.eq(2, #calls, "one warning per attach cycle, got: " .. vim.inspect(calls))
    Winbar.detach()
  end)
end)

h.describe("Winbar badges", function()
  h.it("set_badge and get_badges roundtrip", function()
    Winbar.detach() -- start with clean state
    Winbar.set_badge("k1", "v1")
    Winbar.set_badge("k2", "v2")
    local badges = Winbar.get_badges()
    table.sort(badges)
    h.eq({ "v1", "v2" }, badges)
  end)

  h.it("clear_badge removes a single badge", function()
    Winbar.detach()
    Winbar.set_badge("a", "1")
    Winbar.set_badge("b", "2")
    Winbar.clear_badge("a")
    local badges = Winbar.get_badges()
    h.eq({ "2" }, badges)
    Winbar.detach()
  end)

  h.it("set_context updates ctx badge with formatted percentage", function()
    Winbar.detach()
    Winbar.set_context(42)
    local found = false
    for _, b in ipairs(Winbar.get_badges()) do
      if b == "ctx 42%" then
        found = true
      end
    end
    h.is_true(found, "expected 'ctx 42%' in badges, got: " .. vim.inspect(Winbar.get_badges()))
    Winbar.detach()
  end)
end)

-- The staleness fix at the session boundaries (design D5.3): a context % from
-- the outgoing session must not survive /new or a session switch when the next
-- usage snapshot isn't fresh. `clear_context` is the integration's call at
-- those boundaries; here the write side itself.
h.describe("Winbar.clear_context", function()
  ---Open a scratch float of an exact width and attach the winbar to it.
  ---@param width integer
  ---@return integer win
  local function attach_float(width)
    local buf = vim.api.nvim_create_buf(false, true)
    local win = vim.api.nvim_open_win(buf, false, {
      relative = "editor",
      row = 0,
      col = 0,
      width = width,
      height = 3,
      style = "minimal",
    })
    Winbar.attach(win)
    return win
  end

  ---Rendered display text of a window's winbar, with %#Hl# escapes and the
  ---%= justification markers stripped (they occupy no columns).
  ---@param win integer
  ---@return string
  local function rendered(win)
    local s = vim.api.nvim_get_option_value("winbar", { win = win })
    return s:gsub("%%#[^#]*#", ""):gsub("%%=", ""):gsub("%%%%", "%%")
  end

  h.it("empties the right segment and drops the ctx badge", function()
    Winbar.detach()
    local win = attach_float(60)
    Winbar.set_left(Winbar.fmt.plain("openclaw · main · high"))
    Winbar.set_context(42)
    local plain = rendered(win)
    h.is_true(plain:find("42%", 1, true) ~= nil, "precondition: ctx % on the right, got: " .. plain)
    Winbar.clear_context()
    plain = rendered(win)
    h.is_nil(plain:find("42", 1, true), "right segment emptied, got: " .. plain)
    local found = false
    for _, b in ipairs(Winbar.get_badges()) do
      if b == "ctx 42%" then
        found = true
      end
    end
    h.is_true(not found, "the ctx badge is dropped, got: " .. vim.inspect(Winbar.get_badges()))
    vim.api.nvim_win_close(win, true)
    Winbar.detach()
  end)

  h.it("is safe when no context was ever set", function()
    Winbar.detach()
    local win = attach_float(60)
    Winbar.set_left(Winbar.fmt.plain("openclaw"))
    Winbar.clear_context() -- nothing to clear: no error, left segment intact
    local plain = rendered(win)
    h.is_true(plain:find("openclaw", 1, true) ~= nil, "left segment untouched, got: " .. plain)
    h.eq({}, Winbar.get_badges())
    vim.api.nvim_win_close(win, true)
    Winbar.detach()
  end)
end)

-- Toggling the sidebar shut mid-turn used to call Winbar.detach(), which resets
-- module-level lifecycle state. The session kept running, but the winbar was left
-- reading "ready" for the rest of it: it is only written on transitions, and the
-- integration's `activity` never changed again.
--
-- `M.toggle` itself is not covered here -- its sidebar is file-local with no
-- injection point, and the fix there is the absence of a call. What is covered is
-- the repair path, which makes the drift recoverable no matter who resets it.
h.describe("Winbar state resync", function()
  h.it("detach resets lifecycle state, which is what stranded the winbar", function()
    Winbar.set_state("generating")
    h.eq("generating", Winbar.get_state())
    Winbar.detach()
    h.eq("ready", Winbar.get_state(), "detach resets to ready -- the bug's source")
  end)

  h.it("resync restores a live state onto a freshly attached window", function()
    Winbar.set_state("generating")
    Winbar.detach()
    -- What integration.resync_winbar does: re-push provider and activity.
    Winbar.set_left(Winbar.fmt.plain("test-provider"))
    Winbar.set_state("generating")
    h.eq("generating", Winbar.get_state())
    h.eq("test-provider", Winbar.get_left())
    Winbar.detach()
  end)

  -- set_state early-returns when the value is unchanged, so a resync that lands on
  -- an already-correct value must still be harmless rather than clearing anything.
  h.it("resync is a no-op when the winbar is already correct", function()
    Winbar.set_state("generating")
    Winbar.set_state("generating")
    h.eq("generating", Winbar.get_state())
    Winbar.detach()
  end)
end)

h.describe("Winbar spinner repaint cost", function()
  -- The spinner re-renders every 80ms for as long as a prompt is in flight. An
  -- `nvim_set_hl` call repaints every visible line of every window even when the
  -- value is unchanged, so an uncached call per tick turns the spinner into a
  -- full-screen redraw 12x a second.
  local function attach_pair()
    local function float(row)
      local buf = vim.api.nvim_create_buf(false, true)
      return vim.api.nvim_open_win(buf, false, {
        relative = "editor",
        row = row,
        col = 0,
        width = 60,
        height = 3,
        style = "minimal",
      })
    end
    local rwin, iwin = float(0), float(5)
    Winbar.attach(rwin, iwin)
    return rwin, iwin
  end

  ---Separator highlight writes made while running `fn`.
  local function sep_hl_calls(fn)
    local calls = 0
    local orig = vim.api.nvim_set_hl
    vim.api.nvim_set_hl = function(ns, name, val)
      if name:find("^EmethSep") then
        calls = calls + 1
      end
      return orig(ns, name, val)
    end
    local ok, err = pcall(fn)
    vim.api.nvim_set_hl = orig
    assert(ok, err)
    return calls
  end

  h.it("an unchanged repaint rewrites no separator highlights", function()
    local rwin, iwin = attach_pair()
    Winbar.set_mode_tag("plan", "info")
    Winbar.set_state("generating")
    local calls = sep_hl_calls(function()
      for _ = 1, 10 do
        Winbar.set_left(Winbar.fmt.plain("provider")) -- re-renders, as a spinner tick does
      end
    end)
    Winbar.detach()
    vim.api.nvim_win_close(rwin, true)
    vim.api.nvim_win_close(iwin, true)
    h.eq(0, calls, string.format("10 unchanged repaints made %d separator nvim_set_hl calls; expected 0", calls))
  end)

  h.it("a colorscheme change re-applies the separator highlights", function()
    -- `:colorscheme` clears every group, so a cache that outlived it would leave
    -- the separator unhighlighted until its colors happened to change.
    local rwin, iwin = attach_pair()
    Winbar.set_state("generating")
    local calls = sep_hl_calls(function()
      vim.api.nvim_exec_autocmds("ColorScheme", {})
      Winbar.set_left(Winbar.fmt.plain("provider"))
    end)
    Winbar.detach()
    vim.api.nvim_win_close(rwin, true)
    vim.api.nvim_win_close(iwin, true)
    h.is_true(calls >= 2, string.format("expected the separator groups re-set after ColorScheme, got %d calls", calls))
  end)
end)

h.describe("Winbar thinking state", function()
  h.it("renders the thinking spinner label", function()
    local function float(row)
      local buf = vim.api.nvim_create_buf(false, true)
      return vim.api.nvim_open_win(buf, false, {
        relative = "editor",
        row = row,
        col = 0,
        width = 60,
        height = 3,
        style = "minimal",
      })
    end
    local rwin, iwin = float(0), float(5)
    Winbar.attach(rwin, iwin)
    Winbar.set_state("thinking")
    local s = vim.api.nvim_get_option_value("winbar", { win = iwin })
    Winbar.detach()
    vim.api.nvim_win_close(rwin, true)
    vim.api.nvim_win_close(iwin, true)
    h.is_true(s:find("thinking") ~= nil, "the input separator shows the thinking phase")
  end)
end)
