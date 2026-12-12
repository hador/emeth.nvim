--- Tests for the openclaw integration's steering seam (T-Q4b phase 1).
---
--- The integration registers `set_steering` unconditionally (owner's call,
--- T-Q4c: no initialize-advertisement gate) and maps the sidecar's two
--- structural outcomes:
---   { steered: true, runId }          → "queued" (custody ack — consumption
---                                       is NOT confirmed at ack time, so the
---                                       honest kiro-style rendering stays;
---                                       no resend);
---   { steered: false, activeRun: false } → "promptRequired" (the sidecar sent
---                                       NOTHING in the idle case, so core's
---                                       resend is the only delivery — exactly
---                                       once; the busy/idle race probe).
--- A backend that can't steer (the legacy `openclaw acp` bridge: no
--- `session/steer`) simply fails the request — the method-not-found error
--- surfaces through the error callback with no resend (worst case: nothing
--- happens). Pinned below.

local h = require("tests.helpers")
local H = require("tests.acp_harness")

-- The harness registers a "test" provider; add the sidecar-backed one (the
-- owner's `openclaw_follow` shape: an `integration` alias to this module).
require("emeth.acp").config.providers["openclaw_follow"] = {
  command = "echo",
  args = {},
  integration = "openclaw",
}

local restore_harness = H.install()

local Session = require("emeth.acp.session")
local Acp = require("emeth.integrations.acp")

h.describe("openclaw integration: steering seam", function()
  --- A ready openclaw_follow session wired to a fresh mock view + integration.
  --- opts.advertises_steering (default true) seeds the initialize `_meta` the
  --- sidecar sends — no longer consulted by the integration (steering is
  --- unconditional), but it keeps the "non-advertising backend" scenario
  --- honest; the request/prompt transports are captured, not spawned.
  local function make_setup(opts)
    opts = opts or {}
    local session = Session:new("openclaw_follow")
    session._state = "ready"
    session.session_id = "agent:main:followed-1"
    if opts.advertises_steering ~= false then
      session.client.agent_meta = { openclaw = { steering = { supported = true } } }
    end
    local view = H.make_view()
    -- A dedicated scratch buffer for the input lane (the harness default is
    -- buffer 0 — whatever the current window holds — which earlier suite files
    -- may have left on a nomodifiable ChatView buffer; the refuse path's
    -- restore_input writes there). A hermetic scratch keeps this file
    -- order-independent.
    view.input_buf = vim.api.nvim_create_buf(false, true)
    local integration = Acp.setup_integration(view, session)
    local steers = {} ---@type { method: string, params: table, cb: fun(result: table|nil, err: table|nil) }[]
    local prompts = {} ---@type table[][]
    session.client.request = function(_, method, params, cb)
      steers[#steers + 1] = { method = method, params = params, cb = cb }
    end
    session.client.send_prompt = function(_, _sid, prompt, _cb)
      prompts[#prompts + 1] = prompt
    end
    return session, view, integration, steers, prompts
  end

  ---Capture vim.notify for the duration of fn; returns the captured messages.
  local function with_notify_capture(fn)
    local notices = {}
    local orig = vim.notify
    vim.notify = function(msg, _level, _opts)
      notices[#notices + 1] = tostring(msg)
    end
    local ok, err = pcall(fn)
    vim.notify = orig
    if not ok then
      error(err)
    end
    return notices
  end

  h.it("steers a mid-run submit through session/steer and renders it queued", function()
    local _, view, _, steers, prompts = make_setup()
    view.on_submit("first")
    h.eq(1, #prompts, "the first submit starts a normal turn")
    view.on_submit("actually use tabs")
    h.eq(1, #steers, "the mid-run submit steers instead of refusing")
    h.eq("session/steer", steers[1].method)
    h.eq("agent:main:followed-1", steers[1].params.sessionId)
    h.eq("actually use tabs", steers[1].params.message)
    h.eq(1, #prompts, "no second turn is started while steering")
    -- The sidecar's custody ack → "queued": consumption is not confirmed at
    -- ack time, and the ack must NOT trigger a resend.
    steers[1].cb({ steered = true, activeRun = true, runId = "run-9", status = "in_flight" }, nil)
    vim.wait(20)
    local last = view.messages[#view.messages]
    h.eq("user", last.role)
    h.eq("actually use tabs", last:text())
    h.eq("queued", last.metadata.steer_state)
    h.eq("run-9", last.metadata.steer_message_id, "the input's runId rides as the message id")
    h.eq(1, #prompts, "the custody ack must NOT trigger a resend")
  end)

  h.it("the no-active-run refusal maps to promptRequired and core resends once", function()
    -- The busy/idle race probe (idle side): the turn ended before the send
    -- landed; the sidecar refused WITHOUT sending, so the resend is the only
    -- delivery — exactly once, as a normal prompt core owns.
    local _, view, _, steers, prompts = make_setup()
    view.on_submit("first")
    view.on_submit("race candidate")
    h.eq(1, #steers)
    steers[1].cb({ steered = false, activeRun = false }, nil)
    vim.wait(20)
    h.eq(2, #prompts, "the refused steer is resent as its own turn")
    local resent = prompts[2]
    h.eq("race candidate", resent[#resent].text)
  end)

  h.it("a steer error surfaces in the transcript and sends nothing else", function()
    local _, view, _, steers, prompts = make_setup()
    view.on_submit("first")
    view.on_submit("steered")
    steers[1].cb(nil, { code = -32601, message = "Method not found: session/steer" })
    vim.wait(20)
    local last = view.messages[#view.messages]
    h.is_true(last:text():find("Method not found", 1, true) ~= nil, last and last:text())
    h.eq(1, #prompts, "an errored steer is not resent")
  end)

  h.it("folds @-attached resource links into the steer message (kiro parity)", function()
    local path = vim.fn.tempname() .. ".txt"
    local f = io.open(path, "w")
    f:write("content\n")
    f:close()
    local _, view, _, steers = make_setup()
    view.on_submit("first")
    view.on_submit("look at @" .. path)
    h.eq(1, #steers)
    local message = steers[1].params.message
    h.is_true(message:find("Attached files:", 1, true) ~= nil, message)
    h.is_true(message:find(path, 1, true) ~= nil, message)
    os.remove(path)
  end)

  h.it("steering is offered unconditionally: a non-advertising backend's error surfaces with no resend", function()
    -- Owner's call (T-Q4c): `supported` is unconditional — no initialize-
    -- advertisement gate. A backend that can't steer (the legacy
    -- `openclaw acp` bridge: `session/steer` is an unknown method) simply
    -- fails the request; the error rides through cb(nil, err) and core
    -- renders it. Worst case: nothing happens — no duplicate delivery.
    local _, view, _, steers, prompts = make_setup({ advertises_steering = false })
    view.on_submit("first")
    local notices = with_notify_capture(function()
      view.on_submit("second")
    end)
    h.eq(1, #steers, "steering is offered even without the advertisement")
    h.eq("session/steer", steers[1].method)
    h.eq(1, #prompts, "the steer attempt does not start a turn either")
    h.is_true(
      not vim.tbl_contains(notices, "[emeth] Session not ready"),
      "the pre-fix refuse notice is gone: " .. vim.inspect(notices)
    )
    -- The backend answers the unknown method with a JSON-RPC error: it rides
    -- through the error callback and surfaces in the transcript as an error.
    steers[1].cb(nil, { code = -32601, message = "Method not found: session/steer" })
    vim.wait(20)
    local last = view.messages[#view.messages]
    h.is_true(last:text():find("Method not found", 1, true) ~= nil, last and last:text())
    h.eq(1, #prompts, "an errored steer is not resent")
    -- The submit's user message stays in the transcript (core adds it at
    -- submit time, before the steer fires): nothing is lost, nothing is
    -- duplicated.
    h.is_true(
      vim.tbl_contains(
        vim.tbl_map(function(m)
          return m:text()
        end, view.messages),
        "second"
      ),
      "the submitted message remains in the transcript"
    )
  end)

  h.it("sends a normal prompt when idle even though steering is supported", function()
    local _, view, _, steers, prompts = make_setup()
    view.on_submit("only")
    h.eq(0, #steers, "an idle submit is a normal prompt, not a steer")
    h.eq(1, #prompts)
  end)
end)

restore_harness()
