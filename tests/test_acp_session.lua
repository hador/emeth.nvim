local h = require("tests.helpers")

-- Set up emeth.acp config with a fake provider before loading Session
require("emeth.acp").config = {
  providers = {
    ["test"] = { command = "echo", args = {} },
  },
}

local Session = require("emeth.acp.session")

h.describe("Session event emitter", function()
  h.it("on + _emit calls listener", function()
    local s = Session:new("test")
    local called = {}
    s:on("update", function(val)
      called[#called + 1] = val
    end)
    s:_emit("update", "hello")
    h.eq({ "hello" }, called)
  end)

  h.it("multiple listeners all fire", function()
    local s = Session:new("test")
    local a, b = 0, 0
    s:on("update", function()
      a = a + 1
    end)
    s:on("update", function()
      b = b + 1
    end)
    s:_emit("update")
    h.eq(1, a)
    h.eq(1, b)
  end)

  h.it("off removes the correct listener", function()
    local s = Session:new("test")
    local count = 0
    local fn = function()
      count = count + 1
    end
    s:on("update", fn)
    s:off("update", fn)
    s:_emit("update")
    h.eq(0, count)
  end)

  h.it("off with unknown event is a no-op", function()
    local s = Session:new("test")
    s:off("nonexistent", function() end)
  end)

  h.it("emit with no listeners is a no-op", function()
    local s = Session:new("test")
    s:_emit("update", "data")
  end)
end)

h.describe("Session _extract_session_info", function()
  h.it("extracts model and mode", function()
    local s = Session:new("test")
    s:_extract_session_info({
      models = { currentModelId = "gpt-5" },
      modes = { currentModeId = "agent" },
    })
    h.eq("gpt-5", s.extensions.model_id)
    h.eq("agent", s.extensions.mode_id)
  end)

  h.it("handles nil result", function()
    local s = Session:new("test")
    s:_extract_session_info(nil)
    h.is_nil(s.extensions)
  end)

  h.it("handles partial result with only models", function()
    local s = Session:new("test")
    s:_extract_session_info({ models = { currentModelId = "m1" } })
    h.eq("m1", s.extensions.model_id)
    h.is_nil(s.extensions.mode_id)
  end)

  h.it("handles empty result table", function()
    local s = Session:new("test")
    s:_extract_session_info({})
    -- extensions gets initialized but no model/mode set
    h.is_nil(s.extensions.model_id)
    h.is_nil(s.extensions.mode_id)
  end)

  h.it("captures configOptions keyed by id", function()
    local s = Session:new("test")
    s:_extract_session_info({
      configOptions = {
        { id = "model", type = "select", currentValue = "opus", options = {} },
        { id = "mode", type = "select", currentValue = "default", options = {} },
      },
    })
    h.eq("opus", s.extensions.config_options.model.currentValue)
    h.eq("select", s.extensions.config_options.mode.type)
  end)

  h.it("each configOptions snapshot replaces the last (dropped ids disappear)", function()
    local s = Session:new("test")
    s:_extract_session_info({
      configOptions = { { id = "model", currentValue = "opus" }, { id = "effort", currentValue = "high" } },
    })
    s:_extract_session_info({ configOptions = { { id = "model", currentValue = "haiku" } } })
    h.eq("haiku", s.extensions.config_options.model.currentValue)
    h.is_nil(s.extensions.config_options.effort, "an option the agent stopped offering must not linger")
  end)
end)

h.describe("Session set_config_option", function()
  h.it("sends a select value as { configId, value } when ready", function()
    local s = Session:new("test")
    s._state = "ready"
    s.session_id = "sess-1"
    local sent
    s.client.set_config_option = function(_, session_id, config_id, value, cb)
      sent = { session_id = session_id, config_id = config_id, value = value }
      cb({ configOptions = {} }, nil)
    end
    local got
    s:set_config_option("model", "opus", function(result)
      got = result
    end)
    h.eq("sess-1", sent.session_id)
    h.eq("model", sent.config_id)
    h.eq("opus", sent.value)
    h.is_true(got ~= nil)
  end)

  h.it("errors without hitting the client when not ready", function()
    local s = Session:new("test")
    s._state = "connecting"
    local called = false
    s.client.set_config_option = function()
      called = true
    end
    local err
    s:set_config_option("model", "opus", function(_, e)
      err = e
    end)
    h.is_true(not called, "client must not be called when not ready")
    h.is_true(err ~= nil and err.message:find("not ready") ~= nil)
  end)
end)

h.describe("Session delete", function()
  h.it("forwards to the client for the current session when connected", function()
    local s = Session:new("test")
    s.session_id = "sess-1"
    s.client.state = "connected"
    local sent, got_err
    s.client.delete_session = function(_, session_id, cb)
      sent = session_id
      cb(nil, { code = -1, message = "boom" })
    end
    s:delete(nil, function(err)
      got_err = err
    end)
    h.eq("sess-1", sent)
    h.is_true(got_err ~= nil and got_err.message == "boom", "client error must reach the caller")
  end)

  h.it("no-ops (no client call) when disconnected", function()
    local s = Session:new("test")
    s.session_id = "sess-1"
    s.client.state = "disconnected"
    local called = false
    s.client.delete_session = function()
      called = true
    end
    local done = false
    s:delete(nil, function()
      done = true
    end)
    h.is_true(not called, "disconnected delete must not hit the client")
    h.is_true(done, "callback still fires")
  end)
end)

h.describe("ACPClient set_config_option wire shape", function()
  local ACPClient = require("emeth.acp.client")

  h.it("tags boolean values with type=boolean", function()
    local c = ACPClient:new({ command = "echo" })
    local captured
    c._send_request = function(_, method, params)
      captured = { method = method, params = params }
    end
    c:set_config_option("s1", "fast", true, function() end)
    h.eq("session/set_config_option", captured.method)
    h.eq("boolean", captured.params.type)
    h.eq(true, captured.params.value)
  end)

  h.it("omits type for select (string) values", function()
    local c = ACPClient:new({ command = "echo" })
    local captured
    c._send_request = function(_, method, params)
      captured = { method = method, params = params }
    end
    c:set_config_option("s1", "model", "opus", function() end)
    h.is_nil(captured.params.type)
    h.eq("opus", captured.params.value)
  end)
end)

h.describe("Session permission event", function()
  h.it("emits permission with tool_call, options, and callback", function()
    local s = Session:new("test")
    local received = {}
    s:on("permission", function(tool_call, options, callback)
      received.tool_call = tool_call
      received.options = options
      received.callback = callback
    end)
    local tc = { toolCallId = "t1", title = "ls", kind = "execute" }
    local opts = { { kind = "allow_once", optionId = "a1", name = "Allow" } }
    local cb = function() end
    s.client.config.handlers.on_request_permission(tc, opts, cb)
    h.eq("t1", received.tool_call.toolCallId)
    h.eq(1, #received.options)
    h.eq("allow_once", received.options[1].kind)
    h.is_true(received.callback ~= nil)
  end)

  h.it("auto_approve_tools calls callback immediately", function()
    require("emeth.acp").config.auto_approve_tools = true
    local s = Session:new("test")
    local chosen = nil
    local cb = function(id)
      chosen = id
    end
    local opts = {
      { kind = "reject_once", optionId = "r1", name = "Reject" },
      { kind = "allow_once", optionId = "a1", name = "Allow" },
    }
    s.client.config.handlers.on_request_permission({ toolCallId = "t1" }, opts, cb)
    h.eq("a1", chosen)
    require("emeth.acp").config.auto_approve_tools = false
  end)

  h.it("without auto_approve_tools callback is not called", function()
    require("emeth.acp").config.auto_approve_tools = false
    local s = Session:new("test")
    local chosen = nil
    local cb = function(id)
      chosen = id
    end
    local opts = { { kind = "allow_once", optionId = "a1", name = "Allow" } }
    s.client.config.handlers.on_request_permission({ toolCallId = "t1" }, opts, cb)
    h.is_nil(chosen)
  end)

  h.it("a provider's own auto_approve_tools overrides the global setting", function()
    local acp = require("emeth.acp")
    local saved = { acp.config.providers["gated"], acp.config.providers["eager"] }
    acp.config.auto_approve_tools = true
    acp.config.providers["gated"] = { command = "x", auto_approve_tools = false }
    acp.config.providers["eager"] = { command = "x" }
    local opts = { { kind = "allow_once", optionId = "a1", name = "Allow" } }
    local gated_choice, eager_choice
    Session:new("gated").client.config.handlers.on_request_permission({ toolCallId = "t1" }, opts, function(id)
      gated_choice = id
    end)
    Session:new("eager").client.config.handlers.on_request_permission({ toolCallId = "t2" }, opts, function(id)
      eager_choice = id
    end)
    h.is_nil(gated_choice) -- asks the user
    h.eq("a1", eager_choice) -- falls back to the global setting
    acp.config.auto_approve_tools = false
    acp.config.providers["eager"] = { command = "x", auto_approve_tools = true }
    eager_choice = nil
    Session:new("eager").client.config.handlers.on_request_permission({ toolCallId = "t3" }, opts, function(id)
      eager_choice = id
    end)
    h.eq("a1", eager_choice) -- a provider can also opt in when the global setting is off
    acp.config.providers["gated"], acp.config.providers["eager"] = saved[1], saved[2]
  end)

  h.it("auto_approve prefers allow_always over allow_once", function()
    require("emeth.acp").config.auto_approve_tools = true
    local s = Session:new("test")
    local chosen = nil
    local opts = {
      { kind = "allow_once", optionId = "once", name = "Allow once" },
      { kind = "allow_always", optionId = "always", name = "Allow always" },
    }
    s.client.config.handlers.on_request_permission({ toolCallId = "t1" }, opts, function(id)
      chosen = id
    end)
    h.eq("always", chosen)
    require("emeth.acp").config.auto_approve_tools = false
  end)

  h.it("auto-approved request emits permission with a nil callback (render-only)", function()
    require("emeth.acp").config.auto_approve_tools = true
    local s = Session:new("test")
    local received = { seen = false }
    s:on("permission", function(_tool_call, _options, callback)
      received.seen = true
      received.callback = callback
    end)
    local opts = { { kind = "allow_once", optionId = "a1", name = "Allow" } }
    s.client.config.handlers.on_request_permission({ toolCallId = "t1" }, opts, function() end)
    h.is_true(received.seen)
    h.is_nil(received.callback)
    require("emeth.acp").config.auto_approve_tools = false
  end)

  h.it("switch_mode (plan exit) is never auto-approved, even with auto_approve_tools", function()
    -- The plan-mode exit gate exists to let the user review; auto-approving it
    -- defeats plan mode and risks the context-clearing variant. It must reach
    -- the UI with a live callback regardless of auto_approve_tools.
    require("emeth.acp").config.auto_approve_tools = true
    local s = Session:new("test")
    local chosen = nil
    local received = {}
    s:on("permission", function(_tool_call, _options, callback)
      received.callback = callback
    end)
    local opts = {
      { kind = "allow_once", optionId = "exit-plan-default", name = "Manually approve" },
      { kind = "allow_always", optionId = "exit-plan-clear-auto", name = "Clear + auto" },
      { kind = "reject_once", optionId = "reject", name = "Keep planning" },
    }
    s.client.config.handlers.on_request_permission(
      { toolCallId = "t1", kind = "switch_mode", name = "ExitPlanMode" },
      opts,
      function(id)
        chosen = id
      end
    )
    h.is_nil(chosen)
    h.is_true(received.callback ~= nil)
    require("emeth.acp").config.auto_approve_tools = false
  end)
end)

h.describe("Session elicitation event", function()
  h.it("emits elicitation with the request and callback", function()
    local s = Session:new("test")
    local received = {}
    s:on("elicitation", function(request, callback)
      received.request = request
      received.callback = callback
    end)
    local cb = function() end
    s.client.config.handlers.on_elicitation({ mode = "form", message = "pick one" }, cb)
    h.eq("pick one", received.request.message)
    h.is_true(received.callback ~= nil)
  end)

  h.it("declines when nothing is listening, so the agent's turn cannot hang", function()
    -- `_emit` is a no-op with no listeners, and the agent blocks on this
    -- response — so the session layer has to answer on its own.
    local s = Session:new("test")
    local response = nil
    s.client.config.handlers.on_elicitation({ mode = "form" }, function(r)
      response = r
    end)
    h.eq("decline", response.action)
  end)

  h.it("does not auto-answer just because auto_approve_tools is set", function()
    -- Tool permission can be blanket-approved; a question cannot, because only
    -- the user knows the answer.
    require("emeth.acp").config.auto_approve_tools = true
    local s = Session:new("test")
    local answered = false
    s:on("elicitation", function() end)
    s.client.config.handlers.on_elicitation({ mode = "form" }, function()
      answered = true
    end)
    h.eq(false, answered)
    require("emeth.acp").config.auto_approve_tools = false
  end)
end)

h.describe("Session cwd binding", function()
  h.it("remembers the cwd a session was created in", function()
    local s = Session:new("test")
    s.client.create_session = function(_, _cwd, _mcp, _opts, cb)
      cb("new-1", nil, {})
    end
    s:new_session(function() end)
    h.eq(vim.fn.getcwd(), s.cwd, "the session binds to the cwd it was created in")
  end)

  h.it("forks under the session's bound cwd, not nvim's current one", function()
    local s = Session:new("test")
    s.session_id = "s1"
    s._state = "ready"
    s.cwd = "/orig/project" -- bound at create; nvim may have :cd'd away since
    local captured
    s.client.fork_session = function(_, _id, cwd, _mcp, _opts, cb)
      captured = cwd
      cb("fork-1", nil, {})
    end
    s:fork(function() end)
    h.eq("/orig/project", captured, "fork is sent with the session's cwd")
    h.eq("/orig/project", s.cwd, "the fork stays bound to that cwd")
  end)

  h.it("load sends opts.cwd to the agent and binds the session to it", function()
    local s = Session:new("test")
    local captured_cwd, captured_opts
    s.client.load_session = function(_, _id, cwd, _mcp, opts, cb)
      captured_cwd, captured_opts = cwd, opts
      cb({}, nil)
    end
    s:load("old-1", { cwd = "/indexed/project", meta = { probe = "load" } }, function() end)
    h.eq("/indexed/project", captured_cwd, "the caller's cwd goes to the agent, not nvim's")
    h.eq("/indexed/project", s.cwd, "the loaded session binds to that cwd")
    h.eq({ probe = "load" }, captured_opts and captured_opts.meta, "meta still rides along")
  end)

  h.it("load without opts.cwd uses nvim's current directory", function()
    local s = Session:new("test")
    local captured_cwd
    s.client.load_session = function(_, _id, cwd, _mcp, _opts, cb)
      captured_cwd = cwd
      cb({}, nil)
    end
    s:load("old-1", function() end)
    h.eq(vim.fn.getcwd(), captured_cwd, "no cwd given means unchanged fallback behavior")
    h.eq(vim.fn.getcwd(), s.cwd)
  end)
end)

h.describe("Session connect_and_load failure stage", function()
  h.it("reports 'connect' when the agent fails to start", function()
    local s = Session:new("test")
    s.client.connect = function(_, cb)
      cb({ code = -32603, message = "Failed to start the ACP agent" })
    end
    local got_err, got_stage
    s:connect_and_load("sess-1", nil, function(err, stage)
      got_err, got_stage = err, stage
    end)
    h.is_true(got_err ~= nil)
    h.eq("connect", got_stage, "a launch failure must not read as an unknown session")
  end)

  h.it("reports 'load' when the agent rejects the id", function()
    local s = Session:new("test")
    s.client.connect = function(_, cb)
      cb(nil)
    end
    s.client.load_session = function(_, _id, _cwd, _mcp, _opts, cb)
      cb(nil, { code = -32603, message = "Session not found" })
    end
    local got_stage
    s:connect_and_load("sess-1", nil, function(_, stage)
      got_stage = stage
    end)
    h.eq("load", got_stage)
  end)

  h.it("reports no stage on success", function()
    local s = Session:new("test")
    s.client.connect = function(_, cb)
      cb(nil)
    end
    s.client.load_session = function(_, _id, _cwd, _mcp, _opts, cb)
      cb({}, nil)
    end
    local got_err, got_stage = "unset", "unset"
    s:connect_and_load("sess-1", nil, function(err, stage)
      got_err, got_stage = err, stage
    end)
    h.is_nil(got_err)
    h.is_nil(got_stage)
  end)
end)
