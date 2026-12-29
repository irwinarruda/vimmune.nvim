-- The review workspace: a folder in Neovim's cache that one reviewer works in.
-- An update gets its diff and a snapshot of the new commit; a whole package
-- gets an inventory of what is on disk. The reviewer can read these and
-- nothing it reads can change your plugins.
local git = require("vimmune.git")
local heuristics = require("vimmune.heuristics")

local M = {}

local KEEP = 20

function M.root()
  return vim.fn.stdpath("cache") .. "/vimmune"
end

---@param id string
---@param in_use table<string, boolean> workspaces of audits still running
function M.create(id, in_use)
  local root = M.root()
  vim.fn.mkdir(root, "p")
  local dirs = vim.fn.glob(root .. "/*", true, true)
  table.sort(dirs)
  for i = 1, #dirs - KEEP + 1 do
    if not in_use[dirs[i]] then
      vim.fn.delete(dirs[i], "rf")
    end
  end
  local dir = root .. "/" .. id
  vim.fn.mkdir(dir, "p")
  return dir
end

local function write(path, text)
  local f = assert(io.open(path, "w"))
  f:write(text)
  f:close()
end

-- Fills in what the reviewer and the UI need about one pending update:
-- commits, file stats, diff, a snapshot of the new tree and the pattern scan.
-- All of it or an error: a reviewer that sees half could approve the rest.
---@param ws string
---@param u vimmune.Update
---@param cb fun(err?: string)
function M.prepare_update(ws, u, cb)
  git.async(function()
    local dir, base = u.plugin.dir, ws .. "/" .. u.name
    vim.fn.mkdir(base, "p")
    u.commits = git.commits(dir, u.from, u.to)
    u.rewritten = not git.is_ancestor(dir, u.from, u.to)

    local change = git.change(dir, u.from, u.to, base .. "/tree", ws .. "/.git-tmp")
    u.files, u.missing, u.diff = change.files, change.missing, change.diff
    u.adds, u.dels = 0, 0
    for _, f in ipairs(u.files) do
      u.adds = u.adds + (f.adds or 0)
      u.dels = u.dels + (f.dels or 0)
    end
    write(base .. "/update.diff", u.diff)
    -- not every reviewer has a tool to list folders
    local names = {}
    for name, kind in vim.fs.dir(base .. "/tree", { depth = math.huge }) do
      if kind ~= "directory" then
        names[#names + 1] = name
      end
    end
    table.sort(names)
    write(base .. "/files.txt", table.concat(vim.tbl_map(heuristics.printable, names), "\n") .. "\n")

    u.signals = {}
    if u.rewritten then
      u.signals[1] = {
        rule = "history",
        severity = "high",
        label = "rewritten history",
        file = "(git)",
        text = "the new commit does not descend from the installed one",
      }
    end
    for _, path in ipairs(u.missing) do
      u.signals[#u.signals + 1] = { rule = "submodule", severity = "high", label = "submodule nobody can read", file = path }
    end
    heuristics.scan_diff(u.diff, u.signals, git.breathe)
    for _, f in ipairs(u.files) do
      if heuristics.is_build(f.path) then
        u.signals[#u.signals + 1] = { rule = "build", severity = "medium", label = "build script changed", file = f.path }
      end
    end
    heuristics.finish(
      u.signals,
      vim.tbl_map(function(f)
        return f.path
      end, u.files)
    )
    for _, f in ipairs(u.files) do
      f.path = heuristics.printable(f.path)
    end
    u.missing = vim.tbl_map(heuristics.printable, u.missing)
  end, cb)
end

---@class vimmune.Inventory
---@field tracked string[]
---@field untracked string[]
---@field signals vimmune.Signal[]
---@field path string

-- Lists every file of an installed package and pattern-scans it
---@param ws string
---@param name string
---@param dir string
---@param cb fun(err?: string, inv?: vimmune.Inventory)
function M.prepare_scan(ws, name, dir, cb)
  git.async(function()
    local base = ws .. "/" .. name
    vim.fn.mkdir(base, "p")
    local tracked, untracked = git.tracked(dir), git.untracked(dir)
    local signals, seen = {}, {}
    for i, file in ipairs(vim.list_extend(vim.list_slice(tracked), untracked)) do
      if i > 4000 then
        break
      end
      heuristics.scan_file(dir, file, signals, seen, git.breathe)
    end
    heuristics.finish(signals, vim.list_extend(vim.list_slice(tracked), untracked))
    tracked, untracked = vim.tbl_map(heuristics.printable, tracked), vim.tbl_map(heuristics.printable, untracked)
    local lines = { "# tracked by git (" .. #tracked .. ")" }
    vim.list_extend(lines, tracked)
    lines[#lines + 1] = ""
    lines[#lines + 1] = "# on disk but not tracked by git (" .. #untracked .. ")"
    vim.list_extend(lines, untracked)
    local path = base .. "/inventory.txt"
    write(path, table.concat(lines, "\n") .. "\n")
    return { tracked = tracked, untracked = untracked, signals = signals, path = path }
  end, cb)
end

return M
