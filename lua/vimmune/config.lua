local M = {}

---@class vimmune.Config
M.defaults = {
  -- Provider that runs the review thread: "claude" or "codex"
  provider = "claude",
  providers = {
    claude = {
      cmd = "claude",
      model = nil, -- nil keeps Claude Code's default; "opus", "sonnet" or a full model id
      effort = "high", -- low, medium, high, xhigh, max
    },
    codex = {
      cmd = "codex",
      model = nil, -- nil picks the account's default model from `model/list`
      effort = "high", -- low, medium, high, xhigh, max
      summary = "detailed", -- reasoning summaries, shown as thinking
    },
  },
  -- Key of the Audit button added to the :Lazy view. false leaves the view alone
  lazy_key = "A",
  -- Update the approved plugins as soon as the audit ends
  auto_update = true,
  -- Uninstall a package when its deep scan finds it malicious
  auto_uninstall = true,
  -- Diffs up to this many KB (all plugins together) go straight into the prompt;
  -- bigger ones stay in the workspace for the reviewer to read
  inline_diff_kb = 96,
  ui = {
    size = { width = 0.86, height = 0.86 },
    border = "rounded",
    -- "auto" shows thinking while it streams and folds it after
    thinking = "auto", -- "auto" | "open" | "closed"
  },
}

M.options = vim.deepcopy(M.defaults)

-- The model picker's last choice, kept per machine. It wins over the
-- provider and model in the config until the next pick.
function M.selection_path()
  return vim.fn.stdpath("state") .. "/vimmune/selection.json"
end

local function read_selection()
  local f = io.open(M.selection_path(), "r")
  if not f then
    return {}
  end
  local ok, sel = pcall(vim.json.decode, f:read("*a"), { luanil = { object = true, array = true } })
  f:close()
  return ok and type(sel) == "table" and sel or {}
end

local function apply_selection(sel)
  if sel.provider and M.options.providers[sel.provider] then
    M.options.provider = sel.provider
  end
  for id, choice in pairs(sel.providers or {}) do
    local o = M.options.providers[id]
    if o and type(choice) == "table" then
      o.model, o.effort = choice.model, choice.effort
    end
  end
end

function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  apply_selection(read_selection())
end

---@param provider string
---@param model? string nil for the provider's default
---@param effort? string nil when the model takes none
function M.select(provider, model, effort)
  local sel = read_selection()
  sel.provider = provider
  sel.providers = sel.providers or {}
  sel.providers[provider] = { model = model, effort = effort }
  vim.fn.mkdir(vim.fn.fnamemodify(M.selection_path(), ":h"), "p")
  vim.fn.writefile({ vim.json.encode(sel) }, M.selection_path())
  apply_selection(sel)
end

return M
