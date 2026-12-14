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

local commands = {
  audit = function()
    require("vimmune").audit()
  end,
  scan = function(arg)
    if not arg then
      return vim.notify("vimmune: :Vimmune scan <plugin>", vim.log.levels.ERROR)
    end
    require("vimmune").scan(arg)
  end,
  release = function(arg)
    if not arg then
      return vim.notify("vimmune: :Vimmune release <plugin>", vim.log.levels.ERROR)
    end
    require("vimmune").release(arg)
  end,
  model = function()
    require("vimmune").pick_model()
  end,
}

vim.api.nvim_create_user_command("Vimmune", function(cmd)
  local sub, arg = cmd.fargs[1], cmd.fargs[2]
  if not sub then
    return require("vimmune").open()
  end
  if not commands[sub] then
    return vim.notify("vimmune: unknown subcommand " .. sub, vim.log.levels.ERROR)
  end
  commands[sub](arg)
end, {
  nargs = "*",
  desc = "vimmune: audit plugin updates",
  complete = function(_, line)
    local parts = vim.split(line, "%s+")
    if #parts <= 2 then
      return vim.tbl_filter(function(c)
        return c:find(parts[2] or "", 1, true) == 1
      end, vim.tbl_keys(commands))
    end
    local list = parts[2] == "scan" and plugins()
      or parts[2] == "release" and guarded()
      or {}
    return vim.tbl_filter(function(c)
      return c:find(parts[3] or "", 1, true) == 1
    end, list)
  end,
})
