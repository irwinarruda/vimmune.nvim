-- Git reads used to build the review workspace. They look like plain calls and
-- run inside M.async, so a step that fails ends the whole job instead of
-- leaving the reviewer with half of what it needs.
--
-- None of these run hooks or external diff drivers, and none touch the
-- plugin's checkout. They run from an empty folder: inside the checkout, git
-- would obey the .gitattributes of the installed version, which can turn a
-- diff into "binary files differ" or write other bytes than lazy will.
local M = {}

local ENV = {
  GIT_CONFIG_NOSYSTEM = "1",
  -- nobody is there to type a password
  GIT_TERMINAL_PROMPT = "0",
  GIT_SSH_COMMAND = vim.env.GIT_SSH_COMMAND or "ssh -oBatchMode=yes",
}
local EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

-- Runs fn with the functions below available to it. Calls cb once, with fn's
-- result or with what went wrong.
---@generic T
---@param fn fun(): T
---@param cb fun(err?: string, result?: T)
function M.async(fn, cb)
  local co = coroutine.create(fn)
  local function step(...)
    local ok, ret = coroutine.resume(co, ...)
    if not ok then
      vim.schedule(function()
        cb(tostring(ret))
      end)
    elseif coroutine.status(co) == "dead" then
      vim.schedule(function()
        cb(nil, ret)
      end)
    else
      ret(vim.schedule_wrap(step))
    end
  end
  step()
end

-- Lets Neovim draw in the middle of long work
function M.breathe()
  coroutine.yield(function(resume)
    resume()
  end)
end

---@param dir string
---@param args string[]
---@param env? table<string, string>
---@return boolean ok, string out, string err
local function try(dir, args, env)
  local cmd = vim.list_extend({ "git", "-C", dir, "-c", "core.quotepath=off", "--no-pager" }, args)
  local res = coroutine.yield(function(resume)
    -- named outright, because Neovim may have been started with a GIT_DIR of
    -- its own, as dotfiles in a bare repository are
    local repo = { GIT_DIR = dir .. "/.git", GIT_WORK_TREE = dir }
    vim.system(cmd, { env = vim.tbl_extend("force", ENV, repo, env or {}) }, resume)
  end)
  return res.code == 0, res.stdout or "", res.stderr or ""
end

local function run(...)
  local ok, out, err = try(...)
  if not ok then
    error("git: " .. vim.trim(err), 0)
  end
  return out
end

local function split0(out)
  return vim.split(out, "\0", { plain = true, trimempty = true })
end

---@class vimmune.Commit
---@field hash string
---@field short string
---@field author string
---@field email string
---@field date string
---@field subject string

---@return vimmune.Commit[]
function M.commits(dir, from, to)
  local ret = {}
  for line in run(dir, { "log", "--no-show-signature", "--format=%H%x1f%h%x1f%an%x1f%ae%x1f%cs%x1f%s", from .. ".." .. to }):gmatch("[^\n]+") do
    local f = vim.split(line, "\31", { plain = true })
    ret[#ret + 1] = { hash = f[1], short = f[2], author = f[3], email = f[4], date = f[5], subject = f[6] or "" }
  end
  return ret
end

-- false when upstream rewrote history: the new commit does not descend from
-- the installed one
function M.is_ancestor(dir, from, to)
  return (try(dir, { "merge-base", "--is-ancestor", from, to }))
end

---@class vimmune.FileStat
---@field path string
---@field adds? integer nil for binary files
---@field dels? integer

-- `git diff --numstat -z`: "adds<tab>dels<tab>path"
---@param out string
---@param prefix string
---@return vimmune.FileStat[]
function M.parse_numstat(out, prefix)
  return vim.tbl_map(function(field)
    local a, d, path = field:match("^(%S+)\t(%S+)\t(.*)$")
    return { path = prefix .. path, adds = tonumber(a), dels = tonumber(d) }
  end, split0(out))
end

-- The submodules of a commit: path -> commit
local function submodules(dir, rev)
  local ret = {}
  for _, entry in ipairs(rev == EMPTY_TREE and {} or split0(run(dir, { "ls-tree", "-r", "-z", rev }))) do
    local commit, path = entry:match("^160000 commit (%x+)\t(.+)$")
    if commit then
      ret[path] = commit
    end
  end
  return ret
end

---@class vimmune.Change
---@field diff string
---@field files vimmune.FileStat[]
---@field missing string[] changed submodules whose code is not on this machine

-- Everything that changes between two commits, submodules included, and every
-- file of the new one written to dest/ exactly as a checkout would write it.
-- Unlike `git archive`, this ignores export-ignore, so a repo can't hide files
-- from the reviewer, and symlinks become plain files so reading the snapshot
-- never follows a link out of it.
---@param dir string
---@param from string
---@param to string
---@param dest string
---@param scratch string a folder for git's temporary files
---@param prefix? string where this repository sits in the plugin
---@param into? vimmune.Change
---@return vimmune.Change
function M.change(dir, from, to, dest, scratch, prefix, into)
  prefix, into = prefix or "", into or { diff = "", files = {}, missing = {} }
  local empty = scratch .. "/empty"
  vim.fn.mkdir(empty, "p")
  vim.fn.mkdir(dest, "p")
  local index = scratch .. "/index"
  os.remove(index)
  local env = { GIT_DIR = dir .. "/.git", GIT_WORK_TREE = empty, GIT_INDEX_FILE = index }

  -- A renamed file comes in full: moving one into plugin/ is what makes it run.
  -- The diff goes first, because lazy's clones lack the new files and it
  -- downloads them in one go, where the snapshot would fetch them one by one.
  local function diff(...)
    local args = { "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--ignore-submodules=all", "--no-renames", ... }
    return run(empty, vim.list_extend(args, { from, to }), env)
  end
  into.diff = into.diff .. diff("--unified=6", "--src-prefix=a/" .. prefix, "--dst-prefix=b/" .. prefix)
  vim.list_extend(into.files, M.parse_numstat(diff("--numstat", "-z"), prefix))

  env.GIT_WORK_TREE = dest
  run(dest, { "read-tree", to }, env)
  run(dest, { "-c", "core.symlinks=false", "checkout-index", "-a", "-f" }, env)
  os.remove(index)

  local before = submodules(dir, from)
  for path, commit in vim.spairs(submodules(dir, to)) do
    local sub = dir .. "/" .. path
    if vim.uv.fs_stat(sub .. "/.git") and try(sub, { "cat-file", "-e", commit .. "^{commit}" }) then
      local old = before[path]
      if not old or not try(sub, { "cat-file", "-e", old .. "^{commit}" }) then
        old = EMPTY_TREE
      end
      M.change(sub, old, commit, dest .. "/" .. path, scratch, prefix .. path .. "/", into)
    elseif before[path] ~= commit then
      into.missing[#into.missing + 1] = prefix .. path
    end
  end
  return into
end

-- Every file git tracks in the checkout, submodules included
---@return string[]
function M.tracked(dir)
  return split0(run(dir, { "ls-files", "-z", "--recurse-submodules" }))
end

-- Files on disk that git does not track (build outputs, downloads): a deep
-- scan has to look at them too
---@return string[]
function M.untracked(dir)
  local ret = {}
  for _, entry in ipairs(split0(run(dir, { "status", "--porcelain", "-z", "--no-renames", "--ignored", "--untracked-files=all" }))) do
    local code, path = entry:sub(1, 2), entry:sub(4)
    if (code == "??" or code == "!!") and path:sub(-1) ~= "/" then
      ret[#ret + 1] = path
    elseif code == "??" or code == "!!" then
      -- a repository cloned inside this one: git only gives its folder
      for name, kind in vim.fs.dir(dir .. "/" .. path, { depth = math.huge, skip = function(d)
        return vim.fs.basename(d) ~= ".git"
      end }) do
        if kind ~= "directory" then
          ret[#ret + 1] = path .. name
        end
      end
    end
  end
  return ret
end

return M
