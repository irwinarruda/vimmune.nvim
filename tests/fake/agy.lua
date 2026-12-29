-- Fake Antigravity CLI: `agy models`, `agy login --status`, and the
-- stream-json events of a turn that reads a file and gives its verdict
if arg[1] == "models" then
  io.write("gemini-4-neon-low\tGemini Neon (Low)\ngemini-4-neon-high\tGemini Neon (High)\nclaude-sonnet-5-5\tClaude Sonnet 5.5\n")
  return
elseif arg[1] == "login" or arg[1] == "--version" then
  io.write("2.0.0\n")
  return
end
local function out(t)
  io.write(vim.json.encode(t), "\n")
  io.flush()
end
local function step(s)
  out({ event = "step_update", step_update = s })
end
local opts = {}
for i, a in ipairs(arg) do
  opts[a] = arg[i + 1]
end
out({ event = "init", init = { model = opts["--model"] or "gemini-4-neon", tools = { "read_file" } } })
-- FAKE_FORGET: the first reply has no verdict
local forget = vim.env.FAKE_FORGET
for line in io.lines() do
  local text = vim.json.decode(line).message.content
  local name = text:match("\n## (%S+)") or text:match("verdict for (%S+)") or "?"
  local info = { name = "read_file", parameters = { Path = "/ws/" .. name .. "/update.diff" } }
  step({ step_index = 0, state = "DONE", step_type = "user_input" })
  step({ step_index = 1, state = "ACTIVE", step_type = "tool", tool_name = "read_file", tool_info = info })
  step({ step_index = 1, state = "DONE", step_type = "tool", tool_name = "read_file", tool_info = vim.tbl_extend("force", info, { output = "3 lines" }) })
  local verdict = { plugin = name, verdict = "approve", risk = "none", summary = "checked " .. name, findings = {} }
  local reply = "All read.\n\n```" .. (text:match("vimmune%-%x+") or "vimmune") .. "\n" .. vim.json.encode({ verdicts = { verdict } }) .. "\n```\n"
  if forget then
    reply, forget = "All read.\n", nil
  end
  for i = 1, #reply, 20 do
    step({ step_index = 2, state = "ACTIVE", step_type = "agent_response", text_delta = reply:sub(i, i + 19) })
  end
  step({ step_index = 2, state = "DONE", step_type = "agent_response" })
  out({ event = "result", result = { status = "SUCCESS", usage = { input_tokens = 10, cache_read_tokens = 90, output_tokens = 7 } } })
end
