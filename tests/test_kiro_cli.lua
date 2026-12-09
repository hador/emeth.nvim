local h = require("tests.helpers")
local Kiro = require("emeth.integrations.kiro-cli")
local transform = Kiro._transform_update

-- ── build_session_meta ──────────────────────────────────────────

h.describe("kiro-cli build_session_meta", function()
  h.it("sends the configured mode as _meta.kiro.modeId on a new session", function()
    local meta = Kiro.build_session_meta({ kiro_cli = { mode = "my-agent" } }, "new")
    h.eq("my-agent", meta.kiro.modeId)
  end)

  h.it("does not set a default mode when resuming (load keeps its own)", function()
    local meta = Kiro.build_session_meta({ kiro_cli = { mode = "x" } }, "load")
    h.is_nil(meta)
  end)

  h.it("returns nil when no mode is configured", function()
    h.is_nil(Kiro.build_session_meta({ kiro_cli = {} }, "new"))
    h.is_nil(Kiro.build_session_meta({}, "new"))
    h.is_nil(Kiro.build_session_meta({ kiro_cli = { mode = "" } }, "new"))
  end)
end)

-- ── transform_update ────────────────────────────────────────────
-- Normalises kiro's `_meta.kiro` onto the generic fields the core integration
-- understands, and drops the empty replay boundary chunk. Verified against the
-- shapes kiro-cli 2.31.1 emits on the wire.

h.describe("kiro-cli transform_update", function()
  h.it("lifts failureReason onto the generic field", function()
    local u = { sessionUpdate = "tool_call_update", status = "failed", _meta = { kiro = { failureReason = "denied" } } }
    transform(u)
    h.eq("denied", u.failure_reason)
  end)

  h.it("marks replayed updates", function()
    local u = { sessionUpdate = "agent_message_chunk", _meta = { kiro = { replay = true } } }
    transform(u)
    h.eq(true, u.replay)
  end)

  h.it("lifts the agent message id onto a generic field (for rewind targeting)", function()
    local u = {
      sessionUpdate = "user_message_chunk",
      content = { type = "text", text = "hi" },
      _meta = { kiro = { replay = true, messageId = "msg-7" } },
    }
    transform(u)
    h.eq("msg-7", u.provider_message_id)
  end)

  h.it("never points an agent-subtask tool at itself", function()
    local u = {
      sessionUpdate = "tool_call",
      toolCallId = "subtask-1",
      _meta = { kiro = { kind = "agent-subtask", agentSubtaskId = "subtask-1" } },
    }
    transform(u)
    h.is_nil(u.parent_tool_call_id)
  end)

  h.it("nests a child tool call under its subtask", function()
    local u = {
      sessionUpdate = "tool_call",
      toolCallId = "call-9",
      _meta = { kiro = { agentSubtaskId = "subtask-1" } },
    }
    transform(u)
    h.eq("subtask-1", u.parent_tool_call_id)
  end)

  h.it("drops the empty replay boundary user_message_chunk", function()
    local empty = { sessionUpdate = "user_message_chunk", _meta = { kiro = { replay = true } } }
    h.eq(false, transform(empty), "a content-less user chunk is dropped")
    local blank = { sessionUpdate = "user_message_chunk", content = { type = "text", text = "" } }
    h.eq(false, transform(blank))
  end)

  h.it("keeps a real replayed user message", function()
    local u = {
      sessionUpdate = "user_message_chunk",
      content = { type = "text", text = "hello" },
      _meta = { kiro = { replay = true } },
    }
    h.is_nil(transform(u), "a real user message is not dropped")
    h.eq(true, u.replay)
  end)

  h.it("is inert on updates with no kiro meta", function()
    local u = { sessionUpdate = "tool_call", toolCallId = "t" }
    h.is_nil(transform(u))
    h.is_nil(u.failure_reason)
    h.is_nil(u.replay)
  end)
end)

h.describe("kiro-cli session_store", function()
  local store = Kiro.session_store

  h.it("names the transcript sessions/cli/<id>.jsonl under ~/.kiro, whatever the cwd", function()
    local saved = vim.env.KIRO_HOME
    vim.env.KIRO_HOME = nil
    local got = store.transcript_path({ cwd = "/anywhere", session_id = "u-1" }, "/home/me")
    vim.env.KIRO_HOME = saved
    h.eq("/home/me/.kiro/sessions/cli/u-1.jsonl", got)
  end)

  h.it("honours $KIRO_HOME", function()
    local saved = vim.env.KIRO_HOME
    vim.env.KIRO_HOME = "/opt/kiro"
    local got = store.transcript_path({ session_id = "u-1" }, "/home/me")
    vim.env.KIRO_HOME = saved
    h.eq("/opt/kiro/sessions/cli/u-1.jsonl", got)
  end)

  h.it("has no staleness rule (kiro sweeps by disk budget, not age)", function()
    h.is_nil(store.is_stale)
  end)
end)

-- ── Integration level: summarization_* kinds drive the winbar ────
-- The first integration-level test in this file: a real integration wired to a
-- kiro-cli session, with the summarization events emitted on the wire. The
-- provider reports compaction through `view.integration.set_compacting`; the
-- machine owns the winbar state.

local H = require("tests.acp_harness")
local Session = require("emeth.acp.session")
local Acp = require("emeth.integrations.acp")
local Winbar = H.winbar()

-- The harness registers a "test" provider; add the one under test.
require("emeth.acp").config.providers["kiro-cli"] = { command = "echo", args = {} }

local restore_harness = H.install()

h.describe("kiro-cli summarization events", function()
  ---A ready kiro-cli session wired to a fresh mock view + integration.
  local function make_kiro_setup()
    local session = Session:new("kiro-cli")
    session._state = "ready"
    session.session_id = "sess-1"
    local view = H.make_view()
    local integration = Acp.setup_integration(view, session)
    return session, view, integration
  end

  ---Record every Winbar.set_state call; returns the list and an undo.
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

  ---Emit a `_meta.kiro.kind` session_info_update on the wire.
  local function summarization(session, kind, extra)
    local meta = { kind = kind }
    for k, v in pairs(extra or {}) do
      meta[k] = v
    end
    session:_emit("update", { sessionUpdate = "session_info_update", _meta = { kiro = meta } })
  end

  h.it("summarization_started reports compacting to the machine", function()
    local session = make_kiro_setup()
    local states, undo = spy_state()
    summarization(session, "summarization_started")
    H.flush()
    undo()
    h.eq({ "compacting" }, states)
  end)

  h.it("summarization_completed restores the previous state and posts the summary", function()
    local session, view = make_kiro_setup()
    local states, undo = spy_state()
    summarization(session, "summarization_started")
    H.flush()
    summarization(session, "summarization_completed", { conversationSummary = "Context compressed." })
    H.flush()
    undo()
    h.eq({ "compacting", "ready" }, states)
    local last = view.messages[#view.messages]
    h.is_true(last and last:text():find("Context compressed.", 1, true) ~= nil, "the summary notice posts")
  end)

  h.it("summarization_failed restores ready and posts the error notice", function()
    local session, view = make_kiro_setup()
    local states, undo = spy_state()
    summarization(session, "summarization_started")
    H.flush()
    summarization(session, "summarization_failed", { error = "quota" })
    H.flush()
    undo()
    h.eq({ "compacting", "ready" }, states)
    local last = view.messages[#view.messages]
    h.is_true(last and last:text():find("Compaction failed: quota", 1, true) ~= nil, last and last:text())
  end)
end)

restore_harness()
