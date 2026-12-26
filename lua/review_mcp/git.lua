local M = {}

local uv = vim.uv or vim.loop

---@param path string
---@return string
local function normalize_slashes(path)
  return (path:gsub("\\", "/"))
end

---@param path string
---@return string
local function strip_trailing_slash(path)
  local normalized = normalize_slashes(path)
  if normalized == "" then
    return ""
  end
  local stripped = normalized:gsub("/+$", "")
  if stripped == "" then
    return "/"
  end
  return stripped
end

---@param path string
---@return string
local function canonicalize(path)
  if not path or path == "" then
    return ""
  end
  local real = uv and uv.fs_realpath and uv.fs_realpath(path) or nil
  if not real or real == "" then
    real = vim.fn.fnamemodify(path, ":p")
  end
  return strip_trailing_slash(real)
end

---@param args string[]
---@return vim.SystemCompleted|nil
local function run_git(args)
  local ok, obj = pcall(vim.system, args, { text = true, timeout = 5000 })
  if not ok or not obj then
    return nil
  end
  local ok_wait, res = pcall(obj.wait, obj)
  if not ok_wait or not res then
    return nil
  end
  return res
end

---@param code string
---@return string
local function normalize_status(code)
  if code == "M" or code == "A" or code == "D" or code == "R" or code == "?" then
    return code
  end
  if code == "C" then
    return "R"
  end
  if code == "T" then
    return "M"
  end
  return "M"
end

---@param x string
---@param y string
---@return string
local function conflict_status(x, y)
  if (x == "D" and y == "D") or (x == "D" and y == "U") or (x == "U" and y == "D") then
    return "D"
  end
  if (x == "A" and y == "A") or (x == "A" and y == "U") or (x == "U" and y == "A") then
    return "A"
  end
  return "M"
end

---@param x string
---@param y string
---@return boolean
local function is_conflict(x, y)
  return (x == "U" or y == "U")
    or (x == "D" and y == "D")
    or (x == "A" and y == "A")
end

---@param path? string
---@return string|nil
function M.get_root(path)
  local target = path
  if not target or target == "" then
    local bufname = vim.api.nvim_buf_get_name(0)
    if bufname ~= "" and not bufname:match("^%a[%w+.-]*://") then
      target = bufname
    else
      target = vim.fn.getcwd()
    end
  end

  if target:match("^%a[%w+.-]*://") then
    return nil
  end

  local dir = target
  local stat = uv and uv.fs_stat and uv.fs_stat(target) or nil
  if stat then
    if stat.type ~= "directory" then
      dir = vim.fn.fnamemodify(target, ":h")
    end
  else
    -- Path may point to a deleted file; inspect parent directory if present.
    local parent = vim.fn.fnamemodify(target, ":h")
    if parent ~= "" and parent ~= target then
      dir = parent
    end
  end

  local res = run_git({ "git", "-C", dir, "rev-parse", "--show-toplevel" })
  if not res or res.code ~= 0 or not res.stdout then
    return nil
  end

  local root = res.stdout:gsub("[\r\n]+$", "")
  if root == "" then
    return nil
  end
  return canonicalize(root)
end

---@param git_root string
---@return string|nil
function M.get_head_sha(git_root)
  if not git_root or git_root == "" then
    return nil
  end
  local res = run_git({ "git", "-C", git_root, "rev-parse", "HEAD" })
  if not res or res.code ~= 0 or not res.stdout then
    return nil
  end
  local sha = res.stdout:gsub("[\r\n]+$", "")
  if sha == "" then
    return nil
  end
  return sha
end

---@param git_root string
---@return table[]
function M.get_changed_files(git_root)
  if not git_root or git_root == "" then
    return {}
  end
  local res = run_git({ "git", "-C", git_root, "status", "--porcelain=v1", "-z", "-uall" })
  if not res or res.code ~= 0 or not res.stdout or res.stdout == "" then
    return {}
  end

  local entries = {}
  local tokens = {}
  local stdout = res.stdout
  local idx = 1
  local len = #stdout
  while idx <= len do
    local nul = stdout:find("\0", idx, true)
    if not nul then
      local tail = stdout:sub(idx)
      if tail ~= "" then
        tokens[#tokens + 1] = tail
      end
      break
    end
    tokens[#tokens + 1] = stdout:sub(idx, nul - 1)
    idx = nul + 1
  end

  local i = 1
  while i <= #tokens do
    local tok = tokens[i]
    if #tok >= 4 then
      local x = tok:sub(1, 1)
      local y = tok:sub(2, 2)
      local file_path = normalize_slashes(tok:sub(4))
      local old_path = nil
      if x == "R" or x == "C" or y == "R" or y == "C" then
        i = i + 1
        if tokens[i] then
          old_path = normalize_slashes(tokens[i])
        end
      end

      if x == "?" and y == "?" then
        entries[#entries + 1] = {
          path = file_path,
          old_path = nil,
          group = "unstaged",
          status = "?",
        }
      elseif x == "!" and y == "!" then
        -- Ignore untracked ignored entries.
      elseif is_conflict(x, y) then
        entries[#entries + 1] = {
          path = file_path,
          old_path = old_path,
          group = "conflicts",
          status = conflict_status(x, y),
        }
      else
        if x ~= " " and x ~= "?" then
          entries[#entries + 1] = {
            path = file_path,
            old_path = old_path,
            group = "staged",
            status = normalize_status(x),
          }
        end
        if y ~= " " and y ~= "?" then
          entries[#entries + 1] = {
            path = file_path,
            old_path = nil,
            group = "unstaged",
            status = normalize_status(y),
          }
        end
      end
    end
    i = i + 1
  end

  return entries
end

---@param git_root string
---@return string
function M.repo_hash(git_root)
  local canonical = canonicalize(git_root)
  return vim.fn.sha256(canonical):lower():sub(1, 16)
end

---@param git_root string
---@param abs_or_rel string
---@return string
function M.rel_path(git_root, abs_or_rel)
  if not abs_or_rel or abs_or_rel == "" then
    return ""
  end

  local p = normalize_slashes(abs_or_rel)
  while p:sub(1, 2) == "./" do
    p = p:sub(3)
  end

  if git_root and git_root ~= "" then
    local raw_root = strip_trailing_slash(git_root)
    local canon_root = canonicalize(git_root)

    local function strip_root(candidate, root)
      if root == "" then
        return nil
      end
      if root == "/" then
        if candidate:sub(1, 1) == "/" then
          return candidate:sub(2)
        end
        return nil
      end
      local prefix = root .. "/"
      if candidate:sub(1, #prefix) == prefix then
        return candidate:sub(#prefix + 1)
      end
      if candidate == root then
        return ""
      end
      return nil
    end

    local stripped = strip_root(p, canon_root) or strip_root(p, raw_root)
    if not stripped and p:sub(1, 1) == "/" then
      local real_p = uv and uv.fs_realpath and uv.fs_realpath(p) or nil
      if real_p then
        stripped = strip_root(normalize_slashes(real_p), canon_root)
      else
        local parent = normalize_slashes(vim.fn.fnamemodify(p, ":h"))
        local base = vim.fn.fnamemodify(p, ":t")
        local real_parent = uv and uv.fs_realpath and uv.fs_realpath(parent) or nil
        if real_parent then
          local joined = strip_trailing_slash(real_parent) .. "/" .. base
          stripped = strip_root(joined, canon_root)
        end
      end
    end

    if stripped ~= nil then
      p = stripped
    end
  end

  while p:sub(1, 2) == "./" do
    p = p:sub(3)
  end
  return p
end

---@param git_root string
---@param rel_path string
---@return boolean
function M.file_exists(git_root, rel_path)
  if not git_root or git_root == "" or not rel_path or rel_path == "" then
    return false
  end
  local canon = canonicalize(git_root)
  local rel = M.rel_path(canon, rel_path)
  if rel == "" then
    return false
  end
  local full = (canon == "/" and "" or canon) .. "/" .. rel
  local stat = uv and uv.fs_stat and uv.fs_stat(full) or nil
  return stat ~= nil and stat.type == "file"
end

---@param lines string[]
---@param target_line integer
---@param radius? integer
---@return string
function M.get_context_snippet(lines, target_line, radius)
  if type(lines) ~= "table" or #lines == 0 then
    return ""
  end
  local r = tonumber(radius)
  if r == nil then
    r = 5
  end
  r = math.max(0, math.floor(r))

  local target = tonumber(target_line) or 1
  target = math.max(1, math.min(#lines, math.floor(target)))

  local start_line = math.max(1, target - r)
  local end_line = math.min(#lines, target + r)
  local width = #tostring(end_line)

  local out = {}
  for i = start_line, end_line do
    out[#out + 1] = string.format("%" .. width .. "d: %s", i, lines[i] or "")
  end
  return table.concat(out, "\n")
end

return M
