local git = require("review_mcp.git")
local codediff = require("review_mcp.codediff")
local scanner = require("review_mcp.comments.scanner")

local M = {}

local function thread_line(thread)
  return tonumber(thread.target_line or thread.start_line or thread.line) or 1
end

local function thread_entries(thread)
  if type(thread.entries) == "table" then
    return thread.entries
  end
  if type(thread.messages) == "table" then
    return thread.messages
  end
  if type(thread.comments) == "table" then
    return thread.comments
  end
  return {}
end

local function thread_tag(thread)
  local entries = thread_entries(thread)
  if #entries > 0 then
    local last = entries[#entries]
    local author = type(last.author) == "string" and last.author:lower() or ""
    if author == "agent" then
      return "AGENT"
    end
  end
  local author = type(thread.author) == "string" and thread.author:lower() or ""
  if author == "agent" then
    return "AGENT"
  end
  return "REVIEW"
end

local function thread_preview(thread)
  local body = ""
  local entries = thread_entries(thread)
  if #entries > 0 and type(entries[#entries].body) == "string" then
    body = entries[#entries].body
  elseif type(thread.body) == "string" then
    body = thread.body
  end
  local first_line = body:match("^([^\r\n]*)") or ""
  return vim.trim(first_line)
end

local function sort_threads(threads)
  table.sort(threads, function(a, b)
    local fa = a.file or ""
    local fb = b.file or ""
    if fa ~= fb then
      return fa < fb
    end
    local la = thread_line(a)
    local lb = thread_line(b)
    if la ~= lb then
      return la < lb
    end
    return (a.side or "") < (b.side or "")
  end)
  return threads
end

local function resolve_context()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local session = codediff.get_session(cur_tab)
  local cur_line = vim.api.nvim_win_get_cursor(0)[1]

  if session and session.git_root then
    local root = git.get_root(session.git_root) or session.git_root
    local cur_win = vim.api.nvim_get_current_win()
    local cur_buf = vim.api.nvim_get_current_buf()
    local orig = session.original or {}
    local mod = session.modified or {}
    local raw_path = ""
    if cur_win == orig.winid or cur_buf == orig.bufnr then
      raw_path = orig.path or ""
    elseif cur_win == mod.winid or cur_buf == mod.bufnr then
      raw_path = mod.path or ""
    else
      raw_path = mod.path or orig.path or ""
      cur_line = 0
    end
    local file = raw_path ~= "" and git.rel_path(root, raw_path) or ""
    return {
      git_root = root,
      file = file,
      line = cur_line,
      in_codediff = true,
      tabpage = cur_tab,
    }
  end

  local name = vim.api.nvim_buf_get_name(0)
  local root = git.get_root(name ~= "" and name or vim.fn.getcwd())
  if not root then
    return nil, "Not inside a git repository or codediff session"
  end
  local file = (name ~= "" and vim.bo.buftype == "") and git.rel_path(root, name) or ""
  return {
    git_root = root,
    file = file,
    line = cur_line,
    in_codediff = false,
    tabpage = cur_tab,
  }
end

local function scan_for_context(ctx)
  local opts = {}
  local cd_tab = ctx.in_codediff and ctx.tabpage or codediff.find_tab_for_repo(ctx.git_root)
  if cd_tab then
    local files = codediff.get_files(cd_tab)
    if type(files) == "table" and #files > 0 then
      local paths = {}
      for _, entry in ipairs(files) do
        if type(entry) == "table" and entry.path and entry.path ~= "" then
          table.insert(paths, entry.path)
        end
      end
      if #paths > 0 then
        opts.files = paths
      end
    end
  end
  local threads = scanner.scan_repo(ctx.git_root, opts) or {}
  return sort_threads(threads)
end

local function jump_to_thread(ctx, thread)
  local line = thread_line(thread)
  local side = thread.side or "modified"

  if ctx.in_codediff then
    local jumped = codediff.jump_to({
      side = side,
      line = line,
      col = 1,
      path = thread.file,
      tabpage = ctx.tabpage,
    })
    if jumped then
      return true
    end
  end

  if thread.file and thread.file ~= "" then
    local full_path = ctx.git_root .. "/" .. thread.file
    vim.cmd("edit " .. vim.fn.fnameescape(full_path))
    local max_line = math.max(1, vim.api.nvim_buf_line_count(0))
    local clamped = math.max(1, math.min(line, max_line))
    pcall(vim.api.nvim_win_set_cursor, 0, { clamped, 0 })
    return true
  end

  return false
end

function M.next_comment()
  local ctx, err = resolve_context()
  if not ctx then
    vim.notify("review-mcp: " .. tostring(err), vim.log.levels.WARN)
    return nil
  end

  local threads = scan_for_context(ctx)
  if #threads == 0 then
    vim.notify("review-mcp: no review comments found", vim.log.levels.INFO)
    return nil
  end

  local target
  for _, thread in ipairs(threads) do
    local f = thread.file or ""
    local l = thread_line(thread)
    if f > ctx.file or (f == ctx.file and l > ctx.line) then
      target = thread
      break
    end
  end
  if not target then
    target = threads[1]
  end

  jump_to_thread(ctx, target)
  return target
end

function M.prev_comment()
  local ctx, err = resolve_context()
  if not ctx then
    vim.notify("review-mcp: " .. tostring(err), vim.log.levels.WARN)
    return nil
  end

  local threads = scan_for_context(ctx)
  if #threads == 0 then
    vim.notify("review-mcp: no review comments found", vim.log.levels.INFO)
    return nil
  end

  local target
  for i = #threads, 1, -1 do
    local thread = threads[i]
    local f = thread.file or ""
    local l = thread_line(thread)
    if f < ctx.file or (f == ctx.file and l < ctx.line) then
      target = thread
      break
    end
  end
  if not target then
    target = threads[#threads]
  end

  jump_to_thread(ctx, target)
  return target
end

function M.open_list()
  local ctx, err = resolve_context()
  if not ctx then
    vim.notify("review-mcp: " .. tostring(err), vim.log.levels.WARN)
    return {}
  end

  local threads = scan_for_context(ctx)
  local items = {}
  for _, thread in ipairs(threads) do
    local line = thread_line(thread)
    local source = thread.source or "inline"
    local tag = thread_tag(thread)
    local preview = thread_preview(thread)
    local file = thread.file or ""
    table.insert(items, {
      filename = file ~= "" and (ctx.git_root .. "/" .. file) or "",
      lnum = line,
      col = 1,
      text = string.format("[%s] (%s) %s:%d %s", tag, source, file, line, preview),
    })
  end

  vim.fn.setqflist({}, " ", {
    title = "review-mcp comments",
    items = items,
  })

  if #items == 0 then
    vim.notify("review-mcp: no review comments found", vim.log.levels.INFO)
  end
  vim.cmd("copen")
  return items
end

return M
