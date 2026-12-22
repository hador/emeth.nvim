--- Tests for emeth's entry point (init.lua) that need no agent process.

local h = require("tests.helpers")

local emeth = require("emeth")
emeth.setup({})

h.describe("Rovo provider registration", function()
  h.it("uses the standalone Rovo CLI in ACP mode", function()
    local session = require("emeth.acp").create_session("rovo")
    h.eq("rovo", session.client.config.command)
    h.eq({ "acp" }, session.client.config.args)
  end)
end)

h.describe("emeth.open without a provider", function()
  h.it("asks which provider when no default_provider is set; cancelling connects nothing", function()
    local saved_default = emeth.config.default_provider
    emeth.config.default_provider = nil
    local orig_select = vim.ui.select
    local items
    vim.ui.select = function(list, _, on_choice)
      items = list
      on_choice(nil) -- the user cancels
    end

    emeth.open()

    vim.ui.select = orig_select
    emeth.config.default_provider = saved_default
    local expected = vim.tbl_keys(require("emeth.acp").config.providers)
    table.sort(expected)
    h.eq(expected, items, "every configured provider is offered, sorted")
    h.is_nil(emeth._integration, "a cancelled pick must not connect anything")
  end)
end)

-- T10: the resume retry. A load-stage failure on an entry whose durable
-- `agent_session_id` differs from the entry id retries the load by that id
-- once; success re-keys the entry to it. Driven through `emeth.resume` with a
-- stub integration -- the same pattern test_openclaw_provider.lua uses for
-- `forget_unloadable`.
h.describe("resume retry via agent_session_id", function()
  local Sessions = require("emeth.sessions")

  -- The trimmed-handle failure class (§2.3): retryable, kept by D4.
  local GATEWAY_ERR = {
    code = -32000,
    message = "Could not load this session's Gateway history. Reconnect to the Gateway and reload the session.",
  }
  local UNKNOWN_ERR = { code = -32000, message = "Session sess-t10-gone not found" }

  local n = 0
  ---Seed a handle-keyed openclaw entry, resume it against a stub integration,
  ---and answer the load with `first_err`/`first_stage`. The stub's
  ---connect_and_load -- the retry vehicle -- answers with `retry_err` at once.
  ---@param first_err any  the error the first load answers with
  ---@param first_stage "connect"|"load"|nil
  ---@param retry_err any  the error the retry answers with (nil = success)
  ---@param durable? string|false  the entry's agent_session_id; `false` seeds none, `"@same"` seeds the handle itself
  ---@return table rec  { handle, key, load_ids, retry_ids }
  local function drive(first_err, first_stage, retry_err, durable)
    local rec = { load_ids = {}, retry_ids = {} }
    emeth._set_integration({
      -- Dot-call: the integration's methods take (session_id, cb) directly.
      load_session = function(sid, cb)
        rec.load_ids[#rec.load_ids + 1] = sid
        rec.load_cb = cb
      end,
      connect_and_load = function(sid, cb)
        rec.retry_ids[#rec.retry_ids + 1] = sid
        cb(retry_err)
      end,
      disconnect = function() end,
    }, "openclaw")
    n = n + 1
    local handle = "sess-t10-" .. n
    local key
    if durable == false then
      key = nil
    elseif durable == "@same" then
      key = handle
    else
      key = durable or ("agent:main:proj-t10-" .. n)
    end
    Sessions.save({ session_id = handle, provider = "openclaw", cwd = vim.fn.getcwd(), agent_session_id = key })
    emeth.resume(handle, "openclaw")
    h.eq(1, #rec.load_ids, "resume loads by the entry's own id")
    h.eq(handle, rec.load_ids[1])
    rec.load_cb(first_err, first_stage)
    emeth._set_integration(nil, nil)
    rec.handle = handle
    rec.key = key
    return rec
  end

  h.it("a load-stage failure retries once by the durable id and re-keys the entry on success", function()
    local rec = drive(GATEWAY_ERR, "load", nil)
    h.eq(1, #rec.retry_ids, "exactly one retry")
    h.eq(rec.key, rec.retry_ids[1], "the retry loads by the durable agent_session_id")
    h.is_nil(Sessions.get(rec.handle), "the handle-keyed row is gone")
    local e = Sessions.get(rec.key)
    h.is_true(e ~= nil, "the entry survives under the durable key")
    h.eq("openclaw", e.provider, "provider is unchanged")
    h.is_true(e.cwd ~= nil, "the entry keeps its cwd")
    h.is_nil(e.agent_session_id, "the durable field now equals the entry id")
  end)

  h.it("a successful load never retries", function()
    local rec = drive(nil, nil, nil)
    h.eq(0, #rec.retry_ids, "success is not retried")
    h.is_true(Sessions.get(rec.handle) ~= nil, "the entry stays keyed by its own id")
    h.is_nil(Sessions.get(rec.key))
  end)

  h.it("a failed retry keeps the entry exactly as before the retry landed (D4)", function()
    local rec = drive(GATEWAY_ERR, "load", GATEWAY_ERR)
    h.eq(1, #rec.retry_ids, "the one retry happens and is not repeated")
    h.is_true(Sessions.get(rec.handle) ~= nil, "a retryable failure keeps the entry")
    h.is_nil(Sessions.get(rec.key), "no re-key on failure")
  end)

  h.it("a definitive failure still evicts after a failed retry: the failure path is unchanged", function()
    local rec = drive(UNKNOWN_ERR, "load", GATEWAY_ERR)
    h.eq(1, #rec.retry_ids, "even a definitive failure gets the one retry")
    h.is_nil(Sessions.get(rec.handle), "D4 evicts on the original definitive error")
  end)

  h.it("a connect-stage failure never retries: the agent simply did not start", function()
    local rec = drive(GATEWAY_ERR, "connect", nil)
    h.eq(0, #rec.retry_ids, "no retry when the agent failed to start")
    h.is_true(Sessions.get(rec.handle) ~= nil, "the entry survives")
  end)

  h.it("an entry without a durable id never retries", function()
    local rec = drive(GATEWAY_ERR, "load", nil, false)
    h.eq(0, #rec.retry_ids)
    h.is_true(Sessions.get(rec.handle) ~= nil, "the entry survives untouched")
  end)

  h.it("an entry whose durable id equals its session id never retries", function()
    local rec = drive(GATEWAY_ERR, "load", nil, "@same")
    h.eq(0, #rec.retry_ids)
    h.is_true(Sessions.get(rec.handle) ~= nil, "the entry survives untouched")
  end)

  h.it("opts.on_done fires exactly once when the lifecycle settles, with the final error", function()
    -- Success after a retry: one call, nil error.
    local rec = { load_ids = {}, retry_ids = {} }
    emeth._set_integration({
      load_session = function(sid, cb)
        rec.load_ids[#rec.load_ids + 1] = sid
        rec.load_cb = cb
      end,
      connect_and_load = function(sid, cb)
        rec.retry_ids[#rec.retry_ids + 1] = sid
        cb(nil)
      end,
      disconnect = function() end,
    }, "openclaw")
    n = n + 1
    local handle = "sess-t10-" .. n
    Sessions.save({
      session_id = handle,
      provider = "openclaw",
      cwd = vim.fn.getcwd(),
      agent_session_id = "agent:main:proj-t10-" .. n,
    })
    -- NB: count calls explicitly, not by appending — a successful retry
    -- delivers `nil`, and `t[#t + 1] = nil` is a no-op that never grows the
    -- table, so an append-style log would silently report zero calls.
    local done_calls, last_err = 0, nil
    emeth.resume(handle, "openclaw", {
      on_done = function(err)
        done_calls = done_calls + 1
        last_err = err
      end,
    })
    h.eq(0, done_calls, "not fired before the load settles")
    rec.load_cb(GATEWAY_ERR, "load")
    h.eq(1, #rec.retry_ids, "the retry happened")
    h.eq(1, done_calls, "on_done fires exactly once across a retry")
    h.is_nil(last_err, "the final error is nil after a successful retry")
    emeth._set_integration(nil, nil)

    -- Failure without a durable id (no retry): the error reaches on_done.
    local retry2 = {}
    emeth._set_integration({
      load_session = function(sid, cb)
        rec.load_ids[#rec.load_ids + 1] = sid
        rec.load_cb = cb
      end,
      connect_and_load = function(sid, cb)
        retry2[#retry2 + 1] = sid
        cb(GATEWAY_ERR)
      end,
      disconnect = function() end,
    }, "openclaw")
    n = n + 1
    local handle2 = "sess-t10-" .. n
    Sessions.save({ session_id = handle2, provider = "openclaw", cwd = vim.fn.getcwd() })
    local done2, err2 = 0, nil
    emeth.resume(handle2, "openclaw", {
      on_done = function(err)
        done2 = done2 + 1
        err2 = err
      end,
    })
    rec.load_cb(GATEWAY_ERR, "load")
    h.eq(0, #retry2, "no retry without a durable id")
    h.eq(1, done2, "on_done fires on failure too")
    h.eq(GATEWAY_ERR, err2, "the load error reaches on_done")
    emeth._set_integration(nil, nil)
  end)

  -- resume opened a real sidebar; close it so later files in the suite start clean.
  emeth.close()
end)

-- T30/F1: the history picker's `D` (destroy) used to guard and delete through a
-- raw `session` field the integration table never exposed, so in production both
-- branches were dead: the active session was deletable and `D` behaved like `d`
-- (forget-only). The guard now reads `integration.session_id()` and the
-- agent-side delete rides the integration's `delete_session` (whose forwarding
-- to `Session:delete` is covered in test_acp_lifecycle.lua).
h.describe("destroy_session (history picker `D`)", function()
  local Sessions = require("emeth.sessions")

  ---Install a stub integration carrying the surface destroy_session reads, and
  ---return a recorder for the agent-side delete.
  ---@param active_id string|nil  what `session_id()` reports as the live session
  ---@param provider string
  local function stub_integration(active_id, provider)
    local rec = { delete_ids = {} }
    emeth._set_integration({
      session_id = function()
        return active_id
      end,
      delete_session = function(session_id, cb)
        rec.delete_ids[#rec.delete_ids + 1] = session_id
        rec.delete_cb = cb
      end,
      disconnect = function() end,
    }, provider)
    return rec
  end

  h.it("refuses the active session, with a reason, and keeps its index entry", function()
    local rec = stub_integration("sess-live", "test")
    Sessions.save({ session_id = "sess-live", provider = "test", cwd = vim.fn.getcwd() })
    local ok, reason = emeth.destroy_session({ session_id = "sess-live", provider = "test" })
    h.eq(false, ok, "the active session is refused")
    h.eq("cannot delete the active session", reason)
    h.eq(0, #rec.delete_ids, "nothing is sent to the agent")
    h.is_true(Sessions.get("sess-live") ~= nil, "the index entry stays")
    emeth._set_integration(nil, nil)
  end)

  h.it("deletes a non-active session agent-side when the provider matches", function()
    local rec = stub_integration("sess-live", "test")
    Sessions.save({ session_id = "sess-other", provider = "test", cwd = vim.fn.getcwd() })
    local ok, reason = emeth.destroy_session({ session_id = "sess-other", provider = "test" })
    h.is_true(ok, "the delete goes through")
    h.is_nil(reason)
    h.is_nil(Sessions.get("sess-other"), "the index entry is removed")
    h.eq(1, #rec.delete_ids, "the agent-side delete fires exactly once")
    h.eq("sess-other", rec.delete_ids[1], "it targets the destroyed session, not the live one")
    rec.delete_cb(nil) -- success answers silently
    h.is_true(Sessions.get("sess-live") ~= nil, "the live session is untouched")
    emeth._set_integration(nil, nil)
  end)

  h.it("stays index-only when the provider differs or nothing is connected", function()
    -- Mismatched provider: no agent-side delete — driving one agent's history
    -- through another agent's live client is never what the keystroke meant.
    local rec = stub_integration("sess-live", "test")
    Sessions.save({ session_id = "sess-foreign", provider = "other-agent", cwd = vim.fn.getcwd() })
    local ok = emeth.destroy_session({ session_id = "sess-foreign", provider = "other-agent" })
    h.is_true(ok)
    h.eq(0, #rec.delete_ids, "no agent-side delete across providers")
    h.is_nil(Sessions.get("sess-foreign"), "the index entry still goes")
    emeth._set_integration(nil, nil)

    -- No integration at all: forget-only is all that is left.
    Sessions.save({ session_id = "sess-lonely", provider = "test", cwd = vim.fn.getcwd() })
    local ok2 = emeth.destroy_session({ session_id = "sess-lonely", provider = "test" })
    h.is_true(ok2)
    h.is_nil(Sessions.get("sess-lonely"))
  end)
end)
