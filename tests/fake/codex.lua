-- Fake codex app-server: the JSON-RPC calls vimmune makes, and a scripted turn
local function out(t)
  io.write(vim.json.encode(t), "\n")
  io.flush()
end
local function note(method, params)
  out({ method = method, params = params })
end
local thread = "thr_1"
local requests = {}
for line in io.lines() do
  local msg = vim.json.decode(line)
  requests[#requests + 1] = msg.method
  if msg.method == "initialize" then
    out({ id = msg.id, result = { userAgent = "vimmune/9.9.9 (test)" } })
  elseif msg.method == "model/list" then
    local efforts = { { reasoningEffort = "low" }, { reasoningEffort = "medium" }, { reasoningEffort = "high" } }
    out({
      id = msg.id,
      result = {
        data = {
          { id = "small", displayName = "Small", isDefault = false, hidden = false, supportedReasoningEfforts = efforts },
          { id = "big", displayName = "Big", isDefault = true, hidden = false, supportedReasoningEfforts = efforts, defaultReasoningEffort = "medium" },
          { id = "secret", displayName = "Secret", isDefault = false, hidden = true, supportedReasoningEfforts = efforts },
        },
      },
    })
  elseif msg.method == "account/read" then
    out({ id = msg.id, result = { account = { type = "chatgpt" } } })
  elseif msg.method == "thread/start" then
    local p = msg.params
    -- report what was asked so tests can check the sandbox
    out({ id = msg.id, result = { thread = { id = thread }, model = p.model, sandbox = p.sandbox } })
    note("warning", { message = ("sandbox=%s approval=%s web=%s requests=%s"):format(p.sandbox, p.approvalPolicy, p.config.web_search, table.concat(requests, ",")) })
  elseif msg.method == "turn/start" then
    local text = msg.params.input[1].text
    local names = {}
    for name in text:gmatch("\n## (%S+)") do
      names[#names + 1] = name
    end
    out({ id = msg.id, result = { turn = { id = "turn_1", status = "inProgress" } } })
    note("turn/started", { threadId = thread, turn = { id = "turn_1" } })
    note("item/started", { item = { type = "reasoning", id = "r1" } })
    note("item/reasoning/summaryTextDelta", { itemId = "r1", delta = "**Plan**", summaryIndex = 0 })
    note("item/reasoning/summaryTextDelta", { itemId = "r1", delta = "Read the diff.", summaryIndex = 1 })
    note("item/completed", { item = { type = "reasoning", id = "r1" } })
    note("item/started", { item = { type = "commandExecution", id = "c1", command = "/bin/zsh -lc 'rg -n curl .'" } })
    note("item/commandExecution/outputDelta", { itemId = "c1", delta = "a/stats.lua:3:curl" })
    note("item/completed", { item = { type = "commandExecution", id = "c1", status = "completed", exitCode = 0, aggregatedOutput = "a/stats.lua:3:curl\n" } })
    local verdicts = {}
    for _, n in ipairs(names) do
      verdicts[#verdicts + 1] = { plugin = n, verdict = "approve", risk = "low", summary = "fine", findings = {} }
    end
    local reply = "Done.\n```" .. (text:match("vimmune%-%x+") or "vimmune") .. "\n" .. vim.json.encode({ verdicts = verdicts }) .. "\n```"
    note("item/started", { item = { type = "agentMessage", id = "m1", text = "" } })
    note("item/agentMessage/delta", { itemId = "m1", delta = reply })
    note("item/completed", { item = { type = "agentMessage", id = "m1", text = reply } })
    note("thread/tokenUsage/updated", { tokenUsage = { total = { outputTokens = 77 }, last = { inputTokens = 1234 } } })
    note("turn/completed", { threadId = thread, turn = { id = "turn_1", status = "completed" } })
  end
end
