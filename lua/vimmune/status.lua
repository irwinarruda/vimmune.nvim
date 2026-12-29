-- One question, answered in one place: where does this plugin stand? The
-- shields in :Lazy, the hub and the update guard all read it from here.
local history = require("vimmune.history")
local lazy = require("vimmune.lazy")
local store = require("vimmune.store")

local M = {}

---@class vimmune.Status
---@field state vimmune.State
---@field label string
---@field icon string a glyph, or "spin" for the UI's spinner
---@field hl string
---@field go boolean the pending update may be installed
---@field busy boolean an audit or an install is on its way
---@field entry? table the verdict behind it, from history or vimmune.json

---@alias vimmune.State "queued"|"auditing"|"updating"|"passed"|"released"|"blocked"|"failed"|"unaudited"|"audited"|"malicious"|"quarantined"|"none"

M.updating = {} ---@type table<string, boolean>

local LOOK = {
  queued = { "wait", "VimmuneDim", "queued" },
  auditing = { "spin", "VimmuneInfo", "auditing" },
  updating = { "spin", "VimmuneInfo", "updating" },
  passed = { "ok", "VimmuneOk", "passed" },
  released = { "released", "VimmuneWarn", "released by you" },
  blocked = { "alert", "VimmuneError", "blocked" },
  failed = { "failed", "VimmuneWarn", "audit failed" },
  unaudited = { "open", "VimmuneWarn", "not audited" },
  audited = { "ok", "VimmuneOk", "passed" },
  malicious = { "alert", "VimmuneError", "malicious" },
  quarantined = { "alert", "VimmuneError", "quarantined" },
  none = { "open", "VimmuneDim", "not audited" },
}

---@param state vimmune.State
---@param entry? table
---@return vimmune.Status
local function status(state, entry)
  local look = LOOK[state]
  local icon = look[1]
  local label = look[3]
  if (state == "blocked" or state == "malicious") and entry and entry.risk then
    label = label .. " · " .. entry.risk
  end
  return {
    state = state,
    label = label,
    icon = icon == "spin" and icon or require("vimmune.config").options.ui.icons[icon],
    hl = look[2],
    go = state == "passed" or state == "released",
    busy = state == "queued" or state == "auditing" or state == "updating",
    entry = entry,
  }
end

-- Where a plugin's pending update stands
---@param u vimmune.Update
---@param data? table vimmune.json, when the caller already read it
---@return vimmune.Status
function M.update(u, data)
  data = data or store.read()
  if M.updating[u.name] then
    return status("updating")
  end
  local thread = require("vimmune.review").auditing(u.name, "update")
  if thread then
    return status(thread.status == "queued" and "queued" or "auditing")
  end
  if data.allowed[u.name] == u.to then
    return status("released")
  end
  local pin = data.pinned[u.name]
  if pin and pin.blocked == u.to then
    return status("blocked", pin)
  end
  local entry = history.find(u.name, u.to, u.from)
  if entry then
    return status(entry.verdict == "approve" and "passed" or "blocked", entry)
  end
  if require("vimmune.review").failed(u.name, "update", u.to) then
    return status("failed")
  end
  return status("unaudited")
end

-- Where the installed version stands
---@param name string
---@param data? table
---@return vimmune.Status
function M.package(name, data)
  data = data or store.read()
  if data.quarantined[name] then
    return status("quarantined", data.quarantined[name])
  end
  if M.updating[name] then
    return status("updating")
  end
  local p = lazy.installed[name]
  local thread = require("vimmune.review").auditing(name)
  -- an update installed without waiting is still under audit
  if thread and (thread.kind == "package" or p and thread.commit == p.commit) then
    return status(thread.status == "queued" and "queued" or "auditing")
  end
  local entry = p and p.commit and history.find(name, p.commit)
  local pin = data.pinned[name]
  if not entry and p and pin and pin.installed == p.commit then
    -- it went in while its audit ran, along with something newer
    return status("blocked", vim.tbl_extend("keep", { from = pin.commit }, pin))
  end
  if not entry then
    local failed = p and require("vimmune.review").failed(name, "package", p.commit)
    return status(failed and "failed" or "none")
  elseif entry.verdict == "approve" then
    return status("audited", entry)
  end
  if entry.kind == "package" then
    return status("malicious", entry)
  end
  -- an update that got in anyway: you released it, or did not wait
  return status(data.allowed[name] == p.commit and "released" or "blocked", entry)
end

-- The one status that matters most right now: a pending update's, or else the
-- installed version's
---@param name string
---@param data? table
---@return vimmune.Status
function M.of(name, data)
  local u = lazy.updates[name]
  return u and M.update(u, data) or M.package(name, data)
end

-- Tells the open views, and anyone listening to `User VimmuneStatus`
function M.changed()
  vim.api.nvim_exec_autocmds("User", { pattern = "VimmuneStatus", modeline = false })
end

return M
