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
  local dirs = vim.fn.glob(root .. "/*", false, true)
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
-- commits, file stats, diff, a snapshot of the new tree and the pattern scan
---@param ws string
---@param u vimmune.Update
---@param cb fun()
function M.prepare_update(ws, u, cb)
  local dir = u.plugin.dir
  local base = ws .. "/" .. u.name
  vim.fn.mkdir(base, "p")
  local pending = 6
  local function done()
    pending = pending - 1
    if pending > 0 then
      return
    end
    u.signals = u.signals or {}
    if u.rewritten then
      table.insert(u.signals, 1, {
        rule = "history",
        severity = "high",
        label = "rewritten history",
        file = "(git)",
        text = "the new commit does not descend from the installed one",
      })
    end
    for _, f in ipairs(u.files or {}) do
      if heuristics.is_build(f.path) then
        u.signals[#u.signals + 1] = { rule = "build", severity = "medium", label = "build script changed", file = f.path }
      end
    end
    cb()
  end

  git.commits(dir, u.from, u.to, function(commits)
    u.commits = commits
    done()
  end)
  git.is_ancestor(dir, u.from, u.to, function(ok)
    u.rewritten = not ok
    done()
  end)
  git.numstat(dir, u.from, u.to, function(files)
    u.files, u.adds, u.dels = files, 0, 0
    for _, f in ipairs(files) do
      u.adds = u.adds + (f.adds or 0)
      u.dels = u.dels + (f.dels or 0)
    end
    done()
  end)
  git.diff(dir, u.from, u.to, function(diff)
    u.diff = diff
    u.diff_path = base .. "/update.diff"
    write(u.diff_path, diff)
    local signals = heuristics.scan_diff(diff)
    u.signals = vim.list_extend(u.signals or {}, signals)
    done()
  end)
  git.snapshot(dir, u.to, base .. "/tree", function(ok, err)
    u.tree = ok and (base .. "/tree") or nil
    u.tree_error = not ok and err or nil
    done()
  end)
  -- not every reviewer has a tool to list folders
  git.tree(dir, u.to, function(files)
    write(base .. "/files.txt", table.concat(files, "\n") .. "\n")
    done()
  end)
end

---@class vimmune.Inventory
---@field tracked string[]
---@field untracked string[]
---@field signals vimmune.Signal[]
---@field path string

-- Lists every file of an installed package and pattern-scans it, in batches
-- so the UI keeps drawing
---@param ws string
---@param name string
---@param dir string
---@param cb fun(inv: vimmune.Inventory)
function M.prepare_scan(ws, name, dir, cb)
  local base = ws .. "/" .. name
  vim.fn.mkdir(base, "p")
  git.tracked(dir, function(tracked)
    git.untracked(dir, function(untracked)
      local files = vim.list_extend(vim.list_slice(tracked), untracked)
      local signals, seen = {}, {}
      local i = 0
      local function step()
        local stop = math.min(i + 150, #files, 4000)
        while i < stop do
          i = i + 1
          heuristics.scan_file(dir .. "/" .. files[i], files[i], signals, seen)
        end
        if i < math.min(#files, 4000) then
          return vim.schedule(step)
        end
        local lines = { "# tracked by git (" .. #tracked .. ")" }
        vim.list_extend(lines, tracked)
        lines[#lines + 1] = ""
        lines[#lines + 1] = "# on disk but not tracked by git (" .. #untracked .. ")"
        vim.list_extend(lines, untracked)
        local path = base .. "/inventory.txt"
        write(path, table.concat(lines, "\n") .. "\n")
        cb({ tracked = tracked, untracked = untracked, signals = signals, path = path })
      end
      step()
    end)
  end)
end

return M
