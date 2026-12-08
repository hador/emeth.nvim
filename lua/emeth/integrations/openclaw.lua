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

---Hook openclaw behaviour into the ACP integration.
---@param session acp.Session
---@param view chat_ui.ChatView
---@return fun() cleanup
function M.setup(session, view)
  -- Record the handle→key binding once the session reaches its boundary (the
  -- session id is set by then). The index field is write-once (T5): later
  -- saves without it never clear it.
  local function on_boundary()
    local key = pending_key
    if not key or not session.session_id or session.session_id == "" then
      return
    end
    pending_key = nil
    Sessions.save({
      session_id = session.session_id,
      provider = "openclaw",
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

  return function()
    session:off("boundary", on_boundary)
    Commands.unregister("new-thread")
    fresh_pending = false
    pending_key = nil
  end
end

return M
