local git = require("review_mcp.git")
local treesitter = require("review_mcp.comments.treesitter")

local M = {}

local NS = vim.api.nvim_create_namespace("review_mcp_virtual")
local uv = vim.uv or vim.loop

---@param git_root string
---@return string
function M.storage_path(git_root)
  return vim.fn.stdpath("data") .. "/review-mcp/" .. git.repo_hash(git_root) .. ".json"
end

---@param git_root string
---@return table
function M.load(git_root)
  local empty = {
    version = 1,
    git_root = git_root,
    threads = {},
  }
  if not git_root or git_root == "" then
    return empty
  end

  local path = M.storage_path(git_root)
  local f = io.open(path, "r")
  if not f then
    return empty
  end
  local content = f:read("*a")
  f:close()
  if not content or content == "" then
    return empty
  end

  local ok, decoded = pcall(vim.json.decode, content)
  if not ok or type(decoded) ~= "table" then
    return empty
  end

  return {
    version = decoded.version or 1,
    git_root = decoded.git_root or git_root,
    threads = type(decoded.threads) == "table" and decoded.threads or {},
  }
end

---@param git_root string
---@param data table
---@return boolean ok
---@return string|nil err
function M.save(git_root, data)
  if not git_root or git_root == "" then
    return false, "Missing git_root"
  end

  local path = M.storage_path(git_root)
  local dir = vim.fn.fnamemodify(path, ":h")
  vim.fn.mkdir(dir, "p")

  local payload = {
    version = (data and data.version) or 1,
    git_root = (data and data.git_root) or git_root,
    threads = (data and type(data.threads) == "table") and data.threads or {},
  }

  local ok_enc, encoded = pcall(vim.json.encode, payload)
  if not ok_enc or not encoded then
    return false, "Failed to encode virtual comments JSON"
  end

  local tmp = path .. ".tmp." .. tostring(vim.fn.getpid())
  local f, open_err = io.open(tmp, "w")
  if f then
    local ok_w, write_err = f:write(encoded)
    f:close()
    if ok_w then
      local ok_rn = uv and uv.fs_rename and uv.fs_rename(tmp, path)
      if ok_rn then
        return true, nil
      end
      os.remove(tmp)
    else
      os.remove(tmp)
      return false, tostring(write_err)
    end
  end

  local direct, derr = io.open(path, "w")
  if not direct then
    return false, tostring(derr or open_err)
  end
  local ok_w, write_err = direct:write(encoded)
  direct:close()
  if not ok_w then
    return false, tostring(write_err)
  end
  return true, nil
end

---@param git_root string
---@param file? string
---@return table[]
function M.list(git_root, file)
  local data = M.load(git_root)
  if not file or file == "" then
    return vim.deepcopy(data.threads)
  end

  local rel = git.rel_path(git_root, file)
  local out = {}
  for _, t in ipairs(data.threads) do
    if t.file == rel then
      out[#out + 1] = vim.deepcopy(t)
    end
  end
  return out
end

---@param threads table[]
---@param base_id string
---@return string
local function unique_id(threads, base_id)
  local used = {}
  for _, t in ipairs(threads) do
    if t.id then
      used[t.id] = true
    end
  end
  if not used[base_id] then
    return base_id
  end
  local n = 2
  while used[base_id .. "#" .. n] do
    n = n + 1
  end
  return base_id .. "#" .. n
end

---@param git_root string
---@param file string
---@param side string|nil
---@param start_line integer
---@param end_line integer|nil
---@param body string
---@param opts? { author?: "user"|"agent", model?: string, effort?: string }
---@return table
function M.add_comment(git_root, file, side, start_line, end_line, body, opts)
  opts = opts or {}
  local data = M.load(git_root)
  local rel = git.rel_path(git_root, file)
  local norm_side = side or "modified"
  local s = math.max(1, math.floor(tonumber(start_line) or 1))
  local e = math.max(s, math.floor(tonumber(end_line) or s))
  local base_id = "virtual:" .. rel .. ":" .. norm_side .. ":" .. s

  local thread = {
    id = unique_id(data.threads, base_id),
    source = "virtual",
    file = rel,
    side = norm_side,
    start_line = s,
    end_line = e,
    target_line = s,
    entries = {
      {
        author = opts.author or "user",
        model = opts.model,
        effort = opts.effort,
        body = tostring(body or ""),
        start_line = s,
        end_line = e,
      },
    },
  }

  data.threads[#data.threads + 1] = thread
  M.save(git_root, data)
  return vim.deepcopy(thread)
end

---@param git_root string
---@param file string
---@param side string|nil
---@param line integer
---@param body string
---@param opts? { author?: "user"|"agent", model?: string, effort?: string }
---@return table|nil thread
---@return string|nil err
function M.reply_comment(git_root, file, side, line, body, opts)
  opts = opts or {}
  local data = M.load(git_root)
  local rel = git.rel_path(git_root, file)
  local norm_side = side or "modified"
  local ln = math.floor(tonumber(line) or 1)

  for _, t in ipairs(data.threads) do
    if t.file == rel and t.side == norm_side and ln >= t.start_line and ln <= t.end_line then
      t.entries = type(t.entries) == "table" and t.entries or {}
      t.entries[#t.entries + 1] = {
        author = opts.author or "user",
        model = opts.model,
        effort = opts.effort,
        body = tostring(body or ""),
        start_line = t.start_line,
        end_line = t.end_line,
      }
      M.save(git_root, data)
      return vim.deepcopy(t), nil
    end
  end

  return nil, "No virtual review thread found at " .. rel .. ":" .. tostring(ln)
end

---@param git_root string
---@param file string
---@param side string|nil
---@param line integer
---@return boolean ok
---@return table|string removed_or_err
function M.resolve_comment(git_root, file, side, line)
  local data = M.load(git_root)
  local rel = git.rel_path(git_root, file)
  local norm_side = side or "modified"
  local ln = math.floor(tonumber(line) or 1)

  for idx, t in ipairs(data.threads) do
    if t.file == rel and t.side == norm_side and ln >= t.start_line and ln <= t.end_line then
      local removed = table.remove(data.threads, idx)
      M.save(git_root, data)
      return true, removed
    end
  end

  return false, "No virtual review thread found at " .. rel .. ":" .. tostring(ln)
end

---@param git_root string
---@param file? string
---@return integer
function M.clear_all(git_root, file)
  local data = M.load(git_root)
  if not file or file == "" then
    local count = #data.threads
    data.threads = {}
    M.save(git_root, data)
    return count
  end

  local rel = git.rel_path(git_root, file)
  local kept = {}
  local removed = 0
  for _, t in ipairs(data.threads) do
    if t.file == rel then
      removed = removed + 1
    else
      kept[#kept + 1] = t
    end
  end
  data.threads = kept
  M.save(git_root, data)
  return removed
end

---@param bufnr integer
---@param git_root string
---@param file string
---@param side string|nil
function M.render_buffer(bufnr, git_root, file, side)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return
  end

  vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)
  local line_count = vim.api.nvim_buf_line_count(bufnr)
  if line_count == 0 then
    return
  end

  local norm_side = side or "modified"
  local threads = M.list(git_root, file)
  for _, t in ipairs(threads) do
    if (t.side or "modified") == norm_side then
      local virt_lines = {}
      for _, entry in ipairs(t.entries or {}) do
        local header = treesitter.format_header(entry.author, entry.model, entry.effort)
        local hl = (entry.author == "agent") and "ReviewMcpAgentHeader" or "ReviewMcpUserHeader"
        local body_text = tostring(entry.body or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
        local body_lines = vim.split(body_text, "\n", { plain = true })

        local first = body_lines[1] or ""
        local header_chunks = {
          { "│ ", "ReviewMcpVirtualBorder" },
          { header, hl },
        }
        if first ~= "" then
          header_chunks[#header_chunks + 1] = { " " .. first, "ReviewMcpBody" }
        end
        virt_lines[#virt_lines + 1] = header_chunks

        for i = 2, #body_lines do
          virt_lines[#virt_lines + 1] = {
            { "│ ", "ReviewMcpVirtualBorder" },
            { "  " .. body_lines[i], "ReviewMcpBody" },
          }
        end
      end

      if #virt_lines > 0 then
        local row = math.max(0, math.min(line_count - 1, (tonumber(t.start_line) or 1) - 1))
        pcall(vim.api.nvim_buf_set_extmark, bufnr, NS, row, 0, {
          virt_lines = virt_lines,
          virt_lines_above = true,
        })
      end
    end
  end
end

return M
