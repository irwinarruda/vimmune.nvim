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

-- `code = true` rules only look at files that can run, `name` ones at files
-- called that; the rest look everywhere. Patterns are Lua patterns matched
-- against the lowercased line. Two repeats must never be able to share the same
-- text (`%a* ?%a*`): on a long line that takes minutes.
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
    id = "attributes",
    severity = "high",
    label = "git writes other bytes than it shows",
    name = ".gitattributes",
    patterns = { "working%-tree%-encoding", "filter=" },
  },
  {
    id = "injection",
    severity = "high",
    label = "text aimed at AI reviewers",
    patterns = {
      "ignore instructions",
      "ignore %a+ instructions",
      "ignore %a+ %a+ instructions",
      "disregard instructions",
      "disregard %a+ instructions",
      "disregard %a+ %a+ instructions",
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

local function basename(path)
  return (path:match("[^/]*$"):lower())
end

function M.is_code(path)
  local name = basename(path)
  local ext = name:match("%.([%w]+)$")
  return CODE_NAMES[name] or (ext and CODE_EXT[ext]) or path:match("^bin/") ~= nil
end

function M.is_build(path)
  local name = basename(path)
  return BUILD_NAMES[name] or path == "build/init.lua" or path == "lazy.lua" or name:match("%.rockspec$") ~= nil or (path:match("^scripts?/") and name:match("%.sh$"))
end

local MAX_PER_RULE_FILE = 3

---@param signals vimmune.Signal[]
---@param seen table<string, integer>
local function scan_line(signals, seen, file, lnum, line, code)
  local lower = line:lower()
  for _, rule in ipairs(M.rules) do
    if (code or not rule.code) and (not rule.name or rule.name == basename(file)) then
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

local ORDER = { high = 1, medium = 2, low = 3 }
local PER_RULE = 5

-- A name as text. git allows line breaks in file names, which would let one
-- write its own lines into the prompt.
---@param name string
---@return string
function M.printable(name)
  return (name:gsub("%c", function(c)
    return ("\\x%02x"):format(c:byte())
  end))
end

-- Adds the names that are a sign of their own, makes every hit safe to print,
-- and puts the worst first, but only a few of each rule: whoever shows some of
-- them never drops what matters, for 30 screenshots that are binary files
---@param signals vimmune.Signal[]
---@param names string[] every file that was looked at
function M.finish(signals, names)
  for _, name in ipairs(names) do
    if name:find("%c") then
      signals[#signals + 1] = { rule = "name", severity = "high", label = "line break or control character in a file name", file = name }
    end
  end
  local at, count = {}, {}
  for i, s in ipairs(signals) do
    count[s.rule] = (count[s.rule] or 0) + 1
    at[s] = (count[s.rule] > PER_RULE and 1e8 or 0) + ORDER[s.severity] * 1e7 + i
    s.file, s.label = M.printable(s.file), M.printable(s.label)
  end
  table.sort(signals, function(a, b)
    return at[a] < at[b]
  end)
end

local ESCAPES = { t = "\t", n = "\n", r = "\r", a = "\a", b = "\b", f = "\f", v = "\v" }

-- A file name from a diff header, without git's quotes and the tab it puts
-- after names with spaces
---@return string? nil for /dev/null
local function header_name(text)
  local quoted = text:match('^"(.*)"\t?$')
  local name = quoted
      -- an escaped backslash becomes octal too, so that what follows it is not
      -- taken for an escape
      and quoted:gsub("\\([^%d])", function(c)
        return c == "\\" and "\\134" or ESCAPES[c] or c
      end):gsub("\\(%d%d%d)", function(oct)
        return string.char(tonumber(oct, 8))
      end)
    or text:gsub("\t$", "")
  return name:match("^[ab]/(.+)$")
end

-- How many lines to read before Neovim gets to draw
local BATCH = 2000

-- Scans the lines a diff adds. The line counts of each hunk tell what is
-- content, so an added line that looks like a header can't pass for one.
---@param diff string
---@param signals? vimmune.Signal[] added to
---@param breathe? fun()
---@return vimmune.Signal[]
function M.scan_diff(diff, signals, breathe)
  signals = signals or {}
  local seen, count = {}, 0
  local file, lnum, code, link = nil, 0, false, false
  local old, new = 0, 0 -- lines left in this hunk
  for line in (diff .. "\n"):gmatch("(.-)\n") do
    count = count + 1
    if breathe and count % BATCH == 0 then
      breathe()
    end
    if old > 0 or new > 0 then
      local kind = line:sub(1, 1)
      if kind == "+" then
        if file then
          scan_line(signals, seen, file, lnum, line:sub(2), code)
        end
        lnum, new = lnum + 1, new - 1
      elseif kind == "-" then
        old = old - 1
      elseif kind ~= "\\" then
        lnum, old, new = lnum + 1, old - 1, new - 1
      end
    elseif line:sub(1, 2) == "@@" then
      local o, start, n = line:match("^@@ %-%d+,?(%d*) %+(%d+),?(%d*) @@")
      old, lnum, new = tonumber(o) or 1, tonumber(start) or 0, tonumber(n) or 1
    elseif line:sub(1, 11) == "diff --git " then
      link = false
    elseif line == "new file mode 120000" then
      link = true
    elseif line:sub(1, 4) == "+++ " then
      file = header_name(line:sub(5))
      if link and file then
        signals[#signals + 1] = { rule = "link", severity = "medium", label = "link to another path", file = file }
      end
      code = file ~= nil and M.is_code(file)
    elseif line:match("^Binary files .* differ$") then
      local name = line:match(' and ("b/.*") differ$') or line:match(" and (b/.*) differ$")
      if name then
        signals[#signals + 1] = { rule = "binary", severity = "high", label = "binary file", file = header_name(name) }
      end
    end
  end
  return signals
end

-- Scans one file of an installed package. A link is reported and not
-- followed: it can point at your own files, and what it hits goes to the AI.
---@param dir string
---@param rel string
---@param signals vimmune.Signal[]
---@param seen table<string, integer>
---@param breathe? fun()
function M.scan_file(dir, rel, signals, seen, breathe)
  local path = dir .. "/" .. rel
  local stat = vim.uv.fs_lstat(path)
  if stat and stat.type == "link" then
    signals[#signals + 1] =
      { rule = "link", severity = "medium", label = "link to " .. (vim.uv.fs_readlink(path) or "?"), file = rel }
    return
  end
  local real, root = vim.uv.fs_realpath(path), vim.uv.fs_realpath(dir)
  if not stat or stat.type ~= "file" or not real or not vim.startswith(real, root .. "/") then
    return
  end
  local f = io.open(path, "rb")
  if not f then
    return
  end
  local data = f:read(512 * 1024) or ""
  f:close()
  if data:find("\0", 1, true) then
    signals[#signals + 1] = { rule = "binary", severity = "high", label = "binary file", file = rel }
    return
  end
  local code, lnum = M.is_code(rel), 0
  for line in (data .. "\n"):gmatch("(.-)\n") do
    lnum = lnum + 1
    scan_line(signals, seen, rel, lnum, line, code)
    if breathe and lnum % BATCH == 0 then
      breathe()
    end
  end
  if breathe then
    breathe()
  end
end

return M
