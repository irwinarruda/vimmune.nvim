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

local NAMES = { "calm.nvim", "evil.nvim", "tidy.nvim", "worse-evil.nvim" }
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

step("opening :Lazy is enough: it checks, audits and says so on every row", function()
  for _, name in ipairs({ "evil.nvim", "tidy.nvim" }) do
    v[name][2] = release(name, 2)
  end
  require("lazy.view").show("home")
  wait("the check", function()
    return shields():find("checking for updates", 1, true) ~= nil
  end)
  wait("verdicts", function()
    return state("tidy.nvim") == "passed" and state("evil.nvim") == "blocked"
  end)
  vim.wait(50)
  has("blocked · critical", shields())
  has("2/2 updates audited · 1 blocked · V for details", shields())
  has("Vimmune (V)", text(require("lazy.view").view.buf))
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

-- Changes a plugin's spec like an edit of your config, and has lazy reload it
local function respec(name, changes)
  for _, plugin in ipairs(spec) do
    if plugin.name == name then
      for k, value in pairs(changes) do
        plugin[k] = value ~= vim.NIL and value or nil
      end
    end
  end
  require("lazy.core.plugin").load()
end
local function answer(key)
  wait("the question", function()
    return vim.bo.filetype == "vimmune_confirm"
  end)
  press(key)
end
local function idle()
  wait("the end", function()
    local n = review.counts()
    return n.running + n.queued == 0 and next(status.updating) == nil
  end)
end

step("'!' past a running audit: a block still finds what was installed", function()
  review.release("evil.nvim")
  lazy.refresh()
  v["evil.nvim"][4] = release("evil.nvim", 4)
  check()
  vim.env.FAKE_DELAY = "1000"
  review.start({ "evil.nvim" }, "update")
  v["evil.nvim"][5] = release("evil.nvim", 5) -- lazy fetches again, so this goes in
  ui.hub()
  guard.request("update", { "evil.nvim" })
  answer("!")
  assert(not ui.visible(), "lazy's window opens under the hub")
  wait("update", function()
    return at("evil.nvim") == v["evil.nvim"][5]
  end)
  idle()
  vim.env.FAKE_DELAY = nil
  eq(state("evil.nvim"), "blocked")
  require("vimmune.ui.hub").quarantine("evil.nvim")
  answer("x")
  wait("the version before", function()
    return at("evil.nvim") == v["evil.nvim"][2]
  end)
  idle()
end)

step("two updates that wait for their audits both go in", function()
  release("tidy.nvim", 5)
  release("calm.nvim", 2)
  check()
  vim.env.FAKE_DELAY = "300"
  for _, name in ipairs({ "tidy.nvim", "calm.nvim" }) do
    guard.request("update", { name })
    answer("a")
  end
  vim.env.FAKE_DELAY = nil
  wait("both", function()
    return at("tidy.nvim") == sh(tmp .. "/up/tidy.nvim", "git", "rev-parse", "HEAD")
      and at("calm.nvim") == sh(tmp .. "/up/calm.nvim", "git", "rev-parse", "HEAD")
  end)
  idle()
end)

step("your own pin wins, over a pass and over a vimmune pin", function()
  local was = at("tidy.nvim")
  release("tidy.nvim", 6)
  check()
  review.start({ "tidy.nvim" }, "update")
  idle()
  eq(state("tidy.nvim"), "passed")
  respec("tidy.nvim", { pin = true })
  respec("evil.nvim", { pin = true })
  guard.request("update", { "tidy.nvim" })
  vim.wait(300)
  idle()
  eq(at("tidy.nvim"), was)
  eq(lazy.updates["evil.nvim"], nil)
  respec("tidy.nvim", { pin = vim.NIL })
  respec("evil.nvim", { pin = vim.NIL })
  lazy.refresh()
  assert(lazy.updates["evil.nvim"], "vimmune's pin still lists what it holds")
end)

step("a short commit in a spec is an update once", function()
  local to = sh(tmp .. "/up/tidy.nvim", "git", "rev-parse", "HEAD")
  respec("tidy.nvim", { commit = to:sub(1, 7) })
  lazy.refresh()
  eq(lazy.updates["tidy.nvim"].to, to)
  guard.request("update", { "tidy.nvim" })
  wait("update", function()
    return at("tidy.nvim") == to
  end)
  idle()
  eq(lazy.updates["tidy.nvim"], nil)
  respec("tidy.nvim", { commit = vim.NIL })
end)

step("a new url is a fresh install, never an audited update", function()
  release("calm.nvim", 3)
  check()
  review.start({ "calm.nvim" }, "update")
  idle()
  eq(state("calm.nvim"), "passed")
  local fork = release("fork.nvim", 1)
  respec("calm.nvim", { url = "file://" .. tmp .. "/up/fork.nvim" })
  guard.request("update", { "calm.nvim" })
  wait("the clone", function()
    return vim.uv.fs_stat(plugins .. "/calm.nvim/plugin/fork.lua") ~= nil
  end)
  wait("a word about it", function()
    return table.concat(said, "\n"):find("installed calm.nvim from a new url, not audited", 1, true) ~= nil
  end)
  eq({ at("calm.nvim"), state("calm.nvim") }, { fork, "none" })
end)

step("X works on a malicious package whose last audit failed", function()
  release("late-evil.nvim", 1)
  sh(tmp, "git", "clone", "-q", "file://" .. tmp .. "/up/late-evil.nvim", plugins .. "/late-evil.nvim")
  spec[#spec + 1] = { url = "file://" .. tmp .. "/up/late-evil.nvim", name = "late-evil.nvim" }
  respec("late-evil.nvim", {})
  lazy.refresh()
  local options = require("vimmune.config").options
  options.auto_uninstall = false
  review.start({ "late-evil.nvim" }, "package")
  idle()
  eq(state("late-evil.nvim"), "malicious")
  local cmd = options.providers.claude.cmd
  options.providers.claude.cmd = "false"
  review.start({ "late-evil.nvim" }, "package")
  idle()
  options.providers.claude.cmd = cmd
  require("vimmune.ui.hub").quarantine("late-evil.nvim")
  answer("x")
  wait("the quarantine", function()
    return not vim.uv.fs_stat(plugins .. "/late-evil.nvim")
  end)
end)

step("the hub keeps its keys, and Audit finds the plugin under the cursor", function()
  ui.hub()
  press("2")
  vim.cmd("bdelete")
  require("lazy.view.commands").commands.vimmune()
  ui.hub({ tab = "plugins", focus = "tidy.nvim" })
  assert(vim.fn.maparg("q", "n") ~= "" or vim.fn.maparg("q", "n", false, true).callback, "no keys after :bdelete")
  eq(vim.api.nvim_get_current_line():match("tidy.nvim"), "tidy.nvim")
  ui.close()
end)

-- lazy's own commands, as :Lazy runs them for someone who is there to answer
local function command(kind, opts)
  local uis = vim.api.nvim_list_uis
  vim.api.nvim_list_uis = function()
    return { {} }
  end
  require("lazy.view.commands").commands[kind](opts)
  vim.api.nvim_list_uis = uis
end

step("install asks too, for a plugin that is already there", function()
  require("vimmune.config").options.auto_audit = false -- the audits here start by hand
  local was = at("tidy.nvim")
  release("tidy.nvim", 7)
  local fork = release("fork.nvim", 2)
  check()
  command("install", { plugins = { lazy.get("tidy.nvim") } })
  answer("q")
  vim.wait(300)
  eq(at("tidy.nvim"), was)
  -- a sync builds what misses its build, and that must not update it
  review.start({ "calm.nvim" }, "update")
  idle()
  local built
  respec("tidy.nvim", {
    build = function()
      built = at("tidy.nvim")
    end,
  })
  lazy.get("tidy.nvim")._.build = true
  command("sync", { show = false })
  answer("s")
  wait("what passed", function()
    return at("calm.nvim") == fork
  end)
  idle()
  eq({ at("tidy.nvim"), built }, { was, was }, "built where it was")
  respec("tidy.nvim", { build = vim.NIL })
end)

step("a sync tells lazy's hooks, and opens no window when asked not to", function()
  require("lazy.view").view:close()
  local events = {}
  local id = vim.api.nvim_create_autocmd("User", {
    pattern = { "LazySyncPre", "LazySync" },
    callback = function(ev)
      events[#events + 1] = ev.match .. " " .. at("tidy.nvim")
    end,
  })
  local was = at("tidy.nvim")
  command("sync", { show = false })
  assert(not require("lazy.view").visible(), "the window opened")
  answer("a")
  wait("the end of the sync", function()
    return #events == 2
  end)
  vim.api.nvim_del_autocmd(id)
  local head = sh(tmp .. "/up/tidy.nvim", "git", "rev-parse", "HEAD")
  eq(events, { "LazySyncPre " .. was, "LazySync " .. head })
  idle()
end)

step("lazy's own check waits for the one that runs", function()
  local order = {}
  guard.fetch(nil, function()
    order[#order + 1] = "ours"
  end)
  local id = vim.api.nvim_create_autocmd("User", {
    pattern = "LazyCheckPre",
    callback = function()
      order[#order + 1] = "lazy's"
    end,
  })
  command("check", { show = false })
  wait("both", function()
    return #order == 2
  end)
  vim.api.nvim_del_autocmd(id)
  eq(order, { "ours", "lazy's" })
  vim.wait(300)
end)

step("two checks at once: both get their own answer", function()
  release("tidy.nvim", 8)
  release("fork.nvim", 3)
  guard.request("update", { "tidy.nvim" })
  guard.request("update", { "calm.nvim" })
  assert(guard.checking())
  answer("q")
  wait("the other question", function()
    return lazy.updates["calm.nvim"] ~= nil
  end)
  answer("q")
  local audited
  guard.fetch(nil, function()
    audited = true
  end)
  require("vimmune").audit({ "tidy.nvim" })
  wait("the audit behind the check", function()
    return audited and state("tidy.nvim") == "passed"
  end)
  ui.close()
end)

step("a block that is only in the history still holds, and can be released", function()
  v["evil.nvim"][6] = release("evil.nvim", 6)
  check()
  review.start({ "evil.nvim" }, "update")
  idle()
  store.update(function(data)
    data.pinned["evil.nvim"] = nil
  end)
  require("lazy.core.plugin").load()
  lazy.refresh()
  eq({ state("evil.nvim"), lazy.get("evil.nvim").pin }, { "blocked", nil })
  local was = at("evil.nvim")
  release("tidy.nvim", 9)
  check()
  guard.request("update", { "evil.nvim", "tidy.nvim" })
  -- lazy reloads the specs behind the question, and with them its plugins
  wait("the question", function()
    return vim.bo.filetype == "vimmune_confirm"
  end)
  require("lazy.core.plugin").load()
  answer("!")
  wait("the other one", function()
    return at("tidy.nvim") == sh(tmp .. "/up/tidy.nvim", "git", "rev-parse", "HEAD")
  end)
  vim.wait(300)
  eq(at("evil.nvim"), was)
  lazy.refresh()
  eq(state("evil.nvim"), "blocked")
  require("vimmune.ui.hub").release("evil.nvim")
  answer("r")
  eq(state("evil.nvim"), "released")
end)

step("releasing one block never releases a newer one", function()
  local shown = v["evil.nvim"][6]
  store.update(function(data)
    data.allowed["evil.nvim"] = nil
    data.pinned["evil.nvim"] = { blocked = shown, summary = "the old one" }
  end)
  lazy.refresh()
  require("vimmune.ui.hub").release("evil.nvim")
  wait("the question", function()
    return vim.bo.filetype == "vimmune_confirm"
  end)
  has("the old one", text())
  local newer = release("evil.nvim", 7)
  check()
  review.start({ "evil.nvim" }, "update")
  idle()
  press("r")
  has("checked evil.nvim", text())
  eq({ state("evil.nvim"), store.read().allowed["evil.nvim"] }, { "blocked", nil })
  answer("q")
  eq(lazy.updates["evil.nvim"].to, newer)
end)

step("a pin you turned off again is not yours", function()
  local plugin = setmetatable({}, { __index = setmetatable({ pin = true, vimmune = true }, {
    __index = setmetatable({ pin = false }, { __index = { pin = true } }),
  }) })
  eq(lazy.pinned_by_you(plugin), false)
end)

step("a history that can't be written does not stop the queue", function()
  local history = require("vimmune.history")
  local save, parallel = history.save, require("vimmune.config").options.parallel
  history.save = function()
    error("read-only")
  end
  require("vimmune.config").options.parallel = 1
  review.start({ "calm.nvim", "tidy.nvim" }, "package")
  idle()
  history.save, require("vimmune.config").options.parallel = save, parallel
  has("could not save the audit", table.concat(said, "\n"))
end)

step("a clone that fails is not called an install", function()
  respec("calm.nvim", { url = "file://" .. tmp .. "/up/nowhere.nvim" })
  guard.request("update", { "calm.nvim" })
  wait("a word about it", function()
    return table.concat(said, "\n"):find("could not clone calm.nvim", 1, true) ~= nil
  end)
end)

step("a reviewer that forgets its verdict is asked once more", function()
  local options = require("vimmune.config").options
  vim.env.FAKE_FORGET = "1"
  options.provider, options.providers.agy.cmd = "agy", root .. "/tests/fake/agy"
  local thread = review.start({ "tidy.nvim" }, "package")[1]
  idle()
  eq({ thread.status, thread.verdict and thread.verdict.verdict }, { "idle", "approve" })
  -- and stopping that second try is a stop, not a failure
  options.provider = "claude"
  thread = review.start({ "tidy.nvim" }, "package")[1]
  wait("the second try", function()
    return thread.turn and thread.turn.retried
  end)
  review.stop(thread)
  idle()
  eq(thread.status, "stopped")
  vim.env.FAKE_FORGET = nil
end)

step("a question adds to what the audit cost", function()
  local thread = review.start({ "tidy.nvim" }, "package")[1]
  idle()
  eq({ thread.cost, thread.usage.output }, { 0.01, 100 })
  review.ask(thread, "Sure?")
  wait("the answer", function()
    return not thread:active()
  end)
  eq({ thread.cost, thread.usage.output }, { 0.02, 200 })
end)

step("an unwritable vimmune.json does not lose the verdict", function()
  release("evil.nvim", 8)
  check()
  local file = assert(io.open(store.path(), "w"))
  file:write("<<<<<<< HEAD\n")
  file:close()
  review.start({ "evil.nvim" }, "update")
  idle()
  eq(state("evil.nvim"), "blocked")
  has("could not update vimmune.json", table.concat(said, "\n"))
end)

print(("\n%d passed, 0 failed"):format(passed))
review.stop_all()
vim.fn.delete(tmp, "rf")
os.exit(0)
