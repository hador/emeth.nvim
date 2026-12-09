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

  h.it("spawns `openclaw acp` without the bridge's cwd prefix", function()
    local cfg = Acp.config.providers.openclaw
    h.is_true(cfg ~= nil, "the openclaw provider is registered")
    h.eq("openclaw", cfg.command)
    -- The Gateway session carries the cwd itself; the bridge's
    -- `[Working directory: ...]` prompt prefix would be redundant noise.
    h.eq({ "acp", "--no-prefix-cwd" }, cfg.args)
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

-- ── The openclaw extension module ─────────────────────────────────
-- Session-key computation, the always_valid store, the boundary binding,
-- and /new-thread. Module-test style per tests/test_kiro_cli.lua.

local OC = require("emeth.integrations.openclaw")
local Commands = require("emeth.commands")

-- Sandbox for the slug tests: two dirs sharing the basename `proj`, plus one
-- whose basename carries characters the slug must sanitize.
local sandbox = vim.fn.stdpath("state") .. "/emeth-t8"
local dir_a = sandbox .. "/alpha/proj"
local dir_b = sandbox .. "/beta/proj"
local dir_odd = sandbox .. "/odd:name with spaces"
vim.fn.mkdir(dir_a, "p")
vim.fn.mkdir(dir_b, "p")
vim.fn.mkdir(dir_odd, "p")

---Minimal acp.Session stand-in: the event API plus the fields the boundary
---listener reads.
local function fake_session()
  local session = { session_id = nil, cwd = nil, provider_name = "openclaw" }
  local listeners = {}
  session.on = function(_, event, fn)
    listeners[event] = listeners[event] or {}
    listeners[event][#listeners[event] + 1] = fn
  end
  session.off = function(_, event, fn)
    local list = listeners[event]
    if not list then
      return
    end
    for i, f in ipairs(list) do
      if f == fn then
        table.remove(list, i)
        return
      end
    end
  end
  session.fire = function(_, event)
    for _, fn in ipairs(listeners[event] or {}) do
      fn()
    end
  end
  return session
end

---Minimal chat_ui.ChatView stand-in: counts message-action registrations (the
---no-rewind assertion) and new_session calls.
local function fake_view()
  local view = { actions = 0, new_sessions = 0 }
  view.add_action = function()
    view.actions = view.actions + 1
  end
  view.integration = {
    new_session = function()
      view.new_sessions = view.new_sessions + 1
    end,
  }
  return view
end

---Run `fn` inside `dir`, restoring the process cwd afterwards even on failure.
local function with_cwd(dir, fn)
  local saved = vim.fn.getcwd()
  vim.api.nvim_set_current_dir(dir)
  local ok, err = pcall(fn)
  vim.api.nvim_set_current_dir(saved)
  if not ok then
    error(err)
  end
end

h.describe("openclaw extension module", function()
  h.it("requires with no side effects", function()
    h.eq("function", type(OC.build_session_meta))
    h.eq("function", type(OC.setup))
    h.eq("table", type(OC.session_store))
    h.is_nil(Commands.get("new-thread"), "require alone registers nothing")
  end)

  h.it("session_store is always_valid and reports no transcript", function()
    h.eq(true, OC.session_store.always_valid, "the Gateway holds the history; nothing local goes stale")
    h.is_nil(OC.session_store.transcript_path({}, ""), "no local transcript file exists")
  end)

  h.it("derives the same key for the same cwd", function()
    with_cwd(dir_a, function()
      local first = OC.build_session_meta({}, "new")
      local second = OC.build_session_meta({}, "new")
      h.eq(first.sessionKey, second.sessionKey, "the key is deterministic per project")
      h.is_true(
        first.sessionKey:match("^agent:main:proj%-%w+$") ~= nil,
        "key shape agent:<agent>:<slug>: " .. tostring(first.sessionKey)
      )
    end)
  end)

  h.it("tells apart checkouts that share a basename", function()
    with_cwd(dir_a, function()
      local key_a = OC.build_session_meta({}, "new").sessionKey
      with_cwd(dir_b, function()
        local key_b = OC.build_session_meta({}, "new").sessionKey
        h.is_true(key_a ~= key_b, "the path hash keeps them distinct")
      end)
    end)
  end)

  h.it("defaults the agent to main and honours the configured one", function()
    with_cwd(dir_a, function()
      h.is_true(OC.build_session_meta({}, "new").sessionKey:match("^agent:main:") ~= nil, "no config: agent is main")
      h.is_true(
        OC.build_session_meta({ openclaw = { agent = "secondary" } }, "new").sessionKey:match("^agent:secondary:")
          ~= nil,
        "configured agent wins"
      )
      h.is_true(
        OC.build_session_meta({ openclaw = { agent = "" } }, "new").sessionKey:match("^agent:main:") ~= nil,
        "empty agent falls back to main"
      )
    end)
  end)

  h.it("sanitizes the basename into the key character class", function()
    with_cwd(dir_odd, function()
      local key = OC.build_session_meta({}, "new").sessionKey
      h.is_true(
        key:match("^agent:main:odd%-name%-with%-spaces%-%w+$") ~= nil,
        "spaces and colons become hyphens: " .. key
      )
    end)
  end)

  h.it("proposes nothing on a load, and clears a stale proposal", function()
    h.is_nil(OC.build_session_meta({}, "load"), "load returns nil meta")
    -- A failed session/new can leave a key pending; the next load must clear
    -- it so the key can never bind to an unrelated session's boundary.
    with_cwd(dir_a, function()
      OC.build_session_meta({}, "new")
    end)
    OC.build_session_meta({}, "load")
    local session = fake_session()
    local view = fake_view()
    local cleanup = OC.setup(session, view)
    session.session_id = "sess-t8-stale"
    session.cwd = dir_a
    session:fire("boundary")
    h.is_nil(Sessions.get("sess-t8-stale"), "a stale proposal records nothing")
    cleanup()
  end)

  h.it("/new-thread arms a one-shot unique key and starts a new session", function()
    local session = fake_session()
    local view = fake_view()
    local cleanup = OC.setup(session, view)
    with_cwd(dir_a, function()
      local cmd = Commands.get("new-thread")
      h.is_true(cmd ~= nil, "setup registers /new-thread")
      h.eq("builtin", cmd.source, "builtin survives command refreshes")
      cmd.execute("")
      h.eq(1, view.new_sessions, "it starts a new session when one is live")
      local fresh = OC.build_session_meta({}, "new").sessionKey
      local _, suffix = fresh:match("^(agent:main:proj%-%w+%-)(%w+)$")
      h.is_true(suffix ~= nil and #suffix == 8, "fresh key carries a short suffix: " .. fresh)
      local durable = OC.build_session_meta({}, "new").sessionKey
      h.is_true(durable:match("^agent:main:proj%-%w+$") ~= nil, "the flag is consumed: " .. durable)
      cmd.execute("")
      local fresh_again = OC.build_session_meta({}, "new").sessionKey
      h.is_true(fresh_again ~= fresh, "each fresh thread gets its own key: " .. fresh_again)
    end)
    cleanup()
    h.is_nil(Commands.get("new-thread"), "cleanup unregisters /new-thread")
  end)

  h.it("records the proposed key at the boundary, once, write-once", function()
    local session = fake_session()
    local view = fake_view()
    local cleanup = OC.setup(session, view)
    local proposed
    with_cwd(dir_a, function()
      proposed = OC.build_session_meta({}, "new").sessionKey
    end)
    session.session_id = "sess-t8-boundary"
    session.cwd = dir_a
    session:fire("boundary")
    local entry = Sessions.get("sess-t8-boundary")
    h.eq(proposed, entry and entry.agent_session_id, "the boundary records the proposed key")
    h.eq("openclaw", entry.provider)
    session:fire("boundary")
    Sessions.save({ session_id = "sess-t8-boundary", provider = "openclaw", cwd = dir_a })
    entry = Sessions.get("sess-t8-boundary")
    h.eq(proposed, entry.agent_session_id, "a later save without the field never clears it")
    cleanup()
    Sessions.remove("sess-t8-boundary")
  end)

  h.it("registers no rewind surface", function()
    local session = fake_session()
    local view = fake_view()
    local cleanup = OC.setup(session, view)
    h.eq(0, view.actions, "D3: omission is the mechanism -- no action is added")
    cleanup()
  end)

  vim.fn.delete(sandbox, "rf")
end)

-- ── The tool-call title transform ────────────────────────────────
-- The bridge's `formatToolTitle` packs an argument dump into
-- `tool_call.title` (`<tool>: <key>: <value>, ...`, values truncated at 100
-- chars with a literal `...`) and never re-sends it on `tool_call_update`;
-- the generic renderer reads the title as the invocation verbatim, so a dump
-- repeats its truncated command in header and body. The transform reduces
-- dumps to their tool-name portion. Title shape verified against the 2026.12
-- bundle's server chunk (`formatToolTitle` and the agent-event translator).

h.describe("openclaw tool-call title transform", function()
  local transform = OC._transform_update

  h.it("is exported as a function", function()
    h.eq("function", type(transform))
  end)

  h.it("reduces a bridge argument dump to its tool name", function()
    local u = {
      sessionUpdate = "tool_call",
      toolCallId = "t1",
      title = "exec: command: make test && echo done",
      rawInput = { command = "make test && echo done" },
      kind = "execute",
    }
    transform(u)
    h.eq("exec", u.title, "the dump collapses to the tool name")
    h.eq("make test && echo done", u.rawInput.command, "rawInput rides along untouched")
    h.eq("execute", u.kind, "kind untouched")
  end)

  h.it("mirrors the real bridge format: multi-arg dump, 100-char truncation", function()
    -- formatToolTitle: `${name}: ${entries.map(([k, v]) => `${k}: ${v.length > 100 ? truncate(v, 100) + "..." : v}`).join(", ")}`
    local long = string.rep("x", 150)
    local u = {
      sessionUpdate = "tool_call",
      title = ("read: path: /tmp/f, limit: %s..."):format(long:sub(1, 100)),
    }
    transform(u)
    h.eq("read", u.title)
  end)

  h.it("leaves a bare tool-name title (no args) alone", function()
    -- formatToolTitle returns the bare name when args are empty: already clean.
    local u = { sessionUpdate = "tool_call", title = "canvas" }
    transform(u)
    h.eq("canvas", u.title)
  end)

  h.it("passes titles without the dump shape through unchanged", function()
    local cases = {
      "Read the config file", -- no colon at all
      "Fix bug: in the login flow", -- prefix carries spaces: not identifier-shaped
      "foo:bar", -- colon without the bridge's separating space
      "A longer title: yes", -- multi-word prefix
    }
    for _, title in ipairs(cases) do
      local u = { sessionUpdate = "tool_call", title = title }
      transform(u)
      h.eq(title, u.title, "unchanged: " .. title)
    end
  end)

  h.it("reduces an identifier-prefixed title even when it is not a dump", function()
    -- Documented boundary: `Word: rest` opens like the dump. The args still
    -- reach the card through rawInput, so this degrades gracefully.
    local u = { sessionUpdate = "tool_call", title = "Notes: see the README" }
    transform(u)
    h.eq("Notes", u.title)
  end)

  h.it("is nil/empty-safe", function()
    local no_title = { sessionUpdate = "tool_call" }
    transform(no_title)
    h.is_nil(no_title.title, "a title-less tool_call survives")

    local empty = { sessionUpdate = "tool_call", title = "" }
    transform(empty)
    h.eq("", empty.title)

    local wrong_type = { sessionUpdate = "tool_call", title = 42 }
    transform(wrong_type)
    h.eq(42, wrong_type.title, "a non-string title is left alone")

    transform(nil) -- never raises
  end)

  h.it("leaves a title-less tool_call_update alone", function()
    -- The bridge never re-sends a title on updates; status/output must pass.
    local u = {
      sessionUpdate = "tool_call_update",
      toolCallId = "t1",
      status = "completed",
      rawOutput = "done",
    }
    transform(u)
    h.is_nil(u.title)
    h.eq("completed", u.status)
  end)

  h.it("normalizes a dump title if an update ever re-sends one", function()
    local u = { sessionUpdate = "tool_call_update", toolCallId = "t1", title = "exec: command: ls" }
    transform(u)
    h.eq("exec", u.title)
  end)

  h.it("never touches other update kinds", function()
    local u = { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "hi" } }
    transform(u)
    h.is_nil(u.title)
  end)

  h.it("is idempotent", function()
    local u = { sessionUpdate = "tool_call", title = "exec: command: ls" }
    transform(u)
    transform(u)
    h.eq("exec", u.title)
  end)

  h.it("setup registers it on the integration and cleanup clears it", function()
    local session = fake_session()
    local view = fake_view()
    local registered, cleared = {}, 0
    view.integration.set_transform_update = function(fn)
      if fn == nil then
        cleared = cleared + 1
      else
        registered[#registered + 1] = fn
      end
    end
    local cleanup = OC.setup(session, view)
    h.eq(1, #registered, "setup registers exactly one transform")
    local u = { sessionUpdate = "tool_call", title = "exec: command: ls" }
    registered[1](u)
    h.eq("exec", u.title, "the registered function is the normalizer")
    cleanup()
    h.eq(1, cleared, "cleanup unregisters the transform")
  end)

  h.it("renders as a clean card: tool-name header, full command in the body", function()
    -- End-to-end shape with what acp_updates stores after the transform ran:
    -- the (normalized) update rides as metadata.tool_call; the item's name
    -- comes from `kind`. Long command: the header shows `exec: <first 100>…`,
    -- the body the complete command fenced as bash + the tool output.
    local Message = require("emeth.message")
    local Render = require("emeth.ui.render")
    local cmd = string.rep("echo step; ", 12) .. "echo done" -- 122 chars
    h.is_true(#cmd > 100, "the command must outlast the header clamp")

    local msg = Message:new("assistant", {
      type = "tool_use",
      name = "execute", -- kind wins over title in acp_updates
      id = "t1",
      input = { command = cmd },
      status = "completed",
    }, {
      _expanded = true,
      tool_call = {
        sessionUpdate = "tool_call",
        toolCallId = "t1",
        title = "exec", -- post-transform
        status = "completed",
        kind = "execute",
        rawInput = { command = cmd },
        content = { { type = "content", content = { type = "text", text = "all done" } } },
      },
    })

    local all = ""
    for _, l in ipairs(Render.render_message(msg, {})) do
      all = all .. tostring(l) .. "\n"
    end

    h.is_true(all:find("exec: " .. cmd:sub(1, 100), 1, true) ~= nil, "header: tool name + clamped command")
    h.is_true(all:find("command: ", 1, true) == nil, "the dump's `command:` key is gone")
    h.is_true(all:find("```bash", 1, true) ~= nil, "the body fences the invocation as bash")
    h.is_true(all:find(cmd, 1, true) ~= nil, "the body carries the complete command")
    h.is_true(all:find("all done", 1, true) ~= nil, "the body carries the tool output")
  end)
end)

-- ── The subagent attribution lift ────────────────────────────
-- Child subagent tool calls arrive tagged with
-- `_meta.openclaw.parentToolCallId` -- the spawning tool's id. The transform
-- lifts it onto the generic `parent_tool_call_id` the dispatcher nests on
-- (mirroring the claudeCode seam), so the child call folds under the
-- subagent card instead of burying the main transcript. The child-key fields
-- (`childSessionKey`, `spawnedBy`) are not consumed here -- nesting keys off
-- the parent id alone.

h.describe("openclaw subagent attribution lift", function()
  local transform = OC._transform_update

  h.it("lifts parentToolCallId onto parent_tool_call_id", function()
    local u = {
      sessionUpdate = "tool_call",
      toolCallId = "t1",
      title = "exec: command: echo hi",
      kind = "execute",
      _meta = {
        openclaw = {
          parentToolCallId = "call_parent",
          childSessionKey = "agent:worker:child-1",
          spawnedBy = "call_parent",
        },
      },
    }
    transform(u)
    h.eq("call_parent", u.parent_tool_call_id, "the meta lifts onto the generic field")
    h.eq("exec", u.title, "the title transform still runs")
  end)

  h.it("lifts on tool_call_update too", function()
    local u = {
      sessionUpdate = "tool_call_update",
      toolCallId = "t1",
      status = "completed",
      _meta = { openclaw = { parentToolCallId = "call_parent" } },
    }
    transform(u)
    h.eq("call_parent", u.parent_tool_call_id)
    h.eq("completed", u.status)
  end)

  h.it("leaves updates without the meta untouched", function()
    local u = { sessionUpdate = "tool_call", toolCallId = "t1", title = "exec: command: ls" }
    transform(u)
    h.is_nil(u.parent_tool_call_id, "no meta: no lift")

    local other = { sessionUpdate = "tool_call", title = "Read x.lua", _meta = { claudeCode = { toolName = "Read" } } }
    transform(other)
    h.is_nil(other.parent_tool_call_id, "a foreign _meta namespace does not lift")
  end)

  h.it("ignores malformed meta without raising", function()
    local cases = {
      { _meta = "not a table" },
      { _meta = { openclaw = "not a table" } },
      { _meta = { openclaw = {} } },
      { _meta = { openclaw = { parentToolCallId = "" } } },
      { _meta = { openclaw = { parentToolCallId = 42 } } },
    }
    for _, extra in ipairs(cases) do
      local u = { sessionUpdate = "tool_call", toolCallId = "t1", title = "exec" }
      for k, v in pairs(extra) do
        u[k] = v
      end
      transform(u)
      h.is_nil(u.parent_tool_call_id, "no lift for malformed meta")
      h.eq("exec", u.title, "the title still passes through")
    end
  end)

  h.it("never touches other update kinds", function()
    local u = {
      sessionUpdate = "agent_message_chunk",
      content = { type = "text", text = "hi" },
      _meta = { openclaw = { parentToolCallId = "call_parent" } },
    }
    transform(u)
    h.is_nil(u.parent_tool_call_id, "the lift is tool-card-only")
  end)

  h.it("is idempotent", function()
    local u = {
      sessionUpdate = "tool_call",
      title = "exec: command: ls",
      _meta = { openclaw = { parentToolCallId = "call_parent" } },
    }
    transform(u)
    transform(u)
    h.eq("call_parent", u.parent_tool_call_id)
    h.eq("exec", u.title)
  end)
end)

-- ── The winbar_parts hook ──────────────────────────────────────
-- Left-segment part derivation (design D4): the agent from four sources in a
-- fixed order, the thinking level from the thought_level option with a
-- mode_id fallback, bare display, omit-when-missing, side-effect-free.

h.describe("openclaw winbar_parts", function()
  -- The t8 sandbox is gone by the time this block runs; build_session_meta
  -- needs a cwd to propose a key from, so this block owns a small one.
  local sandbox_t12 = vim.fn.stdpath("state") .. "/emeth-t12"
  local dir_t12 = sandbox_t12 .. "/proj"
  vim.fn.mkdir(dir_t12, "p")

  ---Clear any stale proposed key so a test starts from a known seam state.
  ---`build_session_meta` with kind = "load" clears `pending_key`.
  local function reset_pending()
    OC.build_session_meta({}, "load")
  end

  h.it("is exported as a function", function()
    h.eq("function", type(OC.winbar_parts))
  end)

  h.it("agent: the proposed key wins over every other source, and is not consumed", function()
    reset_pending()
    -- Propose a key for a non-default agent; winbar_parts must read it without
    -- consuming it (the boundary listener owns pending_key).
    with_cwd(dir_t12, function()
      OC.build_session_meta({ openclaw = { agent = "pending-agent" } }, "new")
    end)
    local session = fake_session()
    session.session_id = "agent:other:sess-x" -- key-shaped, but older than the proposal
    h.eq("pending-agent", OC.winbar_parts(session)[1], "the freshest proposal is the first source")
    h.eq("pending-agent", OC.winbar_parts(session)[1], "side-effect-free: the proposal survives the call")
    reset_pending()
  end)

  h.it("agent: a key-shaped session id is parsed, thread suffix included", function()
    reset_pending()
    local session = fake_session()
    session.session_id = "agent:main:proj-a1b2c3"
    h.eq("main", OC.winbar_parts(session)[1], "agent:<name>:<slug> parses the name")
    session.session_id = "agent:my-agent:proj-a1b2c3-deadbeef"
    h.eq("my-agent", OC.winbar_parts(session)[1], "a thread-suffixed key parses the same")
  end)

  h.it("agent: the index entry's agent_session_id is the next source", function()
    reset_pending()
    local sid = "sess-t12-index"
    Sessions.remove(sid)
    Sessions.save({
      session_id = sid,
      provider = "openclaw",
      cwd = dir_t12,
      agent_session_id = "agent:indexed-agent:proj-x",
    })
    local session = fake_session()
    session.session_id = sid -- not key-shaped: falls through to the index
    h.eq("indexed-agent", OC.winbar_parts(session)[1])
    Sessions.remove(sid)
  end)

  h.it("agent: config.openclaw.agent is the fallback, defaulting to main", function()
    reset_pending()
    local session = fake_session()
    session.session_id = "sess-t12-plain" -- not key-shaped, not indexed
    h.is_nil(Sessions.get(session.session_id), "precondition: no index entry")
    local saved = emeth.config.openclaw
    emeth.config.openclaw = nil
    h.eq("main", OC.winbar_parts(session)[1], "no config: the default agent")
    emeth.config.openclaw = { agent = "configured-agent" }
    h.eq("configured-agent", OC.winbar_parts(session)[1], "the configured agent wins over the default")
    emeth.config.openclaw = { agent = "" }
    h.eq("main", OC.winbar_parts(session)[1], "an empty agent falls back to main")
    emeth.config.openclaw = saved
  end)

  h.it("thinking: the thought_level option is the primary source, mode_id the fallback", function()
    reset_pending()
    local session = fake_session()
    session.extensions = { mode_id = "high" }
    h.eq("high", OC.winbar_parts(session)[2], "mode_id renders bare when the option is absent")

    session = fake_session()
    session.extensions = { config_options = { thought_level = { currentValue = "xhigh" } } }
    h.eq("xhigh", OC.winbar_parts(session)[2], "the option's current value is the thinking part")

    -- The bridge does not push mode changes while idle, so a picker-driven
    -- level change lands in the option's currentValue immediately while
    -- mode_id stays stale until the next new/load: the option must win.
    session = fake_session()
    session.extensions = {
      mode_id = "adaptive",
      config_options = { thought_level = { currentValue = "xhigh" } },
    }
    h.eq("xhigh", OC.winbar_parts(session)[2], "the option wins when both are known")
  end)

  h.it("thinking: omitted when neither source is known", function()
    reset_pending()
    local session = fake_session()
    session.extensions = {}
    h.eq({ "main" }, OC.winbar_parts(session), "agent-only composition when the level is unknown")
  end)

  h.it("composes both parts bare for the common case", function()
    reset_pending()
    local session = fake_session()
    session.session_id = "agent:my-agent:proj-a1b2c3"
    session.extensions = { mode_id = "high" }
    h.eq({ "my-agent", "high" }, OC.winbar_parts(session))
  end)

  vim.fn.delete(sandbox_t12, "rf")
end)
