-- The security file, vimmune.json. It sits next to lazy-lock.json so it is
-- versioned with the config, and it holds three lists:
--   pinned       updates that failed an audit; lazy keeps the plugin where it is
--   quarantined  packages whose installed code failed a deep scan; lazy disables them
--   allowed      blocked commits you released by hand, so they are not blocked again
--
-- This module only uses vim.* APIs: vimmune.spec loads it by path while lazy
-- parses specs, before vimmune itself is loaded.
local M = {}

function M.path()
  return vim.g.vimmune_lockfile or (vim.fn.stdpath("config") .. "/vimmune.json")
end

local function empty()
  return { pinned = {}, quarantined = {}, allowed = {} }
end

---@return {pinned: table<string, table>, quarantined: table<string, table>, allowed: table<string, string>}
function M.read()
  local f = io.open(M.path(), "r")
  if not f then
    return empty()
  end
  local text = f:read("*a")
  f:close()
  local ok, data = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  if not ok or type(data) ~= "table" then
    return empty()
  end
  data.pinned = data.pinned or {}
  data.quarantined = data.quarantined or {}
  data.allowed = data.allowed or {}
  return data
end

-- JSON with sorted keys and two-space indents, so the file diffs cleanly in git
local function encode(value, indent)
  local t = type(value)
  if t ~= "table" then
    return vim.json.encode(value)
  end
  local pad = string.rep("  ", indent + 1)
  local parts = {}
  if vim.islist(value) and #value > 0 then
    for _, v in ipairs(value) do
      parts[#parts + 1] = pad .. encode(v, indent + 1)
    end
    return "[\n" .. table.concat(parts, ",\n") .. "\n" .. string.rep("  ", indent) .. "]"
  end
  local keys = vim.tbl_keys(value)
  if #keys == 0 then
    return "{}"
  end
  table.sort(keys)
  for _, k in ipairs(keys) do
    parts[#parts + 1] = pad .. vim.json.encode(tostring(k)) .. ": " .. encode(value[k], indent + 1)
  end
  return "{\n" .. table.concat(parts, ",\n") .. "\n" .. string.rep("  ", indent) .. "}"
end

M.encode = encode

function M.write(data)
  local path = M.path()
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "w"))
  f:write(encode(data, 0), "\n")
  f:close()
end

---@param fn fun(data: table)
function M.update(fn)
  local data = M.read()
  fn(data)
  M.write(data)
  return data
end

return M
