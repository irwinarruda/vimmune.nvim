if vim.g.loaded_vimmune then
  return
end
vim.g.loaded_vimmune = true

local function plugins()
  local ok, Config = pcall(require, "lazy.core.config")
  local names = ok and vim.tbl_keys(Config.plugins) or {}
  table.sort(names)
  return names
end

local function guarded()
  local data = require("vimmune.store").read()
  local names = vim.list_extend(vim.tbl_keys(data.pinned), vim.tbl_keys(data.quarantined))
  table.sort(names)
  return names
end

local function needs_plugin(sub, fn)
  return function(names)
    if #names == 0 then
      return vim.notify("vimmune: :Vimmune " .. sub .. " <plugin>", vim.log.levels.ERROR)
    end
    fn(names)
  end
end

local commands = {
  audit = function(names)
    require("vimmune").audit(#names > 0 and names or nil)
  end,
  scan = needs_plugin("scan", function(names)
    require("vimmune").scan(names)
  end),
  release = needs_plugin("release", function(names)
    require("vimmune").release(names[1])
  end),
  history = function()
    require("vimmune").open({ tab = "history" })
  end,
  model = function()
    require("vimmune").pick_model()
  end,
}

vim.api.nvim_create_user_command("Vimmune", function(cmd)
  local sub = cmd.fargs[1]
  if not sub then
    return require("vimmune").open()
  end
  if not commands[sub] then
    return vim.notify("vimmune: unknown subcommand " .. sub, vim.log.levels.ERROR)
  end
  commands[sub](vim.list_slice(cmd.fargs, 2))
end, {
  nargs = "*",
  desc = "vimmune: audit plugins and their updates",
  complete = function(_, line)
    local parts = vim.split(line, "%s+")
    local list = vim.tbl_keys(commands)
    if #parts > 2 then
      list = (parts[2] == "scan" or parts[2] == "audit") and plugins() or parts[2] == "release" and guarded() or {}
    end
    table.sort(list)
    return vim.tbl_filter(function(c)
      return c:find(parts[#parts], 1, true) == 1
    end, list)
  end,
})
