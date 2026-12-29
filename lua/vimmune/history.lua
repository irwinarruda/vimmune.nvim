-- Every finished audit, one file each in Neovim's state folder. The first
-- line is a short summary and the second holds the whole thread, so listing
-- hundreds of audits only reads first lines, and two Neovims never fight over
-- a shared index.
--
-- The summaries double as vimmune's memory: `find` answers "was this commit
-- audited?", which is what the shields and the update guard ask.
local M = {}

local KEEP = 300
local OUTPUT = 4000 -- bytes of each tool output worth keeping

---@class vimmune.Entry
---@field id string
---@field name string plugin
---@field kind "update"|"package"
---@field from? string installed commit an update started from
---@field to? string the commit that was audited
---@field verdict? "approve"|"block"
---@field risk? string
---@field summary? string
---@field findings? table[]
---@field provider string
---@field model? string
---@field effort? string
---@field time integer
---@field cost? number

function M.dir()
  return vim.fn.stdpath("state") .. "/vimmune/history"
end

local cache ---@type {stamp: string, list: vimmune.Entry[], by_name: table<string, vimmune.Entry[]>}?

local function stamp()
  local stat = vim.uv.fs_stat(M.dir())
  return stat and (stat.mtime.sec .. "." .. stat.mtime.nsec) or "none"
end

local function decode(line)
  local ok, data = pcall(vim.json.decode, line or "", { luanil = { object = true, array = true } })
  return ok and type(data) == "table" and data or nil
end

local function load_all()
  local now = stamp()
  if cache and cache.stamp == now then
    return cache
  end
  local list, by_name = {}, {}
  for _, path in ipairs(vim.fn.glob(M.dir() .. "/*.json", true, true)) do
    local f = io.open(path, "r")
    if f then
      local entry = decode(f:read("*l"))
      f:close()
      if entry and entry.id and entry.name then
        list[#list + 1] = entry
      end
    end
  end
  table.sort(list, function(a, b)
    if a.time ~= b.time then
      return a.time > b.time
    end
    return a.id > b.id
  end)
  for _, e in ipairs(list) do
    by_name[e.name] = by_name[e.name] or {}
    table.insert(by_name[e.name], e)
  end
  cache = { stamp = now, list = list, by_name = by_name }
  return cache
end

-- Newest first
---@return vimmune.Entry[]
function M.list()
  return load_all().list
end

-- The newest verdict on a commit. An update's verdict only covers the step
-- between two commits, so with `from` it has to start at the same one. A whole
-- package was read from disk, where you may have edited it: that can hold an
-- update to the same commit, not clear it.
---@param name string
---@param commit string
---@param from? string
---@return vimmune.Entry?
function M.find(name, commit, from)
  for _, e in ipairs(load_all().by_name[name] or {}) do
    if e.verdict and e.to == commit and (not from or e.from == from or e.kind == "package" and e.verdict == "block") then
      return e
    end
  end
end

local function path(id)
  return M.dir() .. "/" .. id .. ".json"
end

---@param entry vimmune.Entry
---@param body table
function M.save(entry, body)
  vim.fn.mkdir(M.dir(), "p")
  local tmp = path(entry.id) .. ".tmp"
  local f = assert(io.open(tmp, "w"))
  f:write(vim.json.encode(entry), "\n", vim.json.encode(body), "\n")
  f:close()
  assert(vim.uv.fs_rename(tmp, path(entry.id)))
  cache = nil
  local list = M.list()
  for i = #list, KEEP + 1, -1 do
    os.remove(path(list[i].id))
    cache = nil
  end
end

---@param id string
---@return vimmune.Entry? entry, table? body
function M.load(id)
  local f = io.open(path(id), "r")
  if not f then
    return nil
  end
  local entry, body = decode(f:read("*l")), decode(f:read("*l"))
  f:close()
  return entry, body
end

-- A thread as history keeps it
---@param thread vimmune.Thread
function M.record(thread)
  local v, u = thread.verdict, thread.update
  local items = {}
  for _, item in ipairs(thread.items) do
    items[#items + 1] = {
      id = item.id,
      kind = item.kind,
      title = item.title,
      detail = item.detail,
      text = item.text,
      output = item.output and item.output:sub(1, OUTPUT) or nil,
      status = item.status == "running" and "failed" or item.status,
      level = item.level,
      elapsed = item.ended and (item.ended - item.started) or nil,
    }
  end
  M.save({
    id = thread.id,
    name = thread.name,
    kind = thread.kind,
    from = u and u.from or nil,
    to = thread.commit,
    verdict = v and v.verdict or nil,
    risk = v and v.risk or nil,
    summary = v and v.summary or nil,
    findings = v and #v.findings > 0 and v.findings or nil,
    provider = thread.provider,
    model = thread.model,
    effort = thread.options and thread.options.effort or nil,
    time = thread.time,
    cost = thread.cost,
  }, {
    items = items,
    ws = thread.ws, -- shortens paths, and follow-ups reuse it while it exists
    usage = thread.usage,
    status = thread.status,
    signals = thread.signals,
    commits = u and u.commits or nil,
    adds = u and u.adds or nil,
    dels = u and u.dels or nil,
  })
end

return M
