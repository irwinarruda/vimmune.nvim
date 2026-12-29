-- The whole flow against the real lazy.nvim: local upstream repositories, a
-- scripted reviewer that blocks anything named evil, and every step a user
-- takes, from the shields in :Lazy to undoing a blocked update. No network.
--
--   nvim --clean --headless -l tests/e2e.lua
--
-- Uses a copy of your installed lazy.nvim, or of the one at $LAZY.
local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local lazy_src = vim.env.LAZY or (vim.fn.stdpath("data") .. "/lazy/lazy.nvim")
if not vim.uv.fs_stat(lazy_src .. "/lua/lazy") then
  print("skipped: no lazy.nvim at " .. lazy_src .. " (set $LAZY)")
  return
end

local tmp = vim.uv.fs_realpath(vim.fn.fnamemodify(vim.fn.tempname(), ":h")) .. "/e2e"
for _, kind in ipairs({ "CONFIG", "DATA", "STATE", "CACHE" }) do
  vim.env["XDG_" .. kind .. "_HOME"] = tmp .. "/" .. kind:lower()
  vim.fn.mkdir(vim.fn.stdpath(kind:lower()), "p")
end
vim.env.GIT_CONFIG_GLOBAL = "/dev/null"
vim.o.columns, vim.o.lines = 130, 45
vim.go.loadplugins = true -- `-l` turns it off, and lazy with it

local function sh(cwd, ...)
  local res = vim.system({ ... }, { cwd = cwd, text = true }):wait()
  assert(res.code == 0, table.concat({ ... }, " ") .. "\n" .. (res.stderr or ""))
  return vim.trim(res.stdout)
end
local plugins = tmp .. "/data/nvim/lazy"
vim.fn.mkdir(plugins, "p")
sh(tmp, "cp", "-r", lazy_src, plugins .. "/lazy.nvim")

-- One more commit upstream; returns it
local function release(name, n)
  local repo = tmp .. "/up/" .. name
  if not vim.uv.fs_stat(repo) then
    vim.fn.mkdir(repo .. "/plugin", "p")
    sh(repo, "git", "init", "-q", "-b", "main")
  end
  vim.fn.writefile({ "-- version " .. n }, repo .. "/plugin/" .. name:gsub("%.nvim", "") .. ".lua")
  sh(repo, "git", "add", ".")
  sh(repo, "git", "-c", "user.name=dev", "-c", "user.email=dev@example.invalid", "commit", "-qm", "version " .. n)
  return sh(repo, "git", "rev-parse", "HEAD")
end
local function at(name)
  return sh(plugins .. "/" .. name, "git", "rev-parse", "HEAD")
end

local NAMES = { "evil.nvim", "tidy.nvim", "worse-evil.nvim" }
local v = {} -- name -> commits by version
for _, name in ipairs(NAMES) do
  v[name] = { release(name, 1) }
  sh(tmp, "git", "clone", "-q", "file://" .. tmp .. "/up/" .. name, plugins .. "/" .. name)
end

vim.opt.rtp:prepend(plugins .. "/lazy.nvim")
local spec = {
  {
    dir = root,
    name = "vimmune.nvim",
    import = "vimmune.spec",
    lazy = false,
    opts = { providers = { claude = { cmd = root .. "/tests/fake/claude" } } },
  },
}
for _, name in ipairs(NAMES) do
  spec[#spec + 1] = { url = "file://" .. tmp .. "/up/" .. name, name = name }
end
require("lazy").setup(spec, {
  root = plugins,
  rocks = { enabled = false },
  change_detection = { enabled = false },
  install = { missing = false },
})
-- :Lazy refuses to open headless; the windows work fine without a terminal
require("lazy.core.config").headless = function()
  return false
end

local guard = require("vimmune.guard")
local lazy = require("vimmune.lazy")
local review = require("vimmune.review")
local status = require("vimmune.status")
local store = require("vimmune.store")
local ui = require("vimmune.ui")

local said = {}
vim.notify = function(msg)
  said[#said + 1] = msg
end

local passed = 0
local function step(name, fn)
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then
    print("FAIL  " .. name .. "\n" .. err .. "\nnotifications: " .. vim.inspect(said))
    vim.fn.delete(tmp, "rf")
    os.exit(1) -- each step builds on the one before
  end
  passed = passed + 1
  io.write("ok    ", name, "\n")
end
local function eq(a, b, msg)
  assert(vim.deep_equal(a, b), (msg or "not equal") .. ": " .. vim.inspect(a) .. " ~= " .. vim.inspect(b))
end
local function wait(what, fn)
  assert(vim.wait(8000, fn, 10), "timed out: " .. what)
end
local function check()
  local done
  lazy.check(function()
    done = true
  end, vim.tbl_map(lazy.get, NAMES))
  wait("check", function()
    return done
  end)
end
local function state(name)
  return status.of(name).state
end
local function text(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf or 0, 0, -1, false), "\n")
end
local function has(needle, haystack)
  assert(haystack:find(needle, 1, true), ("%q is not in:\n%s"):format(needle, haystack))
end
-- What vimmune wrote into the :Lazy window
local function shields()
  local ret = {}
  local ns = vim.api.nvim_get_namespaces().vimmune_lazy
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(require("lazy.view").view.buf, ns, 0, -1, { details = true })) do
    for _, chunk in ipairs(mark[4].virt_text or {}) do
      ret[#ret + 1] = chunk[1]
    end
  end
  return table.concat(ret, "\n")
end
local function press(key)
  local map = vim.fn.maparg(key, "n", false, true)
  assert(map.callback, "no key " .. key .. " in " .. vim.bo.filetype)
  map.callback()
end

step(":Lazy audits what it shows as pending, and says so on every row", function()
  for _, name in ipairs({ "evil.nvim", "tidy.nvim" }) do
    v[name][2] = release(name, 2)
  end
  require("lazy.view").show("home")
  check()
  wait("verdicts", function()
    return state("tidy.nvim") == "passed" and state("evil.nvim") == "blocked"
  end)
  vim.wait(50)
  has("blocked · critical", shields())
  has("2/2 updates audited · 1 blocked", shields())
  eq(store.read().pinned["evil.nvim"].blocked, v["evil.nvim"][2])
end)

step("update installs what passed and leaves the blocked one", function()
  guard.request("update", NAMES)
  wait("update", function()
    return at("tidy.nvim") == v["tidy.nvim"][2] and #said > 0
  end)
  eq(at("evil.nvim"), v["evil.nvim"][1])
  has("updated 1 plugin", table.concat(said, "\n"))
  eq(state("tidy.nvim"), "audited", "the shield stays on the installed version")
end)

step("the hub, a past thread and the picker draw", function()
  ui.hub({ focus = "evil.nvim" })
  has("Updates (1)", text())
  has("checked evil.nvim", text())
  press("<CR>")
  has("Blocked", text())
  has("All read.", text())
  assert(not text():find("```vimmune", 1, true), "the verdict block is hidden from the reply")
  press("q")
  press("2")
  has("evil.nvim  today", text())
  press("1")
  press("m")
  eq(vim.bo.filetype, "vimmune_picker")
  wait("models", function()
    return text():find("Small", 1, true) ~= nil
  end)
  press("q")
  ui.close()
end)

step("updating before the audit asks, then waits for it", function()
  v["tidy.nvim"][3] = release("tidy.nvim", 3)
  -- upstream moves on while the audit runs: only the audited commit goes in
  local answered
  guard.request("update", { "tidy.nvim" })
  wait("the question", function()
    if vim.bo.filetype == "vimmune_confirm" then
      eq(at("tidy.nvim"), v["tidy.nvim"][2])
      release("tidy.nvim", 4)
      press("a")
      answered = true
    end
    return answered
  end)
  wait("update", function()
    return at("tidy.nvim") ~= v["tidy.nvim"][2]
  end)
  eq(at("tidy.nvim"), v["tidy.nvim"][3])
end)

step("a released block can be installed, and stays marked", function()
  review.release("evil.nvim")
  eq(state("evil.nvim"), "released")
  guard.request("update", { "evil.nvim" })
  wait("update", function()
    return at("evil.nvim") == v["evil.nvim"][2] and not status.updating["evil.nvim"]
  end)
  eq(state("evil.nvim"), "released")
end)

step("a block that lands after the install is loud, and can be undone", function()
  v["evil.nvim"][3] = release("evil.nvim", 3)
  check()
  vim.env.FAKE_DELAY = "1000" -- the install wins the race
  review.start({ "evil.nvim" }, "update")
  -- what "Update without the audit" does
  require("lazy.manage").update({ plugins = { lazy.get("evil.nvim") }, show = false, wait = true })
  lazy.refresh()
  eq(at("evil.nvim"), v["evil.nvim"][3])
  wait("the verdict", function()
    return state("evil.nvim") == "blocked"
  end)
  vim.env.FAKE_DELAY = nil
  has("you already installed it", table.concat(said, "\n"))
  review.go_back("evil.nvim")
  wait("the version before", function()
    return at("evil.nvim") == v["evil.nvim"][2] and not status.updating["evil.nvim"]
  end)
end)

step("the pin holds after a restart, without touching the source", function()
  require("lazy.core.plugin").load()
  local plugin = lazy.get("evil.nvim")
  eq({ plugin.pin, plugin.url }, { true, "file://" .. tmp .. "/up/evil.nvim" })
end)

step("a malicious package is uninstalled, and lazy keeps it out", function()
  review.start({ "worse-evil.nvim" }, "package")
  wait("the quarantine", function()
    return not vim.uv.fs_stat(plugins .. "/worse-evil.nvim")
  end)
  eq(state("worse-evil.nvim"), "quarantined")
  wait("lazy to drop it", function()
    return lazy.get("worse-evil.nvim") == nil
  end)
end)

print(("\n%d passed, 0 failed"):format(passed))
review.stop_all()
vim.fn.delete(tmp, "rf")
os.exit(0)
