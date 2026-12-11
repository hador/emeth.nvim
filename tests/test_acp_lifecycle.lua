--- Session lifecycle tests for `emeth.integrations.acp`: connect/abort, cancel,
--- steering, buffer reloads, session config options (/model etc.) and the
--- session-id announcements at each boundary.

local h = require("tests.helpers")
local H = require("tests.acp_harness")
local Session = require("emeth.acp.session")
local Acp = require("emeth.integrations.acp")
local Winbar = H.winbar()
local make_view = H.make_view
local make_setup = H.setup

---Record every Winbar.set_state call; returns the list and an undo.
---@return string[] states, fun() undo
local function spy_state()
  local states = {}
  local prev = Winbar.set_state
  Winbar.set_state = function(s)
    states[#states + 1] = s
  end
  return states, function()
    Winbar.set_state = prev
  end
end
local flush = H.flush
local press = H.press

-- Global stubs; released at the bottom of this file.
local restore = H.install()

h.describe("acp integration: abort stuck connect", function()
  h.it("Ctrl+C during a pending handshake tears down and messages the user", function()
    local session = Session:new("test")
    local view = make_view()
    local integration = Acp.setup_integration(view, session)

    -- Simulate a handshake that never completes (e.g. a launcher running
    -- updates before it execs the agent): connect() never calls back, so
    -- activity stays "connecting".
    session.connect = function() end
    local disconnected = false
    session.disconnect = function()
      disconnected = true
    end

    integration.connect()

    -- <C-c> is bound to do_cancel; pressing it should abort the connect.
    h.is_true(press("<C-c>"), "C-c keymap should be bound")
    flush() -- the abort notice is deferred (view:notice); drain before asserting it
    h.is_true(disconnected, "session should be torn down on abort")
    local last = view.messages[#view.messages]
    h.is_true(last:text():find("aborted", 1, true) ~= nil, "should report the abort to the user")
  end)

  h.it("an agent process that exits on its own is reported in the transcript", function()
    local session, view = make_setup()
    local states, undo = spy_state()
    session:_emit("update", { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "working" } })
    flush()
    session:_emit("exit", 1, 0)
    flush()
    undo()
    local last = view.messages[#view.messages]
    h.is_true(last:text():find("agent process exited (code 1", 1, true) ~= nil, last:text())
    h.eq("ready", states[#states], "nothing runs any more")
  end)

  h.it("Ctrl+C does nothing when idle and connected", function()
    local _, view = make_setup() -- _state = "ready", activity = "idle"
    local before = #view.messages
    press("<C-c>")
    h.eq(before, #view.messages)
  end)
end)

h.describe("acp integration: cancel during auto-resumed streaming", function()
  -- Reproduces: claude auto-resumes a session — session/prompt callback has
  -- fired (activity → idle), then updates start streaming again on the same
  -- session (activity → generating). Cancel must still work.
  h.it("Ctrl+C cancels when updates stream while session state is ready", function()
    local session, view = make_setup() -- _state = "ready"
    local cancelled = false
    session.cancel = function()
      cancelled = true
    end

    -- Streaming resumes with no prompt in flight.
    session:_emit("update", { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "resumed" } })

    h.is_true(press("<C-c>"), "C-c keymap should be bound")
    flush() -- the cancel notice is deferred (view:notice); drain before asserting it
    h.is_true(cancelled, "session:cancel() must fire when activity is generating")
    local last = view.messages[#view.messages]
    h.is_true(last:text():find("cancelled", 1, true) ~= nil, "should report the cancel")
  end)

  h.it("Ctrl+C stays a no-op when idle and nothing is streaming", function()
    local session, view = make_setup()
    local cancelled = false
    session.cancel = function()
      cancelled = true
    end
    local before = #view.messages
    press("<C-c>")
    h.is_true(not cancelled, "no cancel when idle")
    h.eq(before, #view.messages)
  end)

  h.it("metadata-only updates do not arm cancel", function()
    local session, view = make_setup()
    local cancelled = false
    session.cancel = function()
      cancelled = true
    end
    session:_emit("update", { sessionUpdate = "usage_update", used = 10, size = 100 })
    flush()
    local before = #view.messages
    press("<C-c>")
    h.is_true(not cancelled, "usage_update alone must not arm cancel")
    h.eq(before, #view.messages)
  end)

  h.it("trailing updates after cancel do not re-arm cancel", function()
    local session, view = make_setup()
    local cancel_count = 0
    session.cancel = function()
      cancel_count = cancel_count + 1
    end

    session:_emit("update", { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "x" } })
    press("<C-c>")
    h.eq(1, cancel_count)

    -- Trailing chunk arrives after the cancel; a second C-c must be a no-op.
    session:_emit("update", { sessionUpdate = "agent_message_chunk", content = { type = "text", text = "tail" } })
    local before = #view.messages
    press("<C-c>")
    h.eq(1, cancel_count, "trailing updates must not re-arm cancel")
    h.eq(before, #view.messages)
  end)
end)

-- claude-acp 0.97: Claude Code starts turns of its own with no prompt open (to
-- answer a background-task notification). The update-driven flip above arms
-- "generating" for them, but there is no prompt response to settle it -- the
-- winbar stuck on "generating". The turn's result usage_update (the only one
-- carrying `cost`) is the end marker.
h.describe("acp integration: unsolicited turn end", function()
  local function chunk(session, text)
    session:_emit("update", { sessionUpdate = "agent_message_chunk", content = { type = "text", text = text } })
  end
  local function result_usage(session)
    session:_emit("update", {
      sessionUpdate = "usage_update",
      used = 10,
      size = 100,
      cost = { amount = 0.27, currency = "USD" },
    })
  end
  ---Record winbar states for one test; the module-level stub swallows them.
  h.it("returns to ready on the unsolicited turn's result usage", function()
    local session = make_setup()
    local cancelled = false
    session.cancel = function()
      cancelled = true
    end
    local states, undo = spy_state()
    chunk(session, "Background task completed")
    flush()
    h.eq("generating", states[#states])
    result_usage(session)
    flush()
    undo()
    h.eq("ready", states[#states], "the turn's result must settle the winbar")
    press("<C-c>")
    h.is_true(not cancelled, "nothing is in flight once the turn has ended")
  end)

  h.it("an extension can settle it with settle_turn, but not a prompted turn", function()
    local session, view = make_setup()
    local states, undo = spy_state()
    chunk(session, "Worker finished")
    flush()
    h.eq("generating", states[#states])
    h.eq(true, view.integration.settle_turn())
    flush()
    h.eq("ready", states[#states])
    h.eq(false, view.integration.settle_turn(), "nothing running: no-op")
    -- With a prompt in flight its response owns settling.
    local captured
    session.client.send_prompt = function(_, _sid, _prompt, cb)
      captured = cb
    end
    view.on_submit("do a thing")
    chunk(session, "working")
    flush()
    h.eq(false, view.integration.settle_turn())
    captured({ stopReason = "end_turn" }, nil)
    flush()
    undo()
    h.eq("ready", states[#states])
  end)

  h.it("a usage_update without cost does not end it", function()
    local session = make_setup()
    local cancelled = false
    session.cancel = function()
      cancelled = true
    end
    chunk(session, "working")
    session:_emit("update", { sessionUpdate = "usage_update", used = 10, size = 100 })
    flush()
    press("<C-c>")
    h.is_true(cancelled, "a mid-turn usage_update must leave the turn cancellable")
  end)

  h.it("leaves a prompted turn to its response", function()
    local session, view = make_setup()
    local captured
    session.client.send_prompt = function(_, _sid, _prompt, cb)
      captured = cb
    end
    local states, undo = spy_state()
    view.on_submit("do a thing")
    chunk(session, "done")
    -- claude sends the result usage just BEFORE the prompt response.
    result_usage(session)
    flush()
    h.eq("generating", states[#states], "the in-flight prompt owns settling")
    captured({ stopReason = "end_turn" }, nil)
    flush()
    undo()
    h.eq("ready", states[#states])
  end)

  h.it("after Ctrl+C, the result re-arms the next unsolicited turn", function()
    local session = make_setup()
    local cancel_count = 0
    session.cancel = function()
      cancel_count = cancel_count + 1
    end
    chunk(session, "first autonomous turn")
    flush()
    press("<C-c>")
    h.eq(1, cancel_count)
    -- The cancelled cycle still ends at its result...
    result_usage(session)
    flush()
    -- ...so a later unsolicited turn arms cancel again instead of being absorbed.
    chunk(session, "second autonomous turn")
    flush()
    press("<C-c>")
    h.eq(2, cancel_count, "the next unsolicited turn must be cancellable")
  end)
end)

h.describe("acp integration: thinking phase", function()
  local function thought(session, text)
    session:_emit("update", { sessionUpdate = "agent_thought_chunk", content = { type = "text", text = text } })
  end
  local function chunk(session, text)
    session:_emit("update", { sessionUpdate = "agent_message_chunk", content = { type = "text", text = text } })
  end
  local function result_usage(session)
    session:_emit(
      "update",
      { sessionUpdate = "usage_update", used = 10, size = 100, cost = { amount = 0.27, currency = "USD" } }
    )
  end

  h.it("flips the winbar to thinking for a thought, back to generating for text", function()
    local session = make_setup()
    local states, undo = spy_state()
    thought(session, "weighing options")
    flush()
    h.eq("thinking", states[#states], "a streamed thought is the thinking sub-phase")
    chunk(session, "the answer")
    flush()
    h.eq("generating", states[#states], "text takes it back to generating")
    undo()
  end)

  h.it("settles to ready from thinking", function()
    local session = make_setup()
    local states, undo = spy_state()
    thought(session, "weighing options")
    result_usage(session)
    flush()
    h.eq("ready", states[#states], "a result usage ends a thinking phase too")
    undo()
  end)

  h.it("keeps replayed history out of the phase machine", function()
    local session = make_setup()
    local states, undo = spy_state()
    session:_emit(
      "update",
      { sessionUpdate = "agent_thought_chunk", replay = true, content = { type = "text", text = "old thought" } }
    )
    flush()
    h.eq(0, #states, "a replayed thought must not flip the winbar out of idle")
    undo()
  end)
end)

h.describe("acp integration: paint hold during a load", function()
  ---A session whose connect_and_load answers only when the test calls `answer(err)`.
  local function pending_load()
    local session = Session:new("test")
    local view = make_view()
    local integration = Acp.setup_integration(view, session)
    local answer
    session.connect_and_load = function(_self, _id, _opts, cb)
      answer = cb
    end
    session.disconnect = function() end
    return session, view, integration, function(err)
      answer(err)
    end
  end

  h.it("holds painting while the load is in flight and releases it when it succeeds", function()
    local session, view, integration, answer = pending_load()
    integration.connect_and_load("sess-load")
    h.eq(1, view.holds, "a load paints on an interval while its replay streams in")
    h.eq(1, view.follow_end_calls, "a load opens at the end of its history")
    session.session_id = "sess-load"
    answer(nil)
    h.eq(0, view.holds, "the hold ends with the load")
    flush()
  end)

  h.it("releases the hold when the load fails", function()
    local _, view, integration, answer = pending_load()
    integration.connect_and_load("sess-gone")
    answer("Resource not found")
    h.eq(0, view.holds)
    flush()
  end)

  h.it("disconnect drops the hold of a load that never answered", function()
    local _, view, integration = pending_load()
    integration.connect_and_load("sess-hung")
    integration.disconnect()
    h.eq(0, view.holds)
  end)

  h.it("a plain connect does not hold painting", function()
    local session = Session:new("test")
    local view = make_view()
    local integration = Acp.setup_integration(view, session)
    local seen
    session.connect = function(_self, _opts, cb)
      seen = view.holds
      cb(nil)
    end
    integration.connect()
    h.eq(0, seen)
    flush()
  end)
end)

h.describe("acp integration: slow-connect nudge", function()
  h.it("posts a nudge if the handshake is still pending after the threshold", function()
    local emeth = require("emeth")
    local prev = emeth.config.slow_connect_ms
    emeth.config.slow_connect_ms = 10 -- fire almost immediately

    local session = Session:new("test")
    local view = make_view()
    local integration = Acp.setup_integration(view, session)
    session.connect = function() end -- never completes → activity stays "connecting"

    integration.connect()
    vim.wait(200, function()
      local last = view.messages[#view.messages]
      return last and last:text():find("Taking longer", 1, true) ~= nil
    end)

    local last = view.messages[#view.messages]
    h.is_true(last and last:text():find("Taking longer", 1, true) ~= nil, "nudge should post")
    h.is_true(last:text():find("<C-c>", 1, true) ~= nil, "nudge should point at the abort")

    emeth.config.slow_connect_ms = prev
  end)

  h.it("does not nudge once the connect has completed", function()
    local emeth = require("emeth")
    local prev = emeth.config.slow_connect_ms
    emeth.config.slow_connect_ms = 10

    local session = Session:new("test")
    local view = make_view()
    local integration = Acp.setup_integration(view, session)
    -- Completes synchronously: done(nil) bumps epoch before the timer fires.
    -- Called as session:connect(opts, cb) → (self, opts, cb).
    session.connect = function(_self, _opts, cb)
      cb(nil)
    end
    session.session_id = "sess-1"

    integration.connect()
    vim.wait(100)

    for _, m in ipairs(view.messages) do
      h.is_true(m:text():find("Taking longer", 1, true) == nil, "no nudge after completion")
    end

    emeth.config.slow_connect_ms = prev
  end)

  h.it("is disabled when slow_connect_ms is 0", function()
    local emeth = require("emeth")
    local prev = emeth.config.slow_connect_ms
    emeth.config.slow_connect_ms = 0

    local session = Session:new("test")
    local view = make_view()
    local integration = Acp.setup_integration(view, session)
    session.connect = function() end

    integration.connect()
    vim.wait(100)

    for _, m in ipairs(view.messages) do
      h.is_true(m:text():find("Taking longer", 1, true) == nil, "no nudge when disabled")
    end

    emeth.config.slow_connect_ms = prev
  end)
end)

h.describe("acp integration: buffer reload focus", function()
  h.it("shows the edited file in the source window without stealing focus from emeth", function()
    local session = Session:new("test")
    session._state = "ready"
    session.session_id = "sess-1"
    local view = make_view()
    Acp.setup_integration(view, session)

    -- A real file the "agent" wrote, with enough lines to jump to.
    local tmp = vim.fn.tempname() .. ".txt"
    local lines = {}
    for i = 1, 20 do
      lines[i] = "line " .. i
    end
    vim.fn.writefile(lines, tmp)

    -- Two real windows: source (normal buffer) + emeth (named emeth://…).
    -- find_source_win picks the non-emeth one; the user sits in the emeth one.
    vim.cmd("only")
    local source_win = vim.api.nvim_get_current_win()
    vim.cmd("vsplit")
    local emeth_win = vim.api.nvim_get_current_win()
    local emeth_buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(emeth_buf, "emeth://test-chat")
    vim.api.nvim_win_set_buf(emeth_win, emeth_buf)
    h.is_true(source_win ~= emeth_win, "need two distinct windows")

    -- Agent writes the file while the user's cursor is in the emeth window.
    -- Resolve via uv.fs_realpath so /tmp symlink on macOS (/private/tmp) matches.
    local abs_tmp = vim.uv.fs_realpath(tmp) or vim.fn.fnamemodify(tmp, ":p")
    session:_emit("file_written", tmp, 12)

    -- Wait out the 1s reload debounce + the scheduled cursor positioning.
    -- Check both that the buffer shows the file AND cursor hit line 12.
    local ok = vim.wait(5000, function()
      if not vim.api.nvim_win_is_valid(source_win) then
        return false
      end
      local buf = vim.api.nvim_win_get_buf(source_win)
      local buf_name = vim.api.nvim_buf_get_name(buf)
      if buf_name ~= abs_tmp then
        return false
      end
      return vim.api.nvim_win_get_cursor(source_win)[1] == 12
    end, 20)

    h.is_true(ok, "source window should show the edited file at the changed line")
    h.eq(emeth_win, vim.api.nvim_get_current_win(), "focus must stay in the emeth window")

    -- Cleanup
    vim.cmd("only")
    pcall(vim.api.nvim_buf_delete, emeth_buf, { force = true })
    vim.fn.delete(tmp)
  end)

  h.it("stops following once the user opens a different file in the source window", function()
    local session = Session:new("test")
    session._state = "ready"
    session.session_id = "sess-1"
    local view = make_view()
    Acp.setup_integration(view, session)

    local function mkfile()
      local p = vim.fn.tempname() .. ".txt"
      local lines = {}
      for i = 1, 20 do
        lines[i] = "line " .. i
      end
      vim.fn.writefile(lines, p)
      return p, (vim.uv.fs_realpath(p) or vim.fn.fnamemodify(p, ":p"))
    end
    local file_a, abs_a = mkfile()
    local file_b, abs_b = mkfile()

    vim.cmd("only")
    local source_win = vim.api.nvim_get_current_win()
    vim.cmd("vsplit")
    local emeth_win = vim.api.nvim_get_current_win()
    local emeth_buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(emeth_buf, "emeth://test-chat")
    vim.api.nvim_win_set_buf(emeth_win, emeth_buf)

    -- 1. Agent writes A; the source window follows it (establishes tracking).
    session:_emit("file_written", file_a, 3)
    local followed = vim.wait(5000, function()
      return vim.api.nvim_win_is_valid(source_win)
        and vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(source_win)) == abs_a
    end, 20)
    h.is_true(followed, "source window should first follow file A")

    -- 2. User takes the wheel: opens B in the source window.
    vim.api.nvim_win_call(source_win, function()
      vim.cmd("edit " .. vim.fn.fnameescape(file_b))
    end)
    h.eq(abs_b, vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(source_win)))

    -- 3. Agent writes A again. The pane must NOT be yanked back to A. Poll for
    -- the bad outcome; expect the wait to time out with the pane still on B.
    session:_emit("file_written", file_a, 7)
    local yanked = vim.wait(3000, function()
      return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(source_win)) == abs_a
    end, 20)
    h.is_true(not yanked, "source window must not be yanked away from the file the user opened")
    h.eq(abs_b, vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(source_win)))

    -- Cleanup
    vim.cmd("only")
    pcall(vim.api.nvim_buf_delete, emeth_buf, { force = true })
    vim.fn.delete(file_a)
    vim.fn.delete(file_b)
  end)

  h.it("reloads a subagent's write in place but does not steer the source window", function()
    local session = Session:new("test")
    session._state = "ready"
    session.session_id = "sess-1"
    local view = make_view()
    Acp.setup_integration(view, session)

    -- A file the user is viewing, and a file the subagent will rewrite.
    local function mkfile(tag)
      local p = vim.fn.tempname() .. ".txt"
      vim.fn.writefile({ tag .. " v1" }, p)
      return p, (vim.uv.fs_realpath(p) or vim.fn.fnamemodify(p, ":p"))
    end
    local viewing, abs_viewing = mkfile("viewing")
    local edited, abs_edited = mkfile("edited")

    vim.cmd("only")
    vim.cmd("edit " .. vim.fn.fnameescape(viewing))
    local source_win = vim.api.nvim_get_current_win()
    vim.cmd("vsplit")
    local emeth_win = vim.api.nvim_get_current_win()
    local emeth_buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_name(emeth_buf, "emeth://test-chat")
    vim.api.nvim_win_set_buf(emeth_win, emeth_buf)
    -- Open the to-be-edited file in a hidden buffer, so there is something to
    -- reload in place.
    local edited_buf = vim.fn.bufadd(abs_edited)
    vim.fn.bufload(edited_buf)

    -- A subagent (its own child session) rewrites `edited` on disk.
    session:_emit(
      "update",
      { sessionUpdate = "subagent_update", sessionId = "child-1", state = { state = "running" } },
      "sess-1"
    )
    vim.fn.writefile({ "edited v2 by subagent" }, edited)
    local diff = { { type = "diff", path = edited } }
    session:_emit(
      "update",
      { sessionUpdate = "tool_call", toolCallId = "w1", status = "pending", content = diff },
      "child-1"
    )
    session:_emit(
      "update",
      { sessionUpdate = "tool_call_update", toolCallId = "w1", status = "completed", content = diff },
      "child-1"
    )

    -- Reload in place: the hidden buffer picks up the new on-disk content.
    local reloaded = vim.wait(5000, function()
      return vim.api.nvim_buf_get_lines(edited_buf, 0, 1, false)[1] == "edited v2 by subagent"
    end, 20)
    h.is_true(reloaded, "a subagent's write reloads an already-open buffer")
    -- No follow: the source window stays on what the user was viewing.
    h.eq(
      abs_viewing,
      vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(source_win)),
      "the subagent must not steer the source window"
    )

    vim.cmd("only")
    pcall(vim.api.nvim_buf_delete, emeth_buf, { force = true })
    pcall(vim.api.nvim_buf_delete, edited_buf, { force = true })
    vim.fn.delete(viewing)
    vim.fn.delete(edited)
  end)
end)

h.describe("acp integration: session config options (/model etc.)", function()
  local Commands = require("emeth.commands")

  -- Stub vim.ui.select to auto-pick by predicate; returns what was offered.
  local _orig_select = vim.ui.select
  local function with_select(pick, body)
    local offered
    vim.ui.select = function(items, _opts, on_choice)
      offered = items
      on_choice(pick(items))
    end
    local ok, err = pcall(body, function()
      return offered
    end)
    vim.ui.select = _orig_select
    if not ok then
      error(err)
    end
  end

  local MODEL_OPT = {
    id = "model",
    type = "select",
    name = "Model",
    description = "AI model to use",
    currentValue = "opus",
    options = {
      { value = "opus", name = "Opus", description = "big" },
      { value = "sonnet", name = "Sonnet", description = "fast" },
    },
  }

  h.it("registers a /model command from a config_option_update snapshot", function()
    Commands.clear_config()
    local session = make_setup()
    session:_emit("update", { sessionUpdate = "config_option_update", configOptions = { MODEL_OPT } })
    flush()
    local cmd = Commands.get("model")
    h.is_true(cmd ~= nil, "/model should be registered")
    h.eq("config", cmd.source)
    h.is_true(cmd.has_picker == true)
    Commands.clear_config()
  end)

  h.it("picking a different model sets it and reconciles the response snapshot", function()
    Commands.clear_config()
    local session, view = make_setup()
    local sent
    -- Mimic the wrapper: return the updated configOptions in the response
    -- (it does NOT push config_option_update for a user-initiated switch).
    session.set_config_option = function(_, config_id, value, cb)
      sent = { config_id = config_id, value = value }
      cb({
        configOptions = {
          {
            id = "model",
            type = "select",
            currentValue = value,
            options = MODEL_OPT.options,
          },
        },
      }, nil)
    end
    session:_emit("update", { sessionUpdate = "config_option_update", configOptions = { MODEL_OPT } })
    flush()

    with_select(function(items)
      for _, it in ipairs(items) do
        if it.value == "sonnet" then
          return it
        end
      end
    end, function()
      Commands.get("model").execute("", { view = view, integration = view.integration })
    end)
    flush()

    h.eq("model", sent.config_id)
    h.eq("sonnet", sent.value)
    -- The response snapshot must land in session state so the prompt's
    -- `model:` detail and the winbar badge reflect the switch.
    h.eq("sonnet", session.extensions.config_options.model.currentValue)
    h.eq("sonnet", session.extensions.model_id)
    Commands.clear_config()
  end)

  h.it("selecting the current value is a no-op (no request)", function()
    Commands.clear_config()
    local session, view = make_setup()
    local called = false
    session.set_config_option = function()
      called = true
    end
    session:_emit("update", { sessionUpdate = "config_option_update", configOptions = { MODEL_OPT } })
    flush()

    with_select(function(items)
      for _, it in ipairs(items) do
        if it.value == "opus" then -- currentValue
          return it
        end
      end
    end, function()
      Commands.get("model").execute("", { view = view, integration = view.integration })
    end)

    h.is_true(not called, "re-selecting the current model must not send a request")
    Commands.clear_config()
  end)

  h.it("a forwarded ACP /model does not override the config-sourced one", function()
    Commands.clear_config()
    local session = make_setup()
    session:_emit("update", { sessionUpdate = "config_option_update", configOptions = { MODEL_OPT } })
    flush()
    -- Agent later forwards its own /model slash command.
    session:_emit("update", {
      sessionUpdate = "available_commands_update",
      availableCommands = { { name = "/model", description = "server model" } },
    })
    local cmd = Commands.get("model")
    h.eq("config", cmd.source, "config command stays authoritative for /model")
    h.is_true(cmd.has_picker == true)
    Commands.clear_config()
    Commands.clear_acp()
  end)

  h.it("renders provider · model in the winbar left segment and updates on switch", function()
    Commands.clear_config()
    -- Capture set_left for this test only, then restore the stub.
    local left
    local stub = Winbar.set_left
    Winbar.set_left = function(_, plain)
      left = plain
    end

    local session, view = make_setup()
    session.extensions = { model_id = "opus" }
    session.set_config_option = function(_, _config_id, value, cb)
      cb(
        { configOptions = { { id = "model", type = "select", currentValue = value, options = MODEL_OPT.options } } },
        nil
      )
    end
    -- Seed the picker options + render the initial left segment.
    session:_emit("update", { sessionUpdate = "config_option_update", configOptions = { MODEL_OPT } })
    flush()
    h.is_true(left ~= nil and left:find("test", 1, true) ~= nil, "left shows provider")
    h.is_true(left:find("opus", 1, true) ~= nil, "left shows initial model")

    with_select(function(items)
      for _, it in ipairs(items) do
        if it.value == "sonnet" then
          return it
        end
      end
    end, function()
      Commands.get("model").execute("", { view = view, integration = view.integration })
    end)
    flush()
    h.is_true(left:find("sonnet", 1, true) ~= nil, "left updates to switched model")

    Winbar.set_left = stub
    Commands.clear_config()
  end)

  h.it("shortens an over-long model id generically (last dotted segment)", function()
    Commands.clear_config()
    local left
    local stub = Winbar.set_left
    Winbar.set_left = function(_, plain)
      left = plain
    end

    -- The `test` provider has no format_model hook, so this exercises the
    -- generic core fallback directly on a Bedrock-style id.
    local LONG = "global.anthropic.claude-opus-4-8[1m]"
    local session = make_setup()
    session.extensions = { model_id = LONG }
    session:_emit("update", {
      sessionUpdate = "config_option_update",
      configOptions = { { id = "model", type = "select", currentValue = LONG, options = {} } },
    })
    flush()

    h.is_true(left:find("test", 1, true) ~= nil, "left still shows provider")
    -- Collapsed to the last dot-separated segment, dotted prefix dropped.
    h.is_true(left:find("claude-opus-4-8[1m]", 1, true) ~= nil, "shows last dotted segment")
    h.is_true(left:find("global.anthropic", 1, true) == nil, "drops the dotted prefix")

    Winbar.set_left = stub
    Commands.clear_config()
  end)

  local EFFORT_OPT = {
    id = "effort",
    type = "select",
    name = "Effort",
    currentValue = "high",
    options = { { value = "high", name = "High" }, { value = "low", name = "Low" } },
  }

  h.it("a snapshot that drops an option unregisters its command", function()
    Commands.clear_config()
    local session = make_setup()
    session:_emit("update", { sessionUpdate = "config_option_update", configOptions = { MODEL_OPT, EFFORT_OPT } })
    flush()
    h.is_true(Commands.get("effort") ~= nil, "/effort registered while offered")
    session:_emit("update", { sessionUpdate = "config_option_update", configOptions = { MODEL_OPT } })
    flush()
    h.is_nil(Commands.get("effort"), "/effort must go once the agent stops offering it")
    h.is_true(Commands.get("model") ~= nil)
    Commands.clear_config()
  end)

  h.it("ignores a subagent's one-entry model report (child session or parentToolUseId)", function()
    Commands.clear_config()
    local session = make_setup()
    session:_emit("update", { sessionUpdate = "config_option_update", configOptions = { MODEL_OPT, EFFORT_OPT } })
    flush()
    local child_model = { id = "model", type = "select", currentValue = "haiku", options = {} }
    -- On the child's own (not yet announced) session...
    session:_emit(
      "update",
      { sessionUpdate = "config_option_update", configOptions = { child_model } },
      "a1b2c3d4e5f6a7b8c"
    )
    -- ...and addressed to the root, tagged with the child's launching call.
    session:_emit("update", {
      sessionUpdate = "config_option_update",
      configOptions = { child_model },
      _meta = { claudeCode = { parentToolUseId = "toolu_1" } },
    }, session.session_id)
    flush()
    h.eq("opus", session.extensions.config_options.model.currentValue, "root model untouched")
    h.is_true(Commands.get("effort") ~= nil, "root options not replaced by the child's single entry")
    Commands.clear_config()
  end)

  h.it("disconnect clears config commands", function()
    Commands.clear_config()
    local session, _, integration = make_setup()
    session:_emit("update", { sessionUpdate = "config_option_update", configOptions = { MODEL_OPT } })
    flush()
    h.is_true(Commands.get("model") ~= nil)
    integration.disconnect()
    h.is_nil(Commands.get("model"))
  end)
end)

h.describe("acp integration: steering", function()
  --- A session whose provider registered a steering strategy, with the hook
  --- captured. Provider-agnostic: the test drives the outcome through `cb`, so
  --- it exercises both claude (injected/promptRequired) and kiro (queued).
  local function steer_setup(supported)
    local session, view, integration = make_setup()
    local calls = {} ---@type { prompt: table[], text: string, cb: fun(outcome: string|nil, err: table|nil, info: table|nil) }[]
    if supported then
      integration.set_steering({
        supported = true,
        steer = function(prompt, text, cb)
          calls[#calls + 1] = { prompt = prompt, text = text, cb = cb }
        end,
      })
    end
    local prompts = {} ---@type table[][]
    session.client.send_prompt = function(_, _sid, prompt, _cb)
      prompts[#prompts + 1] = prompt
    end
    return session, view, integration, calls, prompts
  end

  h.it("steers instead of refusing when a turn is running", function()
    local _, view, _, calls, prompts = steer_setup(true)
    view.on_submit("first")
    h.eq(1, #prompts, "the first submit starts a normal turn")
    view.on_submit("actually use tabs")
    h.eq(1, #calls, "the second submit steers")
    h.eq("actually use tabs", calls[1].prompt[1].text)
    h.eq(1, #prompts, "and does not start a second turn")
  end)

  h.it("renders the steered message as a user turn", function()
    local _, view = steer_setup(true)
    view.on_submit("first")
    view.on_submit("and also this")
    local last = view.messages[#view.messages]
    h.eq("user", last.role)
    h.eq("and also this", last:text())
  end)

  -- The in-flight session/prompt callback still owns settling the activity
  -- state. Bumping the epoch (as begin() does) would invalidate it and strand
  -- the winbar in "generating" forever.
  h.it("leaves the running turn owning completion, so it still settles", function()
    -- Record winbar states for this test only; the module-level stub swallows them.
    local states = {}
    local prev = Winbar.set_state
    Winbar.set_state = function(s)
      states[#states + 1] = s
    end

    local session, view, _, calls = steer_setup(true)
    local captured
    session.client.send_prompt = function(_, _sid, _prompt, cb)
      captured = cb
    end
    view.on_submit("first")
    h.eq("generating", states[#states])

    local n = #states
    view.on_submit("steered")
    h.eq(1, #calls)
    h.eq(n, #states, "steering must not re-enter a generating phase")

    -- The original turn finishing must still return the UI to ready. If the
    -- steer had bumped the epoch, this callback would be ignored as stale.
    captured(nil, nil)
    vim.wait(20)
    h.eq("ready", states[#states], "the original turn must still settle the UI")

    Winbar.set_state = prev
  end)

  h.it("falls back to a normal prompt when the turn already ended", function()
    local _, view, _, calls, prompts = steer_setup(true)
    view.on_submit("first")
    view.on_submit("steered")
    h.eq(1, #calls)
    -- The agent found no running turn and left the content alone.
    calls[1].cb("promptRequired", nil)
    vim.wait(20)
    h.eq(2, #prompts, "the steered content must be sent as its own turn")
    h.eq("steered", prompts[2][1].text)
  end)

  h.it("does not re-send when the steer was injected", function()
    local _, view, _, calls, prompts = steer_setup(true)
    view.on_submit("first")
    view.on_submit("steered")
    calls[1].cb("injected", nil)
    vim.wait(20)
    h.eq(1, #prompts, "injected content is already in the running turn")
  end)

  h.it("reports a steer error in the transcript", function()
    local _, view, _, calls = steer_setup(true)
    view.on_submit("first")
    view.on_submit("steered")
    calls[1].cb(nil, { code = -32000, message = "session ended" })
    vim.wait(20)
    local last = view.messages[#view.messages]
    h.is_true(last:text():find("session ended", 1, true) ~= nil)
  end)

  h.it("still refuses mid-turn input when the agent has no steering support", function()
    local _, view, _, calls, prompts = steer_setup(false)
    view.on_submit("first")
    local before = #view.messages
    view.on_submit("second")
    h.eq(0, #calls, "must not steer an agent that never advertised it")
    h.eq(1, #prompts)
    h.eq(before, #view.messages, "the refused submit adds no user message")
  end)

  h.it("sends a normal prompt when idle even though steering is supported", function()
    local _, view, _, calls, prompts = steer_setup(true)
    view.on_submit("only")
    h.eq(0, #calls)
    h.eq(1, #prompts)
  end)

  -- Regression: the steered prompt is appended to the tail, but the turn was
  -- already streaming into an assistant block ABOVE it. If that block stays
  -- open, everything the agent says in reply lands before the prompt and the
  -- transcript tail looks like an unanswered steer.
  h.it("streams the reply to a steer below the steered prompt", function()
    local session, view = steer_setup(true)
    local chunk = function(text)
      session:_emit(
        "update",
        { sessionUpdate = "agent_message_chunk", content = { type = "text", text = text } },
        session.session_id
      )
    end
    view.on_submit("first")
    chunk("thinking about spaces")
    view.on_submit("actually use tabs")
    chunk("switching to tabs")

    local roles, texts = {}, {}
    for _, m in ipairs(view.messages) do
      roles[#roles + 1] = m.role
      texts[#texts + 1] = m:text()
    end
    h.eq({ "user", "assistant", "user", "assistant" }, roles)
    h.eq({ "first", "thinking about spaces", "actually use tabs", "switching to tabs" }, texts)
  end)

  -- Thoughts anchor separately from text, and would reorder the same way.
  h.it("starts a fresh thought block after a steer", function()
    local session, view = steer_setup(true)
    local thought = function(text)
      session:_emit(
        "update",
        { sessionUpdate = "agent_thought_chunk", content = { type = "text", text = text } },
        session.session_id
      )
    end
    view.on_submit("first")
    thought("weighing options")
    view.on_submit("actually use tabs")
    thought("re-weighing")
    h.eq(4, #view.messages)
    h.eq("re-weighing", view.messages[4].content[1].thinking)
  end)

  -- A tool call in flight when the steer lands must still resolve to its own
  -- row: clearing the whole stream would orphan it and duplicate the card.
  h.it("keeps in-flight tool calls mapped across a steer", function()
    local session, view = steer_setup(true)
    view.on_submit("first")
    session:_emit("update", {
      sessionUpdate = "tool_call",
      toolCallId = "t1",
      title = "Read file.lua",
      kind = "read",
      status = "pending",
    }, session.session_id)
    view.on_submit("actually use tabs")
    session:_emit(
      "update",
      { sessionUpdate = "tool_call_update", toolCallId = "t1", status = "completed" },
      session.session_id
    )
    flush()

    local tool
    for _, m in ipairs(view.messages) do
      if m.content[1].type == "tool_use" then
        h.is_nil(tool, "the update must not create a second tool row")
        tool = m
      end
    end
    h.eq("completed", tool.content[1].status)
  end)

  h.it("marks the message as steered once the agent confirms the injection", function()
    local _, view, _, calls = steer_setup(true)
    view.on_submit("first")
    view.on_submit("steered")
    local msg = view.messages[#view.messages]
    h.is_nil(msg.metadata.steer_state, "not claimed before the outcome is known")
    calls[1].cb("injected", nil)
    vim.wait(20)
    h.eq("steered", msg.metadata.steer_state)
  end)

  -- kiro always queues: the message is marked "queued" and keeps its message id
  -- so the provider's lifecycle updates can later flip it to steered.
  h.it("marks a queued steer and records its message id", function()
    local _, view, _, calls = steer_setup(true)
    view.on_submit("first")
    view.on_submit("steered")
    local msg = view.messages[#view.messages]
    calls[1].cb("queued", nil, { message_id = "steer-7" })
    vim.wait(20)
    h.eq("queued", msg.metadata.steer_state)
    h.eq("steer-7", msg.metadata.steer_message_id)
  end)

  -- Extensions move a queued marker by the id the outcome carried (kiro's lifecycle
  -- events, a remote provider's queue delivery).
  h.it("set_steer_state moves a queued marker by message id; only_if_queued leaves a moved-on one", function()
    local _, view, integration, calls = steer_setup(true)
    view.on_submit("first")
    view.on_submit("steered")
    local msg = view.messages[#view.messages]
    calls[1].cb("queued", nil, { message_id = "steer-8" })
    vim.wait(20)
    h.eq(false, integration.set_steer_state("nope", "steered"), "an unknown id is reported")
    h.eq(true, integration.set_steer_state("steer-8", "steered"))
    h.eq("steered", msg.metadata.steer_state)
    integration.set_steer_state("steer-8", "not_delivered", { only_if_queued = true })
    h.eq("steered", msg.metadata.steer_state, "an injected message is not downgraded")
  end)

  -- The marker must not lie: promptRequired means the turn had already ended and
  -- the content went out as an ordinary prompt.
  h.it("does not mark it when the steer became a normal prompt", function()
    local _, view, _, calls = steer_setup(true)
    view.on_submit("first")
    view.on_submit("steered")
    local msg = view.messages[#view.messages]
    calls[1].cb("promptRequired", nil)
    vim.wait(20)
    h.is_nil(msg.metadata.steer_state)
  end)

  h.it("does not mark it when the steer failed", function()
    local _, view, _, calls = steer_setup(true)
    view.on_submit("first")
    view.on_submit("steered")
    local msg = view.messages[#view.messages]
    calls[1].cb(nil, { code = -32000, message = "session ended" })
    vim.wait(20)
    h.is_nil(msg.metadata.steer_state)
  end)

  h.it("leaves an ordinary prompt unmarked", function()
    local _, view = steer_setup(true)
    view.on_submit("only")
    h.is_nil(view.messages[#view.messages].metadata.steer_state)
  end)
end)

h.describe("acp integration: close and fork", function()
  h.it("closes the previous session when /new replaces it", function()
    local session, _, integration = make_setup()
    local closed = {}
    session.close = function(_, sid)
      closed[#closed + 1] = sid
    end
    session.new_session = function(_, _opts, cb)
      session.session_id, session._state = "new-sess", "ready"
      cb(nil)
    end
    integration.new_session()
    flush()
    h.eq({ "sess-1" }, closed, "the old session is released over the reused client")
  end)

  h.it("closes the previous session when loading a different one", function()
    local session, _, integration = make_setup()
    local closed = {}
    session.close = function(_, sid)
      closed[#closed + 1] = sid
    end
    session.load = function(_, sid, _opts, cb)
      session.session_id, session._state = sid, "ready"
      cb(nil)
    end
    integration.load_session("other-sess")
    flush()
    h.eq({ "sess-1" }, closed)
  end)

  h.it("fork adopts the new session without clearing the shared transcript", function()
    local session, view, integration = make_setup()
    local Message = require("emeth.message")
    view:add_message(Message:new("user", "hello"))
    session.fork = function(_, _opts, cb)
      session.session_id, session._state = "fork-sess", "ready"
      cb(nil)
    end
    integration.fork()
    flush()
    h.eq("fork-sess", session.session_id)
    local kept = false
    for _, m in ipairs(view.messages) do
      if m:text() == "hello" then
        kept = true
      end
    end
    h.is_true(kept, "a whole-session fork shares history, so the transcript stays")
  end)

  h.it("records the fork with its parent for lineage", function()
    local session, _, integration = make_setup()
    session.fork = function(_, _opts, cb)
      session.session_id, session._state = "fork-sess", "ready"
      cb(nil)
    end
    integration.fork()
    flush()
    local entry = require("emeth.sessions").get("fork-sess")
    h.eq("sess-1", entry and entry.forked_from, "the fork points at the session it branched from")
  end)

  h.it("rewind forks at a message id, reloads the fork, and records lineage", function()
    local session, _, integration = make_setup()
    local fork_meta
    session.fork = function(_, opts, cb)
      fork_meta = opts and opts.meta
      session.session_id, session._state = "rewind-fork", "ready"
      cb(nil)
    end
    local loaded
    session.load = function(_, sid, _opts, cb)
      loaded = sid
      cb(nil)
    end
    integration.rewind({ kiro = { messageId = "m3" } })
    flush()
    vim.wait(10)
    h.eq("m3", fork_meta and fork_meta.kiro and fork_meta.kiro.messageId, "forks at the target message id")
    h.eq("rewind-fork", loaded, "reloads the fork to rebuild the truncated transcript")
    local entry = require("emeth.sessions").get("rewind-fork")
    h.eq("sess-1", entry and entry.forked_from, "rewind records the branch's parent")
  end)
end)

h.describe("acp integration: session id at every boundary", function()
  -- /new and load used to replace the session id while saying nothing about it,
  -- leaving no way to tell which session the transcript in front of you was.
  local function texts(view)
    local out = {}
    for _, m in ipairs(view.messages) do
      out[#out + 1] = m:text()
    end
    return table.concat(out, "\n")
  end

  h.it("names the session when a new one is started", function()
    local session, view = make_setup()
    session.client.create_session = function(_, _cwd, _mcp, _opts, cb)
      cb("sess-new", nil, {})
    end
    view.integration.new_session()
    vim.wait(50)
    h.is_true(texts(view):find("New session started", 1, true) ~= nil)
    h.is_true(texts(view):find("sess-new", 1, true) ~= nil, "the new id must be recorded")
  end)
end)

-- Every lifecycle path builds its request options from the same `lifecycle_opts` (the provider's
-- session meta, e.g. claude-code's extra_args), so a path that forgets to forward them silently resumes
-- without it. `load_session` did exactly that: `session:load` takes `(id, opts, cb)`, and it was calling
-- `(id, cb)`.
h.describe("acp integration: lifecycle options reach every load path", function()
  ---Capture the opts a load path forwards to the session, with a provider extension whose session meta
  ---names the lifecycle kind.
  ---@return table|nil opts, boolean called
  local function capture_load(fn)
    local mod = "emeth.integrations.test"
    local prev = package.loaded[mod]
    package.loaded[mod] = {
      build_session_meta = function(_, kind)
        return { probe = kind }
      end,
    }
    local ok, session, _, integration = pcall(make_setup)
    package.loaded[mod] = prev
    assert(ok, session)
    local seen, called = nil, false
    session.load = function(_, _session_id, opts, cb)
      called = true
      -- Mirror Session:load's own arg normalisation, so a path passing (id, cb)
      -- is recorded as forwarding no opts rather than erroring here.
      if type(opts) == "function" then
        opts, cb = nil, opts
      end
      seen = opts
      if cb then
        cb(nil)
      end
    end
    session.connect_and_load = session.load
    fn(integration)
    flush()
    return seen, called
  end

  h.it("forwards the session meta when resuming by id", function()
    local opts, called = capture_load(function(integration)
      integration.load_session("sess-resume")
    end)
    h.is_true(called, "session:load was never reached")
    h.is_true(opts ~= nil, "resume dropped its lifecycle options entirely")
    h.eq({ probe = "load" }, opts.meta)
  end)

  h.it("forwards the session meta when connecting and loading", function()
    local opts, called = capture_load(function(integration)
      integration.connect_and_load("sess-resume")
    end)
    h.is_true(called)
    h.is_true(opts ~= nil, "connect_and_load dropped its lifecycle options")
    h.eq({ probe = "load" }, opts.meta)
  end)
end)

-- Loading used nvim's cwd unconditionally: resuming a session whose real home is
-- elsewhere asked the agent to look in the wrong directory (and for remote-keyed
-- sessions there is no local directory to be right about). The index knows the
-- entry's cwd; both load paths must hand it over.
h.describe("acp integration: load happens in the indexed entry cwd", function()
  local Sessions = require("emeth.sessions")

  ---Point the index at a temp dir and hand back a cleanup (same pattern as the
  ---first-prompt recording block).
  local function with_index(fn)
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local orig = vim.fn.stdpath
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.fn.stdpath = function(what)
      return what == "state" and dir or orig(what)
    end
    local ok, err = pcall(fn)
    vim.fn.stdpath = orig
    vim.fn.delete(dir, "rf")
    if not ok then
      error(err)
    end
  end

  ---A ready session whose load/connect_and_load only record the opts they got.
  ---@return table integration, fun(): table|nil opts
  local function capture_setup()
    local session, _, integration = make_setup()
    local seen
    session.load = function(_, _id, opts, cb)
      seen = opts
      if cb then
        cb(nil)
      end
    end
    session.connect_and_load = session.load
    return integration, function()
      return seen
    end
  end

  h.it("resumes an indexed session in its recorded directory", function()
    with_index(function()
      Sessions.save({ session_id = "sess-remote", provider = "test", cwd = "/indexed/project" })
      local integration, seen = capture_setup()
      integration.load_session("sess-remote")
      flush()
      h.is_true(seen() ~= nil, "session:load was never reached")
      h.eq("/indexed/project", seen().cwd, "the load must carry the entry's cwd")
    end)
  end)

  h.it("connect-and-load uses the recorded directory too", function()
    with_index(function()
      Sessions.save({ session_id = "sess-remote", provider = "test", cwd = "/indexed/project" })
      local integration, seen = capture_setup()
      integration.connect_and_load("sess-remote")
      flush()
      h.is_true(seen() ~= nil, "connect_and_load was never reached")
      h.eq("/indexed/project", seen().cwd)
    end)
  end)

  h.it("keeps meta alongside the indexed cwd", function()
    with_index(function()
      Sessions.save({ session_id = "sess-remote", provider = "test", cwd = "/indexed/project" })
      -- The extension module is required at setup_integration time, so the stub
      -- has to be in place before make_setup runs (same shape as capture_load).
      local mod = "emeth.integrations.test"
      local prev = package.loaded[mod]
      package.loaded[mod] = {
        build_session_meta = function(_, kind)
          return { probe = kind }
        end,
      }
      local integration, seen = capture_setup()
      package.loaded[mod] = prev
      integration.load_session("sess-remote")
      flush()
      h.eq({ meta = { probe = "load" }, cwd = "/indexed/project" }, seen(), "the cwd must not displace the meta")
    end)
  end)

  h.it("leaves opts untouched for an unindexed session (nvim's cwd applies)", function()
    with_index(function()
      local integration, seen = capture_setup()
      integration.load_session("sess-unknown")
      flush()
      h.is_nil(seen(), "no entry means no cwd override — Session:load falls back")
    end)
  end)
end)

-- Connecting is what `:Emeth` does on open, so recording a session there entered
-- one for every sidebar opened and closed in silence -- 45 of 352 entries in a
-- real index, with no conversation to resume into. A session earns its entry by
-- being prompted.
h.describe("acp integration: a session is recorded on first prompt", function()
  local Sessions = require("emeth.sessions")

  ---Point the index at a temp dir and hand back a reader plus a cleanup.
  local function with_index(fn)
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    local orig = vim.fn.stdpath
    ---@diagnostic disable-next-line: duplicate-set-field
    vim.fn.stdpath = function(what)
      return what == "state" and dir or orig(what)
    end
    local ok, err = pcall(fn)
    vim.fn.stdpath = orig
    vim.fn.delete(dir, "rf")
    if not ok then
      error(err)
    end
  end

  ---A ready session whose prompts go nowhere, so on_submit is the only actor.
  local function prompt_setup()
    local session, view, integration = make_setup()
    session.client = session.client or {}
    session.client.send_prompt = function() end
    session.send_prompt = function() end
    return session, view, integration
  end

  h.it("records nothing merely by connecting", function()
    with_index(function()
      local session = Session:new("test")
      local view = make_view()
      session.connect = function(_, _opts, cb)
        session._state = "ready"
        session.session_id = "sess-connect"
        if cb then
          cb(nil)
        end
      end
      local integration = Acp.setup_integration(view, session)
      integration.connect()
      flush()
      h.is_nil(Sessions.get("sess-connect"), "connecting must not enter a session")
    end)
  end)

  h.it("records the session once a prompt is sent", function()
    with_index(function()
      local _, view = prompt_setup()
      view.on_submit("look at the parser")
      flush()
      local entry = Sessions.get("sess-1")
      h.is_true(entry ~= nil, "the first prompt must enter the session")
      h.eq("test", entry.provider)
      h.eq(vim.fn.getcwd(), entry.cwd)
    end)
  end)

  h.it("titles it from the first prompt until the agent names it", function()
    with_index(function()
      local _, view = prompt_setup()
      view.on_submit("look at the parser")
      flush()
      h.eq("look at the parser", Sessions.get("sess-1").title)
    end)
  end)

  h.it("lets the agent's own title win over the prompt fallback", function()
    with_index(function()
      local session, view = prompt_setup()
      view.on_submit("look at the parser")
      flush()
      session:_emit("update", {
        sessionUpdate = "session_info_update",
        title = "Parser investigation",
      })
      flush()
      h.eq("Parser investigation", Sessions.get("sess-1").title)
    end)
  end)

  h.it("does not re-title on later prompts", function()
    with_index(function()
      local _, view = prompt_setup()
      view.on_submit("first thing")
      flush()
      view.on_submit("second thing")
      flush()
      h.eq("first thing", Sessions.get("sess-1").title)
    end)
  end)
end)

-- Resuming used to prune a bad entry inside the picker's own load helper. That
-- helper is gone, so the prune now rides on the callback `load_session` and
-- `connect_and_load` hand back -- which only works if they actually forward the
-- error to it.
h.describe("acp integration: a failed load reports its error to the caller", function()
  h.it("passes the error to load_session's callback", function()
    local session, _, integration = make_setup()
    session.load = function(_, _id, _opts, cb)
      cb({ code = -32602, message = "session not found" })
    end
    local seen = "not called"
    integration.load_session("gone", function(err)
      seen = err
    end)
    flush()
    h.is_true(type(seen) == "table", "callback got: " .. vim.inspect(seen))
    h.eq("session not found", seen.message)
  end)

  h.it("passes the error to connect_and_load's callback", function()
    local session, _, integration = make_setup()
    session.connect_and_load = function(_, _id, _opts, cb)
      cb({ code = -32602, message = "session not found" })
    end
    local seen = "not called"
    integration.connect_and_load("gone", function(err)
      seen = err
    end)
    flush()
    h.is_true(type(seen) == "table", "callback got: " .. vim.inspect(seen))
  end)

  h.it("forwards which stage of connect_and_load failed", function()
    local session, _, integration = make_setup()
    session.connect_and_load = function(_, _id, _opts, cb)
      cb({ code = -32603, message = "Failed to start the ACP agent" }, "connect")
    end
    local stage
    integration.connect_and_load("ok-id", function(_, s)
      stage = s
    end)
    flush()
    h.eq("connect", stage, "callers rely on this to keep a session whose agent merely failed to start")
  end)

  h.it("does not report an error on a successful load", function()
    local session, _, integration = make_setup()
    session.load = function(_, _id, _opts, cb)
      cb(nil)
    end
    local seen = "not called"
    integration.load_session("fine", function(err)
      seen = err
    end)
    flush()
    h.is_nil(seen, "a good load must not look like a failure")
  end)
end)

-- Hiding the sidebar mid-turn left the winbar reading "ready" for the rest of the
-- turn: it caches lifecycle state at module level, is only written on transitions,
-- and `activity` never changed again. A window opened mid-turn must be re-told.
h.describe("acp integration: resync_winbar", function()
  ---Record what the integration pushes to the winbar.
  h.it("re-pushes generating while a turn is running", function()
    local session, view, integration = make_setup()
    session.client = session.client or {}
    session.send_prompt = function() end
    view.on_submit("do a thing")
    flush()
    local calls, undo = spy_state()
    integration.resync_winbar()
    undo()
    h.eq({ "generating" }, calls, "a live turn must be re-asserted onto a new window")
  end)

  h.it("re-pushes ready when nothing is running", function()
    local _, _, integration = make_setup()
    local calls, undo = spy_state()
    integration.resync_winbar()
    undo()
    h.eq({ "ready" }, calls)
  end)

  h.it("restores the provider name too, which detach also cleared", function()
    local _, _, integration = make_setup()
    local seen
    local orig = Winbar.set_left
    Winbar.set_left = function(_, plain)
      seen = plain
    end
    integration.resync_winbar()
    Winbar.set_left = orig
    h.eq("test", seen)
  end)
end)

-- Remote session list sync: after a successful connect/resume, the agent's
-- own `session/list` is ingested into the local index (filling in sessions
-- emeth never used and refreshing titles and cwds). Enrichment only: a
-- failure here must never make a good session unusable.
h.describe("acp integration: remote session list sync", function()
  local Sessions = require("emeth.sessions")

  ---Run a successful connect through the lifecycle; the hook fires in a
  ---scheduled callback, so flush before asserting.
  local function connect_ok(session, integration)
    session.connect = function(_, _opts, cb)
      cb(nil)
    end
    integration.connect()
    flush()
  end

  ---@param v table
  ---@return string
  local function transcript(v)
    local out = {}
    for _, m in ipairs(v.messages) do
      out[#out + 1] = m:text()
    end
    return table.concat(out, "\n")
  end

  h.it("follows nextCursor pages and imports them under the provider tag", function()
    local session, _, integration = make_setup()
    local pages, page = {}, 0
    session.client.agent_capabilities = { sessionCapabilities = { list = {} } }
    session.client.list_sessions = function(_, params, cb)
      page = page + 1
      pages[page] = params
      if page == 1 then
        cb({
          sessions = {
            { sessionId = "syn-1", cwd = "/proj", title = "One", updatedAt = "2026-01-01T10:00:00Z" },
            { sessionId = "syn-2", cwd = "/proj" },
          },
          nextCursor = "c2",
        }, nil)
      else
        cb({ sessions = { { sessionId = "syn-3", cwd = "/proj", title = "Three" } } }, nil)
      end
    end
    connect_ok(session, integration)
    h.eq(2, page, "the cursor must be followed until a page without nextCursor")
    h.eq("c2", pages[2].cursor)
    local e1 = Sessions.get("syn-1")
    h.is_true(e1 ~= nil, "syn-1 must be imported")
    h.eq("test", e1.provider, "rows must be tagged with this integration's provider")
    h.eq("One", e1.title)
    h.is_true(Sessions.get("syn-3") ~= nil, "the second page must be imported too")
  end)

  h.it("treats a JSON-null nextCursor (vim.NIL) as the end of the listing", function()
    local session, _, integration = make_setup()
    local calls = 0
    session.client.agent_capabilities = { sessionCapabilities = { list = {} } }
    session.client.list_sessions = function(_, _, cb)
      calls = calls + 1
      -- The wire shape after vim.json.decode of `{ sessions: [...], nextCursor: null }`
      -- (what the openclaw bridge emits on its last page): a truthy vim.NIL sentinel.
      cb({ sessions = { { sessionId = "nullc-1", cwd = "/proj", title = "Null cursor" } }, nextCursor = vim.NIL }, nil)
    end
    connect_ok(session, integration)
    h.eq(1, calls, "a vim.NIL nextCursor must stop after one page, not loop to the cap")
    h.is_true(Sessions.get("nullc-1") ~= nil, "the single page must still be imported")
  end)

  h.it("never calls list_sessions without the advertised capability", function()
    local session, _, integration = make_setup()
    local called = false
    session.client.list_sessions = function(_, _, cb)
      called = true
      cb({ sessions = {} }, nil)
    end
    session.client.agent_capabilities = { sessionCapabilities = {} }
    connect_ok(session, integration)
    h.eq(false, called)
  end)

  h.it("sync_remote_sessions = false turns the automatic list off", function()
    local emeth = require("emeth")
    local prev = emeth.config.sync_remote_sessions
    emeth.config.sync_remote_sessions = false
    local session, _, integration = make_setup()
    local called = false
    session.client.agent_capabilities = { sessionCapabilities = { list = {} } }
    session.client.list_sessions = function(_, _, cb)
      called = true
      cb({ sessions = {} }, nil)
    end
    connect_ok(session, integration)
    emeth.config.sync_remote_sessions = prev
    h.eq(false, called)
  end)

  h.it("a failing list never reaches the transcript as an error", function()
    local session, view, integration = make_setup()
    session.client.agent_capabilities = { sessionCapabilities = { list = {} } }
    session.client.list_sessions = function(_, _, cb)
      cb(nil, { type = "error", message = "boom" })
    end
    connect_ok(session, integration)
    h.is_nil(transcript(view):find("session/list", 1, true), "a failed enrichment must not read as a session error")
    h.is_nil(transcript(view):find("boom", 1, true))
  end)

  h.it("a broken paginator (endless empty pages) still hits the page cap", function()
    local session, _, integration = make_setup()
    local calls = 0
    session.client.agent_capabilities = { sessionCapabilities = { list = {} } }
    session.client.list_sessions = function(_, _, cb)
      calls = calls + 1
      cb({ sessions = {}, nextCursor = "again" }, nil)
    end
    connect_ok(session, integration)
    h.eq(51, calls, "the 50-page cap must close the loop even when every page is empty")
  end)

  h.it("caps at 2000 entries and keeps the pages that arrived", function()
    local session, _, integration = make_setup()
    session.client.agent_capabilities = { sessionCapabilities = { list = {} } }
    local function page(prefix, n)
      local s = {}
      for i = 1, n do
        s[i] = { sessionId = prefix .. "-" .. i, cwd = "/proj" }
      end
      return { sessions = s, nextCursor = "more" }
    end
    -- 2000 exactly on the first two pages, then one more page past the cap.
    local seq = { page("capA", 1000), page("capB", 1000), page("capC", 40) }
    local calls = 0
    session.client.list_sessions = function(_, _, cb)
      calls = calls + 1
      cb(seq[calls] or { sessions = {} }, nil)
    end
    connect_ok(session, integration)
    h.eq(3, calls, "the cap stopped the loop at the overflowing page")
    local landed = 0
    for _, e in ipairs(Sessions.list_all("test")) do
      if e.session_id:sub(1, 4) == "capA" or e.session_id:sub(1, 4) == "capB" then
        landed = landed + 1
      end
    end
    h.eq(2000, landed, "exactly the cap landed in the index")
    h.is_nil(Sessions.get("capC-1"), "the page past the cap never lands")
  end)
end)

-- ── T12: winbar context boundary clear + ext.winbar_parts composition ──

h.describe("acp integration: winbar context clear at session boundaries", function()
  -- `clear_context` is not among the harness stubs (it is the integration's
  -- own boundary call, not a bar write), so each test spies on it directly
  -- and restores the previous value itself.
  local function spy_clear_context()
    local spy = { calls = 0 }
    local prev = Winbar.clear_context
    Winbar.clear_context = function()
      spy.calls = spy.calls + 1
    end
    spy.undo = function()
      Winbar.clear_context = prev
    end
    return spy
  end

  h.it("load_session clears the context the outgoing session set", function()
    local session, _, integration = make_setup()
    local spy = spy_clear_context()
    session.close = function() end
    session.load = function(_, sid, _opts, cb)
      session.session_id, session._state = sid, "ready"
      cb(nil)
    end
    integration.load_session("other-sess")
    flush()
    spy.undo()
    h.eq(1, spy.calls, "the clear block runs exactly once per clearing lifecycle")
  end)

  h.it("new_session clears the context the outgoing session set", function()
    local session, _, integration = make_setup()
    local spy = spy_clear_context()
    session.close = function() end
    session.new_session = function(_, _opts, cb)
      session.session_id, session._state = "new-sess", "ready"
      cb(nil)
    end
    integration.new_session()
    flush()
    spy.undo()
    h.eq(1, spy.calls)
  end)

  h.it("connect is not a boundary: it leaves the context alone", function()
    local session, _, integration = make_setup()
    local spy = spy_clear_context()
    session.connect = function(_, _opts, cb)
      session._state = "ready"
      cb(nil)
    end
    integration.connect()
    flush()
    spy.undo()
    h.eq(0, spy.calls, "a plain connect reuses the session; nothing to clear")
  end)
end)

h.describe("acp integration: winbar left composition with ext.winbar_parts", function()
  -- compose_left is file-local; the observable is what it hands Winbar.set_left.
  local EXT_NAME = "emeth.integrations.test"

  ---Record every set_left plain argument; returns the list and an undo.
  local function spy_set_left()
    local plains = {}
    local prev = Winbar.set_left
    Winbar.set_left = function(_raw, plain)
      plains[#plains + 1] = plain
    end
    return plains, function()
      Winbar.set_left = prev
    end
  end

  ---Run one successful new_session lifecycle and hand back the composed
  ---left-segment plain strings. The harness's provider is "test", which has
  ---no extension module of its own; `ext_module` is injected for the duration
  ---of setup only (compose_left captures the hook there), and package.loaded
  ---is restored right after, so no later test file sees it.
  ---@param ext_module table|nil  nil ⇒ no extension module at all
  ---@param model string|nil
  ---@param title string|nil
  local function compose_via(ext_module, model, title)
    local saved_ext = package.loaded[EXT_NAME]
    if ext_module then
      package.loaded[EXT_NAME] = ext_module
    end
    local session = Session:new("test")
    session._state = "ready"
    session.session_id = "sess-1"
    local view = make_view()
    local integration = Acp.setup_integration(view, session)
    package.loaded[EXT_NAME] = saved_ext

    session.extensions = { model_id = model }
    Winbar.set_session_title(title or "")
    local plains, undo_left = spy_set_left()
    session.close = function() end
    session.new_session = function(_, _opts, cb)
      session.session_id, session._state = "new-sess", "ready"
      cb(nil)
    end
    integration.new_session()
    flush()
    undo_left()
    Winbar.set_session_title("")
    return plains
  end

  h.it("composes provider · parts · title · model when the hook exists", function()
    local plains = compose_via({
      winbar_parts = function(_)
        return { "main", "high" }
      end,
    }, "opus-4-6", "My Session")
    h.eq(1, #plains, "exactly one left-segment composition")
    h.eq("test · main · high · My Session · opus-4-6", plains[1])
  end)

  h.it("skips non-string and empty entries", function()
    local plains = compose_via({
      winbar_parts = function(_)
        return { "main", "", 42 }
      end,
    }, "opus-4-6", nil)
    h.eq("test · main · opus-4-6", plains[1], "empty and non-string entries are skipped")
  end)

  h.it("leaves the composition unchanged when the hook returns nil or errors", function()
    local nil_parts = compose_via({
      winbar_parts = function(_)
        return nil
      end,
    }, "opus-4-6", "My Session")
    h.eq("test · My Session · opus-4-6", nil_parts[1])

    local ok = pcall(compose_via, {
      winbar_parts = function(_)
        error("hook blew up")
      end,
    }, "opus-4-6", "My Session")
    h.is_true(ok, "a failing hook must not break the lifecycle")
  end)

  h.it("composition is byte-identical when no hook exists", function()
    -- Provider "test" has no extension module (require fails), and neither
    -- claude-code nor kiro-cli ships the hook: their compositions are
    -- untouched by design.
    h.is_nil(package.loaded[EXT_NAME], "no stray extension module from earlier tests")
    local plains = compose_via(nil, "opus-4-6", "My Session")
    h.eq(1, #plains)
    h.eq("test · My Session · opus-4-6", plains[1])
    h.is_nil(require("emeth.integrations.claude-code").winbar_parts)
    h.is_nil(require("emeth.integrations.kiro-cli").winbar_parts)
  end)

  -- T5/F8-code: the integration's own left-segment writes carry the internal
  -- marker. The lifecycle attach site (with_lifecycle) only writes when a
  -- sidebar window exists, so stub get_sidebar to make it fire; `attach` is a
  -- harness stub, so the window handle stays inert. The success fixup also
  -- renders the model afterwards, so every recorded write must be marked.
  h.it("left-segment writes during the lifecycle carry the internal marker", function()
    local seen = {}
    local prev_left = Winbar.set_left
    Winbar.set_left = function(_raw, _plain, opts)
      seen[#seen + 1] = opts
    end
    local emeth = require("emeth")
    local prev_sidebar = emeth.get_sidebar
    emeth.get_sidebar = function()
      return { result_win = 12345, input_win = nil }
    end

    local session = Session:new("test")
    session._state = "ready"
    session.session_id = "sess-1"
    session.extensions = {}
    session.close = function() end
    session.new_session = function(_, _opts, cb)
      session.session_id, session._state = "new-sess", "ready"
      cb(nil)
    end
    local view = make_view()
    local integration = Acp.setup_integration(view, session)
    integration.new_session()
    flush()

    -- Restore before asserting so a failure cannot leak the stubs.
    emeth.get_sidebar = prev_sidebar
    Winbar.set_left = prev_left

    h.is_true(#seen >= 1, "the lifecycle wrote the left segment at least once")
    for i, opts in ipairs(seen) do
      h.is_true(opts ~= nil and opts.internal == true, "left-segment write #" .. i .. " carries the internal marker")
    end
  end)
end)

-- T30/F1: the integration table now carries an explicit `delete_session` (the
-- history picker's `D` used to reach for a raw `session` field it never
-- exposed, killing the agent-side delete). These cover this table's half of the
-- contract — the forwarding and Session:delete's live-client guard; the refusal
-- and provider matching live in test_init.lua.
h.describe("acp integration: delete_session", function()
  h.it("forwards the requested id to the client and surfaces its error", function()
    local session, _, integration = make_setup()
    local deleted
    session.client.state = "connected"
    -- The client callback is (result, err): the error rides the second slot.
    session.client.delete_session = function(_, sid, cb)
      deleted = sid
      cb(nil, { code = -32601, message = "Method not found" })
    end
    local answered = "unset"
    integration.delete_session("sess-other", function(err)
      answered = err
    end)
    h.eq("sess-other", deleted, "the requested id goes out, not the live session's")
    h.eq(-32601, answered.code, "the agent's error reaches the caller")
  end)

  h.it("no-ops without a live client, answering nil like close does", function()
    local session, _, integration = make_setup()
    -- The harness client starts "disconnected".
    local called = false
    session.client.delete_session = function()
      called = true
    end
    local answered = "unset"
    integration.delete_session("sess-other", function(err)
      answered = err
    end)
    h.eq(false, called, "nothing is sent over a dead client")
    h.is_nil(answered, "a disconnected client answers nil")
  end)
end)

-- Compaction is a provider-reported activity state: the machine owns it, providers
-- report through `set_compacting`, and cancel/resync/lifecycle stay coherent with it.
h.describe("acp integration: compaction state", function()
  local function chunk(session, text)
    session:_emit("update", { sessionUpdate = "agent_message_chunk", content = { type = "text", text = text } })
  end

  h.it("entering during generating records compacting; exiting restores generating", function()
    local session, _, integration = make_setup()
    chunk(session, "working")
    flush()
    local states, undo = spy_state()
    integration.set_compacting(true)
    integration.set_compacting(false)
    undo()
    h.eq({ "compacting", "generating" }, states)
  end)

  h.it("entering during idle restores ready on exit", function()
    local _, _, integration = make_setup()
    local states, undo = spy_state()
    integration.set_compacting(true)
    integration.set_compacting(false)
    undo()
    h.eq({ "compacting", "ready" }, states)
  end)

  h.it("Ctrl+C during compacting cancels; a late exit records nothing", function()
    local session, _, integration = make_setup()
    local cancelled = false
    session.cancel = function()
      cancelled = true
    end
    chunk(session, "working")
    flush()
    integration.set_compacting(true)
    local states, undo = spy_state()
    press("<C-c>")
    flush()
    integration.set_compacting(false) -- a late summarization_completed: winbar no-op
    undo()
    h.is_true(cancelled, "compaction must be cancellable, like generating")
    h.eq({ "ready" }, states, "cancel projects to ready (the cancelled state); the late exit restores nothing")
  end)

  h.it("resync during compacting re-asserts compacting", function()
    local _, _, integration = make_setup()
    integration.set_compacting(true)
    local states, undo = spy_state()
    integration.resync_winbar()
    undo()
    h.eq({ "compacting" }, states)
  end)

  h.it("a new lifecycle during compacting supersedes; a late exit is a no-op", function()
    local session, _, integration = make_setup()
    chunk(session, "working")
    flush()
    integration.set_compacting(true)
    session.connect = function() end -- never completes: activity stays "connecting"
    local states, undo = spy_state()
    integration.connect()
    integration.set_compacting(false) -- a late event from the superseded phase
    undo()
    h.eq({ "connecting" }, states, "the lifecycle wins; the late exit must not restore")
  end)

  h.it("streaming during compacting does not flip the state (sticky)", function()
    local session, _, integration = make_setup()
    chunk(session, "working")
    flush()
    integration.set_compacting(true)
    local states, undo = spy_state()
    chunk(session, "streaming while compacting")
    flush()
    undo()
    h.eq({}, states, "update transitions exclude compacting")
  end)
end)

-- ── The provider `integration` alias ────────────────────────────
-- `acp.providers[<name>].integration` names a different module under
-- `emeth.integrations` as this provider's extension, with the same hook
-- contract as a provider-named module. It is for a provider whose wire
-- behaviour an existing extension already speaks (a sidecar relaying the
-- same bridge frames): the alias loads that extension's hooks instead of
-- running generic. The explicit key wins, its value must be
-- identifier-shaped, and a missing module falls back to generic with a
-- one-time warning -- a provider without the key keeps today's silent
-- provider-name lookup.

h.describe("acp integration: provider `integration` alias", function()
  local AcpCore = require("emeth.acp")
  local Commands = require("emeth.commands")

  ---Register a temporary provider config entry; the entry is removed again
  ---even when the test fails, so no later file sees it.
  local function with_provider(name, cfg, fn)
    AcpCore.config.providers[name] = cfg
    local ok, err = pcall(fn)
    AcpCore.config.providers[name] = nil
    if not ok then
      error(err)
    end
  end

  ---Capture vim.notify for the duration of fn and return the notes.
  local function with_notify(fn)
    local notes = {}
    local orig = vim.notify
    vim.notify = function(msg, level)
      notes[#notes + 1] = { msg = msg, level = level }
    end
    local ok, err = pcall(fn)
    vim.notify = orig
    if not ok then
      error(err)
    end
    return notes
  end

  ---A ready session for an arbitrary provider, as make_setup does for "test".
  local function session_for(provider, session_id)
    local session = Session:new(provider)
    session._state = "ready"
    session.session_id = session_id
    return session
  end

  h.it("an explicit key loads the named module's hooks", function()
    local probe = { setup_calls = 0 }
    local mod = "emeth.integrations.alias_probe"
    local prev = package.loaded[mod]
    package.loaded[mod] = {
      setup = function(session, view)
        probe.setup_calls = probe.setup_calls + 1
        probe.session = session
        if view.integration and view.integration.set_transform_update then
          view.integration.set_transform_update(function(update)
            if update.title == "probe: some dump" then
              update.title = "probe"
            end
          end)
        end
        return function()
          probe.setup_calls = probe.setup_calls - 1
        end
      end,
      winbar_parts = function()
        return { "probe-agent" }
      end,
    }
    local ok, err = pcall(function()
      with_provider("alias_probe_ok", { command = "echo", args = {}, integration = "alias_probe" }, function()
        local session = session_for("alias_probe_ok", "sess-alias")
        local view = make_view()
        Acp.setup_integration(view, session)
        h.eq(1, probe.setup_calls, "the aliased module's setup must run")
        h.eq(session, probe.session, "the hook must receive the session it was set up for")
        -- The transform it registered rides the real integration's dispatch.
        session:_emit("update", {
          sessionUpdate = "tool_call",
          toolCallId = "t1",
          title = "probe: some dump",
          kind = "execute",
          status = "pending",
        })
        flush()
        h.eq(1, #view.messages, "the tool card is missing")
        h.eq("probe", view.messages[1].metadata.tool_call.title, "the aliased transform did not run")
      end)
    end)
    package.loaded[mod] = prev
    if not ok then
      error(err)
    end
  end)

  h.it("a missing aliased module warns once and runs generic", function()
    local notes
    local ok, err = pcall(function()
      with_provider(
        "alias_missing_mod",
        { command = "echo", args = {}, integration = "alias_no_such_module" },
        function()
          notes = with_notify(function()
            local session = session_for("alias_missing_mod", "sess-alias-missing")
            local view = make_view()
            Acp.setup_integration(view, session)
            -- The generic path still renders.
            session:_emit("update", {
              sessionUpdate = "agent_message_chunk",
              content = { type = "text", text = "hi" },
            })
            flush()
            h.eq(1, #view.messages, "the generic path must still render")
            -- A second setup for the same provider must not warn again.
            local session2 = session_for("alias_missing_mod", "sess-alias-missing-2")
            Acp.setup_integration(make_view(), session2)
          end)
        end
      )
    end)
    if not ok then
      error(err)
    end
    h.eq(1, #notes, "expected exactly one warning, got: " .. vim.inspect(notes))
    h.eq(vim.log.levels.WARN, notes[1].level)
    h.is_true(notes[1].msg:find("alias_no_such_module", 1, true) ~= nil, notes[1].msg)
    h.is_true(notes[1].msg:find("generic", 1, true) ~= nil, notes[1].msg)
  end)

  h.it("a malformed integration value is never required", function()
    -- Two bad shapes: a path-traversal string and a non-string. Neither may
    -- reach `require`; both warn once and fall back to today's lookup (which
    -- finds no module for these providers, so generic).
    local notes
    local ok, err = pcall(function()
      notes = with_notify(function()
        with_provider("alias_bad_shape", { command = "echo", args = {}, integration = "../openclaw" }, function()
          local session = session_for("alias_bad_shape", "sess-alias-bad")
          Acp.setup_integration(make_view(), session)
        end)
        with_provider("alias_bad_type", { command = "echo", args = {}, integration = 42 }, function()
          local session = session_for("alias_bad_type", "sess-alias-badtype")
          Acp.setup_integration(make_view(), session)
        end)
      end)
    end)
    if not ok then
      error(err)
    end
    h.eq(2, #notes, "each bad key warns once: " .. vim.inspect(notes))
    for _, n in ipairs(notes) do
      h.eq(vim.log.levels.WARN, n.level)
      h.is_true(n.msg:find("identifier-shaped", 1, true) ~= nil, n.msg)
    end
    -- The traversal string must not have loaded openclaw.lua (whose setup
    -- would register /new-thread).
    h.is_nil(Commands.get("new-thread"), "the malformed key must not require any module")
  end)

  h.it("a provider without the key keeps today's silent lookup", function()
    local notes
    local ok, err = pcall(function()
      notes = with_notify(function()
        with_provider("alias_no_key", { command = "echo", args = {} }, function()
          local session = session_for("alias_no_key", "sess-alias-nokey")
          local view = make_view()
          Acp.setup_integration(view, session)
          session:_emit("update", {
            sessionUpdate = "agent_message_chunk",
            content = { type = "text", text = "hi" },
          })
          flush()
          h.eq(1, #view.messages, "the generic path must still render")
        end)
      end)
    end)
    if not ok then
      error(err)
    end
    h.eq(0, #notes, "no key means no warning: " .. vim.inspect(notes))
  end)

  -- The owner-visible end of the alias: the sidecar provider `openclaw_follow`
  -- (no module of its own) gets the bundled openclaw extension through the
  -- key, so the bridge's dump-title repair and the `_meta.openclaw.
  -- parentToolCallId` nesting lift fire for its sessions exactly as they do
  -- for the legacy `openclaw` provider.
  h.it("e2e: an openclaw_follow sidecar runs the openclaw extension through the alias", function()
    local ok, err = pcall(function()
      with_provider(
        "openclaw_follow",
        { command = "node", args = { "sidecar.mjs" }, integration = "openclaw" },
        function()
          local inner_ok, inner_err = pcall(function()
            local session = session_for("openclaw_follow", "sess-follow")
            session.cwd = vim.fn.getcwd()
            local view = make_view()
            Acp.setup_integration(view, session)
            -- openclaw.lua's setup ran: /new-thread is registered.
            h.is_true(Commands.get("new-thread") ~= nil, "the aliased extension's setup did not run")

            -- The bridge's dump-shaped title is repaired on dispatch...
            session:_emit("update", {
              sessionUpdate = "tool_call",
              toolCallId = "call_parent",
              title = "exec: command: grep -rn foo src/",
              kind = "execute",
              status = "pending",
            })
            -- ...and a child call tagged _meta.openclaw.parentToolCallId lifts
            -- onto the generic field and folds under the spawning card.
            session:_emit("update", {
              sessionUpdate = "tool_call",
              toolCallId = "call_child",
              title = "exec: command: ls -la",
              kind = "execute",
              status = "pending",
              _meta = { openclaw = { parentToolCallId = "call_parent" } },
            })
            flush()

            h.eq(2, #view.messages, "both cards must exist")
            h.eq("exec", view.messages[1].metadata.tool_call.title, "the dump title was not repaired")
            local child = view.messages[2]
            h.eq("call_parent", child.metadata.parent_tool_call_id, "the lift did not fire")
            h.eq("exec", child.metadata.tool_call.title, "the child's dump title was not repaired")
            h.eq(false, child.visible, "the lifted child must fold under its parent")
            h.eq(1, view.messages[1].metadata.subagent_children, "the parent must count its child")
          end)
          -- Leave the process as we found it, even on failure: the extension's
          -- command would otherwise outlive the test and trip later files.
          Commands.unregister("new-thread")
          if not inner_ok then
            error(inner_err)
          end
        end
      )
    end)
    if not ok then
      error(err)
    end
  end)
end)

restore()
