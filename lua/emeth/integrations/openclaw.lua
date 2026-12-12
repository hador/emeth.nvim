--- openclaw integration extension.
---
--- The OpenClaw Gateway identifies sessions by *keys* (`agent:<agent>:<slug>`),
--- while ACP `session/new` hands back an opaque in-memory handle. This module
--- proposes a deterministic per-project key on `session/new` (via `_meta`'s
--- `sessionKey`), records the handle→key binding in the session index at the
--- first boundary, and offers `/new-thread` to start a deliberately unique
--- key in the same project.
---
--- There are no local artifacts: the Gateway holds the history and `session/load`
--- decides resumability, so the store is `always_valid` (no `transcript_path`).
--- There is deliberately no rewind surface (design D3 — omission is the
--- mechanism).
---
--- Mid-run steering (T-Q4b phase 1): this module registers
--- `integration.set_steering` unconditionally — `session/steer` → the
--- sidecar's `chat.send {queueMode:"steer"}` custody ack, rendered "queued"
--- (kiro-style honesty: ack = custody, not consumption), with the
--- no-active-run refusal mapped to "promptRequired" so core resends as a
--- normal prompt it owns. Steering is advertised to every backend, not gated
--- on the sidecar's initialize `_meta.openclaw.steering` advertisement: a
--- backend that can't steer (e.g. the legacy `openclaw acp` bridge) simply
--- fails the request — the error rides through to the user, worst case
--- nothing happens.

local Commands = require("emeth.commands")
local Sessions = require("emeth.sessions")

---@class emeth.Openclaw
local M = {}

-- Seam state (module-local; cleared by the setup cleanup):
--   fresh_pending — set by /new-thread, consumed by the next build_session_meta.
--   pending_key   — the key proposed by the latest `session/new`, consumed by
--                   the boundary listener that records the handle→key binding.
local fresh_pending = false
local pending_key = nil
local suffix_counter = 0

---Short random token for fresh-thread keys. `os.time` alone would collide
---across processes within the same second; the counter and the uv nanosecond
---clock disambiguate.
---@return string
local function random_token()
  suffix_counter = suffix_counter + 1
  local seed = ("%s:%d:%s"):format(os.time(), suffix_counter, tostring(vim.uv.hrtime()))
  return vim.fn.sha256(seed):sub(1, 8)
end

---Keep only characters the Gateway key class allows: [A-Za-z0-9._-].
---@param s string
---@return string
local function sanitize(s)
  return (s:gsub("[^%a%d%.%-]", "-"))
end

---Deterministic per-project slug: sanitized cwd basename plus a short hash of
---the full path, so two checkouts sharing a basename still get distinct keys.
---@param cwd string
---@return string
local function project_slug(cwd)
  local base = vim.fn.fnamemodify(cwd, ":t")
  if base == "" then
    base = "root" -- cwd is the filesystem root ("/")
  end
  return ("%s-%s"):format(sanitize(base), vim.fn.sha256(cwd):sub(1, 6))
end

---Extract the agent segment from a Gateway session key (`agent:<name>:...`).
---Thread-suffixed keys (`agent:<name>:<slug>-<token>`) match the same way; a
---non-key string (an ACP handle, an incognito id, ...) yields nil.
---@param key unknown
---@return string|nil
local function agent_from_key(key)
  if type(key) ~= "string" then
    return nil
  end
  local agent = key:match("^agent:([^:]+):")
  if type(agent) == "string" and agent ~= "" then
    return agent
  end
  return nil
end

---The Gateway holds the session history; nothing local can go stale, and
---`session/load` decides resumability, so every entry stays valid (T7).
---`transcript_path` returns nil for every entry -- the class's own way of
---saying "the entry can't have one" -- which keeps `validity.transcript_path`
---and `transcript_size` nil-safe; omitting the field would crash them.
---@type emeth.SessionStore
M.session_store = {
  transcript_path = function()
    return nil
  end,
  always_valid = true,
}

---Build the `session/new` `_meta` payload.
---
---`kind == "new"` proposes this project's durable key `agent:<agent>:<slug>`
---— or a one-shot unique variant when /new-thread armed the fresh flag — so
---the Gateway reattaches to the project's existing session instead of
---orphaning it. The key is a plain string the bridge passes through verbatim
---(§2.4); it always starts with `agent:`, so it can never collide with the
---bridge's reserved `incognito-` prefix.
---
---`kind == "load"` proposes nothing — and clears any stale proposal, so a
---failed `session/new` can't bind its key to a later load.
---@param emeth_config table
---@param kind? "new"|"load"
---@return table|nil
function M.build_session_meta(emeth_config, kind)
  if kind == "load" then
    pending_key = nil
    return nil
  end
  local agent = emeth_config and emeth_config.openclaw and emeth_config.openclaw.agent
  if type(agent) ~= "string" or agent == "" then
    agent = "main"
  end
  local cwd = vim.fn.getcwd()
  local key
  if fresh_pending then
    fresh_pending = false
    key = ("agent:%s:%s-%s"):format(agent, project_slug(cwd), random_token())
  else
    key = ("agent:%s:%s"):format(agent, project_slug(cwd))
  end
  pending_key = key
  return { sessionKey = key }
end

---Winbar left-segment parts: the agent name and the thinking level, both
---displayed bare. Consulted by the integration's `compose_left` through the
---optional `winbar_parts` hook, so it must stay side-effect-free and cheap
---(it runs on every left-segment refresh).
---
---Agent — first available of:
---  1. `pending_key`: the key the latest `session/new` proposed (not consumed
---     here; the boundary listener owns it);
---  2. `session.session_id` when it is itself a Gateway key;
---  3. the index entry's `agent_session_id` (same key shape);
---  4. `config.openclaw.agent`, defaulting to `"main"`.
---
---Thinking — the `thought_level` config option's current value first, else
---`session.extensions.mode_id` (the bridge's `modes.currentModeId`, recorded
---from every new/load response). The option goes first because a change made
---through emeth's own picker lands in its `currentValue` immediately (the
---`set_config_option` response carries it), while the modes channel only
---refreshes on the next new/load — the bridge does not push mode changes
---while idle. Any source missing ⇒ that part is omitted; the agent part
---always resolves (source 4), the thinking part only when known.
---@param session acp.Session
---@return string[]
function M.winbar_parts(session)
  local parts = {}

  -- Agent: proposed key → key-shaped session id → index entry → config.
  local agent = agent_from_key(pending_key)
  if not agent and type(session.session_id) == "string" and session.session_id ~= "" then
    agent = agent_from_key(session.session_id)
    if not agent then
      local entry = Sessions.get(session.session_id)
      if entry then
        agent = agent_from_key(entry.agent_session_id)
      end
    end
  end
  if not agent then
    local cfg = require("emeth").config
    agent = cfg and cfg.openclaw and cfg.openclaw.agent
    if type(agent) ~= "string" or agent == "" then
      agent = "main"
    end
  end
  parts[#parts + 1] = agent

  -- Thinking level: the thought_level option first (the live surface — a
  -- picker change updates its currentValue at once, while mode_id only
  -- refreshes on the next new/load), mode_id as the fallback.
  local exts = session.extensions or {}
  local option = exts.config_options and exts.config_options.thought_level
  local thinking = option and option.currentValue
  if type(thinking) ~= "string" or thinking == "" then
    thinking = exts.mode_id
  end
  if type(thinking) == "string" and thinking ~= "" then
    parts[#parts + 1] = thinking
  end

  return parts
end

-- ── Tool-call title transform + subagent attribution lift ───────
-- The bridge's `formatToolTitle` fills `tool_call.title` with an argument
-- dump -- `<tool>: <key>: <value>, ...`, every value truncated to 100
-- characters with a literal `...` -- and never re-sends a title on
-- `tool_call_update`. The generic renderer assumes the title is the
-- invocation verbatim (true for claude-code, where the shell tool hands the
-- whole command as its title), so a dump prints its truncated command twice
-- on the header row and a third time in the expanded body.
--
-- The repair lives here, not in the renderer: reduce a dump to its tool-name
-- portion and the generic card reads `<icon> <tool>: <param>` -- the param
-- at full length from `rawInput`, the complete invocation fenced in the
-- body. Titles that don't open with the dump shape pass through untouched,
-- so a future bridge that sends real titles degrades to today's behavior,
-- never worse. A good title of the form `Word: rest` is still reduced to
-- `Word`; the call's args reach the card through `rawInput` either way.
--
-- The transform seam runs on every update the integration consumes --
-- replayed history included -- before handler dispatch, so auto-expand
-- rules (openclaw defines none today) would see the normalized title too.
--
-- The second lift: a child subagent's tool calls arrive tagged
-- `_meta.openclaw.parentToolCallId` -- the `toolCallId` of the tool call that
-- spawned it. Lifted onto the generic `parent_tool_call_id` the dispatcher
-- nests on (namespace-agnostic there), mirroring the claudeCode seam in
-- claude-code.lua. Malformed meta is ignored -- the call then stays top
-- level, never hidden under nothing.
---@param update table
local function transform_update(update)
  if type(update) ~= "table" then
    return
  end
  local session_update = update.sessionUpdate
  -- Only tool cards carry a title; `tool_call_update` is covered too so a
  -- bridge that ever re-sends a title there can't reintroduce the dump
  -- through the merge path (a title overwrites the item's name there).
  if session_update ~= "tool_call" and session_update ~= "tool_call_update" then
    return
  end
  local meta = type(update._meta) == "table" and update._meta.openclaw or nil
  if type(meta) == "table" then
    local parent_tool_call_id = meta.parentToolCallId
    if type(parent_tool_call_id) == "string" and parent_tool_call_id ~= "" then
      update.parent_tool_call_id = parent_tool_call_id
    end
  end
  local title = update.title
  if type(title) ~= "string" or title == "" then
    return
  end
  -- The bridge separates the tool name from the dump with exactly ": ", and
  -- tool names are identifier-shaped; a title that doesn't open that way is
  -- not a dump and stays as-is.
  local name = title:match("^([%w_%-]+): ")
  if name then
    update.title = name
  end
end

-- Exposed for testing.
M._transform_update = transform_update

---Hook openclaw behaviour into the ACP integration.
---@param session acp.Session
---@param view chat_ui.ChatView
---@return fun() cleanup
function M.setup(session, view)
  -- Record the handle→key binding once the session reaches its boundary (the
  -- session id is set by then). The index field is write-once (T5): later
  -- saves without it never clear it. The provider is the session's OWN name,
  -- not a hardcoded "openclaw": this module can be aliased to another
  -- provider via `acp.providers[<name>].integration = "openclaw"`, and the
  -- entry must carry the provider the session actually runs under, or resume
  -- and the unloadable predicate would consult the wrong entry. For the
  -- bundled openclaw provider the two are the same string.
  local function on_boundary()
    local key = pending_key
    if not key or not session.session_id or session.session_id == "" then
      return
    end
    pending_key = nil
    Sessions.save({
      session_id = session.session_id,
      provider = session.provider_name,
      cwd = session.cwd or vim.fn.getcwd(),
      agent_session_id = key,
    })
  end
  session:on("boundary", on_boundary)

  -- `/new-thread` starts a deliberately unique Gateway session in this project
  -- instead of reattaching to the durable one. Registered as a builtin so the
  -- generic available_commands_update refresh (which clears acp-source
  -- commands) can't wipe it; removed on cleanup.
  Commands.register("new-thread", {
    desc = "Start a fresh OpenClaw thread in this project",
    source = "builtin",
    immediate = true,
    execute = function()
      fresh_pending = true
      if view.integration and view.integration.new_session then
        view.integration.new_session()
      end
    end,
  })

  -- Tool-call titles arrive as the bridge's argument dump; normalize them to
  -- the tool name so the generic renderer's cards read cleanly (see above).
  if view.integration and view.integration.set_transform_update then
    view.integration.set_transform_update(transform_update)
  end

  -- ── Steering (T-Q4b phase 1) ──────────────────────────────────
  -- The sidecar exposes `session/steer`: it maps to the Gateway's
  -- `chat.send {queueMode:"steer"}` against the bound session and returns the
  -- input's custody ack immediately (ack = acceptance, not consumption). Two
  -- structural outcomes, no invented wire semantics:
  --   { steered: true, runId }        a run was active; the input is in Gateway
  --                                  custody (injected into it, or queued behind
  --                                  it) → "queued": the honest kiro-style
  --                                  rendering — consumption is NOT confirmed at
  --                                  ack time, so the message stays "queued"
  --                                  until a steer lifecycle event flips it (the
  --                                  sidecar grows receipt events later).
  --   { steered: false, activeRun: false }
  --                                  no run was active: the sidecar did NOT send
  --                                  (a send would start a turn the client must
  --                                  then resend = duplicate) → "promptRequired"
  --                                  → core resends it as a normal prompt it owns.
  -- Support is advertised unconditionally (owner's call, T-Q4c): gating on
  -- the initialize advertisement would only serve the one non-public shape
  -- (our shim). A backend that can't steer (the legacy `openclaw acp`
  -- bridge: `session/steer` is an unknown method) simply fails the request —
  -- the error rides through `cb(nil, err)` and core renders it. Worst case:
  -- nothing happens.
  if view.integration and view.integration.set_steering then
    view.integration.set_steering({
      supported = true,
      steer = function(prompt, text, cb)
        -- Phase-1 parity with kiro: the sidecar's prompt lane is text-first;
        -- fold any @-attached resource_link paths into the message text.
        local message = text or ""
        local files = {}
        for _, item in ipairs(prompt or {}) do
          if item.type == "resource_link" and type(item.uri) == "string" then
            files[#files + 1] = (item.uri:gsub("^file://", ""))
          end
        end
        if #files > 0 then
          message = message .. "\n\nAttached files:\n" .. table.concat(files, "\n")
        end
        session:request("session/steer", {
          sessionId = session.session_id,
          message = message,
        }, function(result, err)
          if err then
            cb(nil, err)
            return
          end
          if type(result) ~= "table" then
            cb(nil, "malformed session/steer reply: expected an object")
            return
          end
          if result.steered == true then
            -- Custody ack: accepted into the running turn / its queue, not yet
            -- consumed. `runId` is the input's public identity (message id).
            cb("queued", nil, { message_id = type(result.runId) == "string" and result.runId or nil })
          elseif result.activeRun == false then
            -- No run was active and the sidecar sent nothing: core resends.
            cb("promptRequired")
          else
            cb(nil, "session/steer returned an unexpected reply")
          end
        end)
      end,
    })
  end

  return function()
    session:off("boundary", on_boundary)
    Commands.unregister("new-thread")
    if view.integration and view.integration.set_transform_update then
      view.integration.set_transform_update(nil)
    end
    if view.integration and view.integration.set_steering then
      view.integration.set_steering(nil)
    end
    fresh_pending = false
    pending_key = nil
  end
end

return M
