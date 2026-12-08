--- Tests for the openclaw provider registration and its `unloadable` eviction
--- predicate: the provider entry in the core registry, the predicate truth
--- table, and how `forget_unloadable` consults it per provider.

local h = require("tests.helpers")

local emeth = require("emeth")
emeth.setup({})

local Acp = require("emeth.acp")
local Sessions = require("emeth.sessions")

h.describe("openclaw provider registration", function()
  h.it("is offered in the provider picker, sorted with the rest", function()
    local saved_default = emeth.config.default_provider
    emeth.config.default_provider = nil
    local orig_select = vim.ui.select
    local items
    vim.ui.select = function(list, _, on_choice)
      items = list
      on_choice(nil) -- the user cancels: connect nothing
    end

    emeth.open()

    vim.ui.select = orig_select
    emeth.config.default_provider = saved_default
    local expected = vim.tbl_keys(Acp.config.providers)
    table.sort(expected)
    h.eq(expected, items, "every configured provider is offered, sorted")
    h.is_true(vim.tbl_contains(expected, "openclaw"), "openclaw must be among them")
  end)

  h.it("spawns `openclaw acp`", function()
    local cfg = Acp.config.providers.openclaw
    h.is_true(cfg ~= nil, "the openclaw provider is registered")
    h.eq("openclaw", cfg.command)
    h.eq({ "acp" }, cfg.args)
  end)
end)

h.describe("openclaw unloadable predicate", function()
  -- Read through the config after setup, so a deepcopy/merge that dropped the
  -- function would fail here rather than pass silently.
  local unloadable = Acp.config.providers.openclaw.unloadable

  local function acp_err(message)
    return { code = -32000, message = message }
  end

  h.it("is registered on the provider entry", function()
    h.eq("function", type(unloadable), "openclaw carries an unloadable predicate")
  end)

  h.it("evicts only the definitive unknown-session shapes", function()
    h.eq(true, unloadable(acp_err("Session 01J3XYZ456 not found")), "handle path: Session <id> not found")
    h.eq(true, unloadable(acp_err("Session key not found: agent:main:myapp-a1b2c3")), "key path: Session key not found")
    h.eq(true, unloadable("Session 01J3XYZ456 not found"), "a bare string error works too")
  end)

  h.it("keeps everything else -- fail-safe, uncertain means keep", function()
    -- Gateway-class: the session exists, its replay is gone (ledger trim).
    h.eq(
      false,
      unloadable(
        acp_err("Could not load this session's Gateway history. Reconnect to the Gateway and reload the session.")
      ),
      "gateway-class history failure"
    )
    -- Rate limit: transient; the session itself is fine.
    h.eq(false, unloadable(acp_err("ACP session creation rate limit exceeded. Try again later.")), "rate limit")
    -- Transport-class errors.
    h.eq(false, unloadable(acp_err("ACP stdout error: program finished with exit code: 1")), "transport")
    h.eq(false, unloadable(acp_err("connection refused")), "transport")
    -- nil and unknown shapes.
    h.eq(false, unloadable(nil), "nil")
    h.eq(false, unloadable({}), "no message")
    h.eq(false, unloadable({ message = 42 }), "non-string message")
  end)
end)

h.describe("forget_unloadable consults the provider predicate", function()
  local GATEWAY_ERR = {
    code = -32000,
    message = "Could not load this session's Gateway history. Reconnect to the Gateway and reload the session.",
  }
  local RATE_LIMIT_ERR = { code = -32000, message = "ACP session creation rate limit exceeded. Try again later." }
  local UNKNOWN_ERR = { code = -32000, message = "Session sess-t4 not found" }

  local n = 0
  ---Seed the index with a fresh session id (optionally without a provider).
  local function seed(provider)
    n = n + 1
    local sid = "sess-t4-" .. n
    Sessions.save({ session_id = sid, provider = provider, cwd = vim.fn.getcwd() })
    return sid
  end

  ---Resume `sid` against a stub integration registered as `active_provider`,
  ---and hand back the eviction callback emeth built for it.
  local function drive(active_provider, resume_provider, sid)
    local captured
    emeth._set_integration({
      load_session = function(_, cb)
        captured = cb
      end,
      disconnect = function() end,
    }, active_provider)
    emeth.resume(sid, resume_provider)
    emeth._set_integration(nil, nil)
    return captured
  end

  h.it("openclaw: evicts on a definitive unknown-session load failure", function()
    local sid = seed("openclaw")
    local cb = drive("openclaw", "openclaw", sid)
    cb(UNKNOWN_ERR, "load")
    h.is_nil(Sessions.get(sid), "the entry must be evicted")
  end)

  h.it("openclaw: keeps the entry for gateway-class and rate-limit failures", function()
    local sid1 = seed("openclaw")
    drive("openclaw", "openclaw", sid1)(GATEWAY_ERR, "load")
    h.is_true(Sessions.get(sid1) ~= nil, "a gateway-class failure must keep the entry")

    local sid2 = seed("openclaw")
    drive("openclaw", "openclaw", sid2)(RATE_LIMIT_ERR, "load")
    h.is_true(Sessions.get(sid2) ~= nil, "a rate-limit failure must keep the entry")
  end)

  h.it("openclaw: a connect-stage failure never evicts, whatever the error", function()
    local sid = seed("openclaw")
    drive("openclaw", "openclaw", sid)(UNKNOWN_ERR, "connect")
    h.is_true(Sessions.get(sid) ~= nil, "the agent failing to start must not evict")
  end)

  h.it("openclaw: a successful load (nil error) changes nothing", function()
    local sid = seed("openclaw")
    drive("openclaw", "openclaw", sid)(nil, nil)
    h.is_true(Sessions.get(sid) ~= nil, "success must keep the entry")
  end)

  h.it("falls back to the active provider when none is passed", function()
    -- An entry with no recorded provider and no caller hint: the predicate of
    -- the connected provider decides.
    local sid = seed(nil)
    local captured
    emeth._set_integration({
      load_session = function(_, cb)
        captured = cb
      end,
      disconnect = function() end,
    }, "openclaw")
    emeth.resume(sid)
    emeth._set_integration(nil, nil)
    captured(UNKNOWN_ERR, "load")
    h.is_nil(Sessions.get(sid), "the active provider's predicate decides: evict")
  end)

  h.it("a provider without a predicate keeps the old behavior: any failed load evicts", function()
    local saved = Acp.config.providers.test
    Acp.config.providers.test = { command = "echo", args = {} }

    local sid = seed("test")
    drive("test", "test", sid)(GATEWAY_ERR, "load")
    h.is_nil(Sessions.get(sid), "no predicate: even a gateway-class failure evicts, as before")

    Acp.config.providers.test = saved
  end)

  -- resume opened a real sidebar; close it so later files in the suite
  -- (test_sidebar.lua asserts against window geometry) start clean.
  emeth.close()
end)
