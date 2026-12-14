-- vimmune: an AI security audit between lazy.nvim and your plugin updates.
--
--   :Lazy -> Audit (A)        fetch, review every pending update, install the approved ones
--   :Vimmune                  same, or reopen the running review
--   :Vimmune scan <plugin>    deep-scan an installed package
--   :Vimmune release <plugin> undo a pin or a quarantine
--   :Vimmune model            choose the provider, model and effort
local M = {}

local did_setup = false

---@param opts? vimmune.Config
function M.setup(opts)
  require("vimmune.config").setup(opts)
  local ui = require("vimmune.ui")
  ui.colors()
  if not did_setup then
    did_setup = true
    local group = vim.api.nvim_create_augroup("vimmune", { clear = true })
    vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = ui.colors })
    vim.api.nvim_create_autocmd("VimLeavePre", {
      group = group,
      callback = function()
        local review = require("vimmune.review")
        review.stop_session(review.thread)
      end,
    })
  end
  require("vimmune.lazy").inject(require("vimmune.config").options.lazy_key)
end

local function ensure()
  if not did_setup then
    M.setup()
  end
end

function M.audit(opts)
  ensure()
  require("vimmune.review").audit(opts)
end

-- Reopens the last review, or starts an audit
function M.open()
  ensure()
  local review = require("vimmune.review")
  if review.thread then
    require("vimmune.ui").open(review.thread)
  else
    review.audit()
  end
end

function M.scan(name)
  ensure()
  require("vimmune.review").scan(name)
end

function M.release(name)
  ensure()
  require("vimmune.review").release(name)
end

-- Picks the provider, model and effort for the next reviews
function M.pick_model()
  ensure()
  require("vimmune.ui").pick_model()
end

return M
