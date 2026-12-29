local M = {}

---@class vimmune.Config
M.defaults = {
  -- Provider that runs the audits: "claude", "codex" or "agy"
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
    agy = {
      cmd = "agy",
      model = nil, -- nil keeps the model saved in agy's own settings
      effort = nil,
    },
  },
  -- Key of the Vimmune tab in :Lazy, which opens vimmune. false adds no tab
  lazy_key = "V",
  -- Shields in :Lazy, and updates that wait for their audit
  guard = true,
  -- Audit pending updates as soon as :Lazy opens, and check for them first when
  -- lazy's own checker is off. false waits for you to ask
  auto_audit = true,
  -- Audits running at the same time; the rest wait in a queue
  parallel = 3,
  -- Install approved updates as soon as `:Vimmune audit` ends
  auto_update = false,
  -- Uninstall a package when the deep scan you asked for finds it malicious.
  -- Scans of several packages at once never uninstall on their own
  auto_uninstall = true,
  -- A diff up to this many KB goes straight into the prompt; a bigger one
  -- stays in the workspace for the reviewer to read
  inline_diff_kb = 96,
  ui = {
    size = { width = 0.86, height = 0.86 },
    border = "rounded",
    -- "auto" shows thinking while it streams and folds it after
    thinking = "auto", -- "auto" | "open" | "closed"
    -- the shields need a Nerd Font; swap them for letters if yours has none
    icons = {
      shield = "󰒘",
      ok = "󰕥",
      open = "󰒙",
      released = "󰢏",
      alert = "󰻌",
      wait = "◌",
      failed = "✗",
    },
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

local function write_selection(sel)
  vim.fn.mkdir(vim.fn.fnamemodify(M.selection_path(), ":h"), "p")
  vim.fn.writefile({ vim.json.encode(sel) }, M.selection_path())
end

local function apply_selection(sel)
  if sel.provider and M.options.providers[sel.provider] then
    M.options.provider = sel.provider
  end
  for id, choice in pairs(sel.providers or {}) do
    local o = M.options.providers[id]
    if o and type(choice) == "table" then
      o.model, o.effort, o.name = choice.model, choice.effort, choice.name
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
---@param name? string the model's display name
function M.select(provider, model, effort, name)
  local sel = read_selection()
  sel.provider = provider
  sel.providers = sel.providers or {}
  sel.providers[provider] = { model = model, effort = effort, name = name }
  write_selection(sel)
  apply_selection(sel)
end

-- Starred models of the picker, as a set of "provider/model" keys
---@return table<string, boolean>
function M.favorites()
  local ret = {}
  for _, key in ipairs(read_selection().favorites or {}) do
    ret[key] = true
  end
  return ret
end

---@param key string
function M.toggle_favorite(key)
  local set = M.favorites()
  set[key] = not set[key] or nil
  local sel = read_selection()
  sel.favorites = vim.tbl_keys(set)
  table.sort(sel.favorites)
  write_selection(sel)
end

return M
