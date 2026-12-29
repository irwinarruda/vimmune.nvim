-- vimmune: an AI security audit between lazy.nvim and your plugins.
--
--   :Lazy                      shields on every audited plugin; updates wait for their audit
--   :Lazy -> Vimmune (V)       the hub, on the plugin under the cursor
--   :Vimmune                   the hub
--   :Vimmune audit [plugin]    fetch and audit pending updates
--   :Vimmune scan <plugin>     audit an installed package
--   :Vimmune release <plugin>  undo a block or a quarantine
--   :Vimmune model             pick the provider, model and effort
local M = {}

local did_setup = false

---@param opts? vimmune.Config
function M.setup(opts)
  require("vimmune.config").setup(opts)
  local draw = require("vimmune.ui.draw")
  draw.colors()
  if not did_setup then
    did_setup = true
    local group = vim.api.nvim_create_augroup("vimmune", { clear = true })
    vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = draw.colors })
    vim.api.nvim_create_autocmd("VimLeavePre", {
      group = group,
      callback = function()
        require("vimmune.review").stop_all()
      end,
    })
  end
  require("vimmune.guard").setup()
end

local function ensure()
  if not did_setup then
    M.setup()
  end
end

-- The hub: updates, installed plugins and past audits
---@param opts? {tab?: "plugins"|"history", focus?: string}
function M.open(opts)
  ensure()
  require("vimmune.ui").hub(opts)
end

-- Fetches, then audits the pending updates that have no verdict yet
---@param names? string[] only these plugins
function M.audit(names)
  ensure()
  require("vimmune.ui").hub({ tab = "plugins" })
  require("vimmune.ui.hub").check(function()
    local guard = require("vimmune.guard")
    local todo = guard.split(names).todo
    require("vimmune.review").start(todo, "update")
    if require("vimmune.config").options.auto_update then
      guard.install_when_done(names)
    elseif #todo == 0 then
      vim.notify("vimmune: no update is waiting for an audit", vim.log.levels.INFO)
    end
  end)
end

-- Audits whole installed packages
---@param names string[]
function M.scan(names)
  ensure()
  local threads = require("vimmune.review").start(names, "package")
  if #threads == 0 then
    return vim.notify("vimmune: " .. table.concat(names, ", ") .. " is not an installed git plugin", vim.log.levels.ERROR)
  end
  require("vimmune.ui").hub({ tab = "plugins", focus = threads[1].name })
  if #threads == 1 then
    require("vimmune.ui").thread(threads[1])
  end
end

---@param name string
function M.release(name)
  ensure()
  require("vimmune.review").release(name)
end

-- Picks the provider, model and effort for the next audits
function M.pick_model()
  ensure()
  require("vimmune.ui.picker").open()
end

return M
