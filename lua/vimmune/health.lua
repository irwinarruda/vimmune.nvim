-- :checkhealth vimmune
local M = {}

function M.check()
  local h = vim.health
  h.start("vimmune")
  if vim.fn.has("nvim-0.10") == 1 then
    h.ok("Neovim " .. tostring(vim.version()))
  else
    h.error("vimmune needs Neovim 0.10 or newer")
  end
  if pcall(require, "lazy.core.config") then
    h.ok("lazy.nvim found")
  else
    h.error("lazy.nvim not found: vimmune audits lazy.nvim updates")
  end
  if vim.fn.executable("git") == 1 then
    h.ok("git found")
  else
    h.error("git not found")
  end

  local store = require("vimmune.store")
  local data = store.read()
  h.info(
    ("security file: %s (%d pinned, %d quarantined)"):format(
      vim.fn.fnamemodify(store.path(), ":~"),
      vim.tbl_count(data.pinned),
      vim.tbl_count(data.quarantined)
    )
  )
  local Config = package.loaded["lazy.core.config"]
  if Config and Config.spec and Config.spec.modules then
    -- lazy records an import under the spec's name when it has one
    local imported = vim.tbl_contains(Config.spec.modules, "vimmune.spec")
    for _, plugin in pairs(Config.plugins) do
      imported = imported or plugin.import == "vimmune.spec"
    end
    if imported then
      h.ok("pins and quarantines are enforced through `import = \"vimmune.spec\"`")
    else
      h.warn('add `import = "vimmune.spec"` to the vimmune spec so lazy enforces pins and quarantines')
    end
  end

  local current = require("vimmune.config").options.provider
  local provider = require("vimmune.provider")
  for _, id in ipairs(provider.list()) do
    local o = provider.options(id)
    local choice = (o.model or "default model") .. (o.effort and (" · " .. o.effort) or "")
    h.start(("vimmune provider: %s · %s%s"):format(id, choice, id == current and " (selected)" or ""))
    local done, result = false, nil
    provider.health(id, function(r)
      done, result = true, r
    end)
    vim.wait(20000, function()
      return done
    end, 50)
    if not done then
      h.warn("no answer within 20s")
    elseif result.ok then
      h.ok(("%s %s is ready"):format(provider.get(id).label, result.version or ""))
    else
      local report = id == current and h.error or h.warn
      report(result.message or "not available")
    end
  end
end

return M
