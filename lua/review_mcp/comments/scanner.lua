local config = require("review_mcp.config")
local git = require("review_mcp.git")
local treesitter = require("review_mcp.comments.treesitter")
local virtual = require("review_mcp.comments.virtual")

local M = {}

local uv = vim.uv or vim.loop

---@param git_root string
---@return string
local function canonicalize_root(git_root)
  local real = uv and uv.fs_realpath and uv.fs_realpath(git_root) or nil
  if not real or real == "" then
    real = vim.fn.fnamemodify(git_root, ":p")
  end
  real = real:gsub("\\", "/"):gsub("/+$", "")
  if real == "" then
    return "/"
  end
  return real
end

---@param root string
---@param rel string
---@return string
local function join_path(root, rel)
  if root == "/" then
    return "/" .. rel
  end
  return root .. "/" .. rel
end

---@param abs_path string
---@return string[]|nil
local function read_disk_lines(abs_path)
  local stat = uv and uv.fs_stat and uv.fs_stat(abs_path) or nil
  if not stat or stat.type ~= "file" then
    return nil
  end

  local f = io.open(abs_path, "rb")
  if not f then
    return nil
  end
  local content = f:read("*a")
  f:close()
  if not content then
    return nil
  end

  -- Skip binary files cleanly.
  local probe = content:sub(1, 8192)
  if probe:find("\0", 1, true) then
    return nil
  end

  if content == "" then
    return {}
  end

  local normalized = content:gsub("\r\n", "\n"):gsub("\r", "\n")
  if normalized:sub(-1) == "\n" then
    normalized = normalized:sub(1, -2)
  end
  return vim.split(normalized, "\n", { plain = true })
end

---@param root string
---@return table<string, integer>
local function map_loaded_buffers(root)
  local map = {}
  local prefix = (root == "/") and "/" or (root .. "/")
  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_valid(bufnr) and vim.api.nvim_buf_is_loaded(bufnr) then
      if vim.bo[bufnr].buftype == "" then
        local name = vim.api.nvim_buf_get_name(bufnr)
        if name ~= "" and not name:match("^%a[%w+.-]*://") then
          local norm = (uv and uv.fs_realpath and uv.fs_realpath(name)) or name
          norm = norm:gsub("\\", "/")
          if norm:sub(1, #prefix) == prefix then
            local rel = git.rel_path(root, norm)
            if rel ~= "" then
              map[rel] = bufnr
            end
          end
        end
      end
    end
  end
  return map
end

---@param abs_path string
---@return integer
local function ensure_loaded_buffer(abs_path)
  local bufnr = vim.fn.bufadd(abs_path)
  if not vim.api.nvim_buf_is_loaded(bufnr) then
    vim.fn.bufload(bufnr)
  end
  if vim.bo[bufnr].filetype == "" then
    local ft = vim.filetype.match({ buf = bufnr, filename = abs_path })
    if ft and ft ~= "" then
      vim.bo[bufnr].filetype = ft
    end
  end
  return bufnr
end

---@param git_root string
---@param opts? { file?: string, files?: string[] }
---@return table[]
function M.scan_repo(git_root, opts)
  opts = opts or {}
  if not git_root or git_root == "" then
    return {}
  end

  local root = canonicalize_root(git_root)
  local radius = config.get().context_radius or 5
  local loaded_bufs = map_loaded_buffers(root)

  local candidates = {}
  local seen = {}
  local function add_candidate(path)
    if not path or path == "" then
      return
    end
    local rel = git.rel_path(root, path)
    if rel ~= "" and not seen[rel] then
      seen[rel] = true
      candidates[#candidates + 1] = rel
    end
  end

  if opts.file and opts.file ~= "" then
    add_candidate(opts.file)
  else
    if type(opts.files) == "table" then
      for _, f in ipairs(opts.files) do
        add_candidate(f)
      end
    end
    for _, item in ipairs(git.get_changed_files(root)) do
      add_candidate(item.path)
    end
    for rel in pairs(loaded_bufs) do
      add_candidate(rel)
    end
  end

  local results = {}
  local lines_cache = {}

  for _, rel in ipairs(candidates) do
    local bufnr = loaded_bufs[rel]
    local lines = nil
    if bufnr then
      lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    else
      lines = read_disk_lines(join_path(root, rel))
    end

    if lines then
      lines_cache[rel] = lines
      local cs_override = nil
      if bufnr then
        cs_override = treesitter.get_commentstring(bufnr, 0, 0)
      end
      local file_threads = treesitter.parse_lines(lines, rel, cs_override)
      for _, t in ipairs(file_threads) do
        t.context = git.get_context_snippet(lines, t.target_line, radius)
        results[#results + 1] = t
      end
    end
  end

  local vthreads = virtual.list(root, opts.file)
  for _, vt in ipairs(vthreads) do
    local lines = lines_cache[vt.file]
    if not lines and (vt.side or "modified") ~= "original" then
      local bufnr = loaded_bufs[vt.file]
      if bufnr then
        lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      else
        lines = read_disk_lines(join_path(root, vt.file))
      end
      if lines then
        lines_cache[vt.file] = lines
      end
    end
    if lines and #lines > 0 then
      vt.context = git.get_context_snippet(lines, vt.target_line or vt.start_line, radius)
    else
      vt.context = vt.context or ""
    end
    results[#results + 1] = vt
  end

  table.sort(results, function(a, b)
    if a.file ~= b.file then
      return a.file < b.file
    end
    if a.start_line ~= b.start_line then
      return a.start_line < b.start_line
    end
    return (a.id or "") < (b.id or "")
  end)

  return results
end

---@param git_root string
---@param action "add"|"reply"|"resolve"
---@param params table
---@return boolean ok
---@return table|string result_or_err
function M.apply_mutation(git_root, action, params)
  if not git_root or git_root == "" then
    return false, "Missing git_root"
  end
  if action ~= "add" and action ~= "reply" and action ~= "resolve" then
    return false, "Unsupported action: " .. tostring(action)
  end
  if type(params) ~= "table" or not params.file or params.file == "" then
    return false, "Missing params.file"
  end

  local root = canonicalize_root(git_root)
  local rel = git.rel_path(root, params.file)
  local abs = join_path(root, rel)
  local side = params.side or "modified"
  local line = math.max(1, math.floor(tonumber(params.line) or 1))
  local end_line = math.max(line, math.floor(tonumber(params.end_line) or line))
  local author = params.author or "agent"
  local save = config.get().auto_save == true
  local write_opts = {
    author = author,
    model = params.model,
    effort = params.effort,
    save = save,
  }

  local bufnr = nil
  local inline_available = false
  local fallback_reason = nil
  if side == "original" then
    fallback_reason = "original_pane"
  elseif not git.file_exists(root, rel) then
    fallback_reason = "file_removed"
  else
    bufnr = ensure_loaded_buffer(abs)
    local row_0idx = math.max(0, line - 1)
    if not treesitter.has_treesitter(bufnr, row_0idx, 0) then
      fallback_reason = "no_treesitter"
    else
      local cs = treesitter.get_commentstring(bufnr, row_0idx, 0)
      if cs ~= nil then
        inline_available = true
      else
        fallback_reason = "no_commentstring"
      end
    end
  end

  if action == "add" then
    if inline_available and bufnr then
      local ok, res = treesitter.insert_comment(bufnr, line, params.body or "", write_opts)
      if not ok then
        return false, res
      end
      return true, {
        ok = true,
        mode = "inline",
        file = rel,
        start_line = res.start_line,
        end_line = res.end_line,
        lang = res.lang,
        save_error = res.save_error,
      }
    end
    local thread = virtual.add_comment(root, rel, side, line, end_line, params.body or "", {
      author = author,
      model = params.model,
      effort = params.effort,
    })
    return true, {
      ok = true,
      mode = "virtual",
      file = rel,
      start_line = thread.start_line,
      end_line = thread.end_line,
      fallback_reason = fallback_reason,
    }
  end

  if action == "reply" then
    if inline_available and bufnr then
      local ok, res = treesitter.reply_thread(bufnr, line, params.body or "", write_opts)
      if ok then
        return true, {
          ok = true,
          mode = "inline",
          file = rel,
          start_line = res.start_line,
          end_line = res.end_line,
          lang = res.lang,
          save_error = res.save_error,
        }
      end
      local vthread = virtual.reply_comment(root, rel, side, line, params.body or "", {
        author = author,
        model = params.model,
        effort = params.effort,
      })
      if vthread then
        return true, {
          ok = true,
          mode = "virtual",
          file = rel,
          start_line = vthread.start_line,
          end_line = vthread.end_line,
        }
      end
      return false, res
    end
    local vthread, verr = virtual.reply_comment(root, rel, side, line, params.body or "", {
      author = author,
      model = params.model,
      effort = params.effort,
    })
    if not vthread then
      return false, verr
    end
    return true, {
      ok = true,
      mode = "virtual",
      file = rel,
      start_line = vthread.start_line,
      end_line = vthread.end_line,
    }
  end

  -- action == "resolve"
  if inline_available and bufnr then
    local ok, res = treesitter.resolve_thread(bufnr, line, { save = save })
    if ok then
      return true, {
        ok = true,
        mode = "inline",
        file = rel,
        start_line = res.start_line,
        end_line = res.end_line,
      }
    end
    local vok, removed = virtual.resolve_comment(root, rel, side, line)
    if vok then
      return true, {
        ok = true,
        mode = "virtual",
        file = rel,
        start_line = removed.start_line,
        end_line = removed.end_line,
      }
    end
    return false, res
  end

  local vok, removed_or_err = virtual.resolve_comment(root, rel, side, line)
  if not vok then
    return false, removed_or_err
  end
  return true, {
    ok = true,
    mode = "virtual",
    file = rel,
    start_line = removed_or_err.start_line,
    end_line = removed_or_err.end_line,
  }
end

return M
