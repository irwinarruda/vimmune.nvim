-- Async git reads used to build the review workspace. None of these run
-- hooks or external diff drivers, and none touch the plugin's checkout.
local M = {}

local ENV = { GIT_TERMINAL_PROMPT = "0", GIT_CONFIG_NOSYSTEM = "1" }

---@param dir string
---@param args string[]
---@param cb fun(ok: boolean, out: string, err: string)
---@param env? table<string, string>
function M.run(dir, args, cb, env)
  local cmd = { "git", "-C", dir, "-c", "core.quotepath=off", "--no-pager" }
  vim.list_extend(cmd, args)
  vim.system(cmd, { text = true, env = vim.tbl_extend("force", ENV, env or {}) }, function(res)
    vim.schedule(function()
      cb(res.code == 0, res.stdout or "", res.stderr or "")
    end)
  end)
end

---@class vimmune.Commit
---@field hash string
---@field short string
---@field author string
---@field email string
---@field date string
---@field subject string

---@param cb fun(commits: vimmune.Commit[])
function M.commits(dir, from, to, cb)
  M.run(dir, { "log", "--format=%H%x1f%h%x1f%an%x1f%ae%x1f%cs%x1f%s", from .. ".." .. to }, function(_, out)
    local ret = {}
    for line in out:gmatch("[^\n]+") do
      local f = vim.split(line, "\31", { plain = true })
      ret[#ret + 1] = { hash = f[1], short = f[2], author = f[3], email = f[4], date = f[5], subject = f[6] or "" }
    end
    cb(ret)
  end)
end

-- false when upstream rewrote history: the new commit does not descend from
-- the installed one
function M.is_ancestor(dir, from, to, cb)
  M.run(dir, { "merge-base", "--is-ancestor", from, to }, function(ok)
    cb(ok)
  end)
end

---@class vimmune.FileStat
---@field path string
---@field adds? integer nil for binary files
---@field dels? integer

---@param cb fun(files: vimmune.FileStat[])
function M.numstat(dir, from, to, cb)
  M.run(dir, { "diff", "--numstat", "-M", "--no-ext-diff", from, to }, function(_, out)
    local ret = {}
    for line in out:gmatch("[^\n]+") do
      local a, d, path = line:match("^(%S+)\t(%S+)\t(.+)$")
      if path then
        -- renames show as "old => new" or "dir/{old => new}"
        path = path:gsub("{[^}]* => ([^}]*)}", "%1"):gsub("^.* => ", "")
        ret[#ret + 1] = { path = path, adds = tonumber(a), dels = tonumber(d) }
      end
    end
    cb(ret)
  end)
end

---@param cb fun(diff: string)
function M.diff(dir, from, to, cb)
  M.run(dir, { "diff", "--no-color", "--no-ext-diff", "--no-textconv", "-M", "--unified=6", from, to }, function(_, out)
    cb(out)
  end)
end

-- Writes every tracked file of `rev` to dest/ without touching the plugin's
-- checkout or index. Unlike `git archive`, this ignores export-ignore, so a
-- repo can't hide files from the reviewer, and symlinks become plain files so
-- reading the snapshot never follows a link out of it.
function M.snapshot(dir, rev, dest, cb)
  vim.fn.mkdir(dest, "p")
  local env = { GIT_INDEX_FILE = dest .. "/../.vimmune-index-" .. vim.fn.fnamemodify(dest, ":t") }
  M.run(dir, { "read-tree", rev }, function(ok, _, err)
    if not ok then
      return cb(false, err)
    end
    M.run(dir, { "-c", "core.symlinks=false", "checkout-index", "-a", "-f", "--prefix=" .. dest .. "/" }, function(ok2, _, err2)
      os.remove(env.GIT_INDEX_FILE)
      cb(ok2, err2)
    end, env)
  end, env)
end

-- Every file of a commit
---@param cb fun(files: string[])
function M.tree(dir, rev, cb)
  M.run(dir, { "ls-tree", "-r", "--name-only", rev }, function(_, out)
    cb(vim.split(out, "\n", { trimempty = true }))
  end)
end

-- Files on disk that git does not track (build outputs, downloads): a deep
-- scan has to look at them too
---@param cb fun(untracked: string[])
function M.untracked(dir, cb)
  M.run(dir, { "status", "--porcelain", "--ignored", "--untracked-files=all" }, function(_, out)
    local ret = {}
    for line in out:gmatch("[^\n]+") do
      local code, path = line:match("^(..) (.+)$")
      if code == "??" or code == "!!" then
        ret[#ret + 1] = path
      end
    end
    cb(ret)
  end)
end

---@param cb fun(files: string[])
function M.tracked(dir, cb)
  M.run(dir, { "ls-files" }, function(_, out)
    cb(vim.split(out, "\n", { trimempty = true }))
  end)
end

return M
