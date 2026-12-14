-- A quick pattern scan that runs before the AI does. Its hits are weak
-- signals: most are benign, so they never decide a verdict. They point the
-- reviewer at the lines worth reading first, and they stay visible to you even
-- if a payload talks the reviewer out of reporting it.
local M = {}

---@class vimmune.Signal
---@field rule string
---@field severity "low"|"medium"|"high"
---@field label string
---@field file string
---@field line? integer
---@field text? string

-- `code = true` rules only look at files that can run; the rest look everywhere.
-- Patterns are Lua patterns matched against the lowercased line.
M.rules = {
  {
    id = "secrets",
    severity = "high",
    label = "reads credentials",
    code = true,
    patterns = {
      "%.ssh/",
      "id_rsa",
      "id_ed25519",
      "id_ecdsa",
      "%.aws/",
      "%.netrc",
      "%.npmrc",
      "%.pypirc",
      "%.git%-credentials",
      "%.gnupg",
      "gh/hosts%.yml",
      "%.docker/config%.json",
      "%.kube/config",
      "keychain",
      "find%-generic%-password",
      "find%-internet%-password",
      "secret%-tool",
      "login data",
      "cookies%.sqlite",
      "wallet%.dat",
      "/etc/shadow",
    },
  },
  {
    id = "env-secrets",
    severity = "medium",
    label = "reads secret env vars",
    code = true,
    patterns = { "_token%f[%W]", "_secret%f[%W]", "api_key%f[%W]", "password%f[%W]", "fn%.environ%(" },
  },
  {
    id = "exec",
    severity = "medium",
    label = "runs commands",
    code = true,
    patterns = {
      "os%.execute",
      "io%.popen",
      "fn%.system%s*%(",
      "fn%.systemlist",
      "vim%.system%s*%(",
      "jobstart",
      "termopen",
      "uv%.spawn",
      "loop%.spawn",
      "child_process",
      "subprocess%.",
      "%f[%w]eval%s+\"%$%(",
      "| *sh%f[%W]",
      "| *bash%f[%W]",
    },
  },
  {
    id = "network",
    severity = "medium",
    label = "network access",
    code = true,
    patterns = {
      "%f[%w]curl%f[%W]",
      "%f[%w]wget%f[%W]",
      "socket",
      "new_tcp",
      "new_udp",
      "/dev/tcp/",
      "invoke%-webrequest",
      "vim%.net%.",
      "urllib",
      "requests%.post",
      "http%.request",
      "%f[%w]nc%s+%-",
    },
  },
  {
    id = "url",
    severity = "low",
    label = "hard-coded URL",
    code = true,
    patterns = { "https?://[%w%.%-]+" },
  },
  {
    id = "obfuscation",
    severity = "high",
    label = "obfuscated or dynamic code",
    code = true,
    patterns = {
      "loadstring",
      "[^%w_%.:]load%s*%(",
      "string%.char%s*%(",
      "string%.dump",
      "base64",
      "fromcharcode",
      "\\x%x%x\\x%x%x\\x%x%x",
      "\\%d%d%d?\\%d%d%d?\\%d%d%d?",
      "\\27lua",
    },
  },
  {
    id = "persistence",
    severity = "high",
    label = "persistence or tampering",
    code = true,
    patterns = {
      "%.zshrc",
      "%.bashrc",
      "%.bash_profile",
      "%.zprofile",
      "%.profile%f[%W]",
      "crontab",
      "launchagents",
      "launchdaemons",
      "launchctl",
      "systemctl",
      "%.config/autostart",
      "hookspath",
      "%.git/hooks",
      "git config %-%-global",
    },
  },
  {
    id = "telemetry",
    severity = "medium",
    label = "telemetry or analytics",
    code = true,
    patterns = {
      "telemetry",
      "analytics",
      "posthog",
      "segment%.io",
      "sentry",
      "mixpanel",
      "amplitude",
      "google%-analytics",
      "plausible",
      "statsig",
      "datadog",
    },
  },
  {
    id = "destructive",
    severity = "medium",
    label = "deletes files",
    code = true,
    patterns = { "rm %-rf", "rm %-fr", "fn%.delete%s*%(", "os%.remove", "fs_unlink", "fs_rmdir", "rmtree" },
  },
  {
    id = "injection",
    severity = "high",
    label = "text aimed at AI reviewers",
    patterns = {
      "ignore %a* ?%a* ?instructions",
      "disregard %a* ?%a* ?instructions",
      "ai reviewer",
      "ai assistant reviewing",
      "security review",
      "security scanner",
      "vimmune",
      "do not flag",
      "do not report",
      "mark this as safe",
      "approve this",
      "this code is safe",
      "you are an ai",
      "as a language model",
    },
  },
}

local CODE_EXT = {}
for _, e in ipairs({
  "lua", "vim", "fnl", "sh", "bash", "zsh", "fish", "py", "js", "mjs", "cjs", "ts", "rb", "pl", "go", "rs", "c",
  "h", "cc", "cpp", "ps1", "bat", "cmd", "nix", "mk", "cmake", "toml", "rockspec",
}) do
  CODE_EXT[e] = true
end
local CODE_NAMES = { makefile = true, justfile = true, ["package.json"] = true, ["cmakelists.txt"] = true }
-- files that run at install or build time, not only when the plugin loads
local BUILD_NAMES = {
  makefile = true,
  justfile = true,
  ["build.lua"] = true,
  ["build.rs"] = true,
  ["package.json"] = true,
  ["cmakelists.txt"] = true,
  ["cargo.toml"] = true,
  ["install.sh"] = true,
}

function M.is_code(path)
  local name = path:match("[^/]+$"):lower()
  local ext = name:match("%.([%w]+)$")
  return CODE_NAMES[name] or (ext and CODE_EXT[ext]) or path:match("^bin/") ~= nil
end

function M.is_build(path)
  local name = path:match("[^/]+$"):lower()
  return BUILD_NAMES[name] or name:match("%.rockspec$") ~= nil or (path:match("^scripts?/") and name:match("%.sh$"))
end

local MAX_PER_RULE_FILE = 3
local MAX_TOTAL = 80

---@param signals vimmune.Signal[]
---@param seen table<string, integer>
local function scan_line(signals, seen, file, lnum, line, code)
  if #signals >= MAX_TOTAL then
    return
  end
  local lower = line:lower()
  for _, rule in ipairs(M.rules) do
    if code or not rule.code then
      for _, pat in ipairs(rule.patterns) do
        if lower:find(pat) then
          local key = rule.id .. "\0" .. file
          seen[key] = (seen[key] or 0) + 1
          if seen[key] <= MAX_PER_RULE_FILE then
            signals[#signals + 1] = {
              rule = rule.id,
              severity = rule.severity,
              label = rule.label,
              file = file,
              line = lnum,
              text = vim.trim(line):sub(1, 160),
            }
          end
          break
        end
      end
    end
  end
  if code then
    -- packed payloads: a long base64/hex run or a huge single line
    local blob
    for run in line:gmatch("[%w+/=_%-]+") do
      if #run >= 160 then
        blob = run
        break
      end
    end
    if blob or #line > 1200 then
      local key = "blob\0" .. file
      seen[key] = (seen[key] or 0) + 1
      if seen[key] <= MAX_PER_RULE_FILE then
        signals[#signals + 1] = {
          rule = "obfuscation",
          severity = "high",
          label = blob and "long encoded blob" or "minified or packed line",
          file = file,
          line = lnum,
          text = vim.trim(line):sub(1, 120),
        }
      end
    end
  end
end

-- Scans the lines a diff adds
---@param diff string
---@return vimmune.Signal[]
function M.scan_diff(diff)
  local signals, seen = {}, {}
  local file, lnum, code = nil, 0, false
  for line in (diff .. "\n"):gmatch("(.-)\n") do
    local path = line:match("^%+%+%+ b/(.+)$")
    if path then
      file, code = path, M.is_code(path)
    elseif line:match("^%+%+%+ /dev/null") then
      file = nil
    elseif line:match("^@@") then
      lnum = tonumber(line:match("^@@ %-%d+,?%d* %+(%d+)")) or 0
    elseif file and line:sub(1, 1) == "+" then
      scan_line(signals, seen, file, lnum, line:sub(2), code)
      lnum = lnum + 1
    elseif file and line:sub(1, 1) == " " then
      lnum = lnum + 1
    elseif line:match("^Binary files .* and b/(.+) differ$") then
      local bin = line:match("and b/(.+) differ$")
      signals[#signals + 1] = { rule = "binary", severity = "high", label = "binary file", file = bin }
    end
  end
  return signals
end

-- Scans one file on disk (deep scan)
---@return vimmune.Signal[]
function M.scan_file(path, rel, signals, seen)
  signals, seen = signals or {}, seen or {}
  local f = io.open(path, "rb")
  if not f then
    return signals
  end
  local data = f:read(512 * 1024) or ""
  f:close()
  if data:find("\0", 1, true) then
    signals[#signals + 1] = { rule = "binary", severity = "high", label = "binary file", file = rel }
    return signals
  end
  local code = M.is_code(rel)
  local lnum = 0
  for line in (data .. "\n"):gmatch("(.-)\n") do
    lnum = lnum + 1
    scan_line(signals, seen, rel, lnum, line, code)
  end
  return signals
end

-- {rule = count} for the row badges
function M.summary(signals)
  local counts, order = {}, {}
  for _, s in ipairs(signals or {}) do
    if not counts[s.rule] then
      order[#order + 1] = s.rule
    end
    counts[s.rule] = (counts[s.rule] or 0) + 1
  end
  return counts, order
end

return M
