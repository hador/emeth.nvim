--- Shared mode renderer for provider extensions that carry modes.
---
--- `format_mode` is a documented hook for any provider, and more than one
--- bundled provider already renders its modes through the same shape — a
--- MODE_INFO table plus this renderer. The logic lives here once instead of
--- being copied per provider (T30/F2); the provider knowledge stays in the
--- provider: each provider owns its own MODE_INFO table and calls into this
--- with it. Nothing here knows any specific agent.
---
--- This is a shared helper, not a provider extension: it exports no `setup`.

local M = {}

--- Render a mode description for the winbar from a provider's MODE_INFO table.
---
--- An unknown id falls back to a hint badge of the raw id — the mode exists
--- even though this build hasn't seen it. Entries flagged `normal` (the
--- provider's default mode) get a badge only, no bottom-bar tag, so the tag
--- slot stays reserved for modes worth calling out.
---@param info table<string, { label: string, kind?: string, normal?: boolean }>
---@param mode_id string|nil
---@return { badge?: string, tag?: string, tag_kind?: string }|nil
function M.from_table(info, mode_id)
  if not mode_id or mode_id == "" then
    return nil
  end
  local entry = info[mode_id]
  if not entry then
    return { badge = "⚙ " .. mode_id, tag = mode_id, tag_kind = "hint" }
  end
  if entry.normal then
    return { badge = "⚙ " .. entry.label } -- no bottom-bar tag for normal modes
  end
  return { badge = "⚙ " .. entry.label, tag = entry.label, tag_kind = entry.kind }
end

return M
