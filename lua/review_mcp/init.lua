local config = require("review_mcp.config")
local git = require("review_mcp.git")
local codediff = require("review_mcp.codediff")
local ipc = require("review_mcp.ipc")
local float = require("review_mcp.ui.float")
local list = require("review_mcp.ui.list")
local installer = require("review_mcp.installer")
local scanner = require("review_mcp.comments.scanner")
local virtual = require("review_mcp.comments.virtual")

local M = {}

local initialized = false

local function setup_highlights()
  vim.api.nvim_set_hl(0, "ReviewMcpUserHeader", { fg = "#e5c07b", bold = true, default = true })
  vim.api.nvim_set_hl(0, "ReviewMcpAgentHeader", { fg = "#61afef", bold = true, default = true })
  vim.api.nvim_set_hl(0, "ReviewMcpBody", { fg = "#abb2bf", italic = true, default = true })
  vim.api.nvim_set_hl(0, "ReviewMcpVirtualBorder", { fg = "#5c6370", default = true })
end

local function ensure_initialized()
  if not initialized then
    M.setup({})
  end
end

local function should_auto_start_ipc()
  local cfg = config.get()
  if type(cfg) == "table" and cfg.auto_start_ipc == false then
    return false
  end
  return true
end

local function resolve_git_root()
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local session = codediff.get_session(cur_tab)
  if session and session.git_root then
    return git.get_root(session.git_root) or session.git_root, cur_tab, session
  end
  local name = vim.api.nvim_buf_get_name(0)
  local root = git.get_root(name ~= "" and name or vim.fn.getcwd())
  return root, nil, nil
end

local function thread_line(thread)
  return tonumber(thread.target_line or thread.start_line or thread.line) or 1
end

local FALLBACK_REASONS = {
  original_pane = "original diff pane",
  file_removed = "removed file",
  no_treesitter = "no Treesitter parser installed for filetype",
  no_commentstring = "no commentstring available",
}

local function apply_and_refresh(target, action, params)
  local ok, res = scanner.apply_mutation(target.git_root, action, params)
  if not ok then
    vim.notify("review-mcp: " .. tostring(res), vim.log.levels.ERROR)
    return false, res
  end
  if type(res) == "table" and res.save_error then
    vim.notify("review-mcp: comment updated in buffer, but failed to save file: " .. tostring(res.save_error), vim.log.levels.WARN)
  elseif action == "add" and type(res) == "table" and res.mode == "virtual" then
    local reason = FALLBACK_REASONS[res.fallback_reason] or tostring(res.fallback_reason or "fallback")
    vim.notify("review-mcp: saved as virtual comment (" .. reason .. "); not written to source file", vim.log.levels.INFO)
  end
  codediff.refresh_repo(target.git_root)
  local file = (type(res) == "table" and res.file) or target.file
  if type(file) == "string" and file ~= "" then
    codediff.rerender_file(target.git_root, file)
  end
  return true, res
end

local function tab_actions()
  return {
    comment = function(opts)
      M.comment(opts)
    end,
    reply = function(opts)
      M.reply(opts)
    end,
    resolve = function(opts)
      M.resolve(opts)
    end,
    next_comment = function()
      M.next_comment()
    end,
    prev_comment = function()
      M.prev_comment()
    end,
    list = function()
      M.list_comments()
    end,
    start_review = function(opts)
      M.start_review(opts)
    end,
  }
end

function M.setup(opts)
  config.setup(opts or {})
  setup_highlights()

  local hl_group = vim.api.nvim_create_augroup("review_mcp_highlights", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = hl_group,
    callback = setup_highlights,
  })

  codediff.setup_autocmds({
    on_open = function(data)
      local tabpage = data and data.tabpage
      if not tabpage then
        return
      end
      codediff.register_tab_keymaps(tabpage, tab_actions())
      if should_auto_start_ipc() then
        local ok, session = codediff.validate_head_session(tabpage)
        if ok and session and session.git_root then
          local root = git.get_root(session.git_root) or session.git_root
          ipc.start(root)
        end
      end
    end,
    on_render = function(data)
      codediff.render_tab(data)
      if should_auto_start_ipc() and data and data.tabpage then
        local ok, session = codediff.validate_head_session(data.tabpage)
        if ok and session and session.git_root then
          local root = git.get_root(session.git_root) or session.git_root
          ipc.start(root)
        end
      end
    end,
    on_close = function(_data)
      -- Keep IPC running until VimLeavePre so agents or other tabs stay connected.
    end,
  })

  initialized = true
end

function M.comment(opts)
  opts = opts or {}
  ensure_initialized()

  local target, err = codediff.resolve_cursor_target(opts)
  if not target then
    vim.notify("review-mcp: " .. tostring(err), vim.log.levels.WARN)
    return false, err
  end

  local function do_add(body)
    return apply_and_refresh(target, "add", {
      file = target.file,
      line = target.line,
      end_line = target.end_line,
      side = target.side,
      body = body,
      author = "user",
    })
  end

  if type(opts.body) == "string" and vim.trim(opts.body) ~= "" then
    return do_add(opts.body)
  end

  return float.open_composer({
    title = "Review Comment (" .. target.file .. ":" .. target.line .. ")",
  }, do_add)
end

function M.reply(opts)
  opts = opts or {}
  ensure_initialized()

  local target, err = codediff.resolve_cursor_target(opts)
  if not target then
    vim.notify("review-mcp: " .. tostring(err), vim.log.levels.WARN)
    return false, err
  end

  local function do_reply(body)
    return apply_and_refresh(target, "reply", {
      file = target.file,
      line = target.line,
      side = target.side,
      body = body,
      author = "user",
    })
  end

  if type(opts.body) == "string" and vim.trim(opts.body) ~= "" then
    return do_reply(opts.body)
  end

  return float.open_composer({
    title = "Reply (" .. target.file .. ":" .. target.line .. ")",
  }, do_reply)
end

function M.resolve(opts)
  opts = opts or {}
  ensure_initialized()

  local target, err = codediff.resolve_cursor_target(opts)
  if not target then
    vim.notify("review-mcp: " .. tostring(err), vim.log.levels.WARN)
    return false, err
  end

  return apply_and_refresh(target, "resolve", {
    file = target.file,
    line = target.line,
    side = target.side,
  })
end

function M.clean(opts)
  opts = opts or {}
  ensure_initialized()

  local cleaned = 0
  local touched_files = {}

  if opts.bang then
    local root, cd_tab = resolve_git_root()
    if not root then
      vim.notify("review-mcp: not inside a git repository", vim.log.levels.WARN)
      return 0
    end

    local scan_opts = {}
    local active_tab = cd_tab or codediff.find_tab_for_repo(root)
    if active_tab then
      local cd_files = codediff.get_files(active_tab)
      if type(cd_files) == "table" and #cd_files > 0 then
        local paths = {}
        for _, entry in ipairs(cd_files) do
          if type(entry) == "table" and entry.path and entry.path ~= "" then
            table.insert(paths, entry.path)
          end
        end
        if #paths > 0 then
          scan_opts.files = paths
        end
      end
    end

    local threads = scanner.scan_repo(root, scan_opts) or {}
    table.sort(threads, function(a, b)
      local fa = a.file or ""
      local fb = b.file or ""
      if fa ~= fb then
        return fa < fb
      end
      return thread_line(a) > thread_line(b)
    end)

    for _, thread in ipairs(threads) do
      local ok = scanner.apply_mutation(root, "resolve", {
        file = thread.file,
        line = thread_line(thread),
        side = thread.side,
      })
      if ok then
        cleaned = cleaned + 1
      end
      if thread.file and thread.file ~= "" then
        touched_files[thread.file] = true
      end
    end

    local vcleared = virtual.clear_all(root)
    if type(vcleared) == "number" and vcleared > 0 and cleaned == 0 then
      cleaned = vcleared
    end

    codediff.refresh_repo(root)
    for file in pairs(touched_files) do
      codediff.rerender_file(root, file)
    end
  else
    local target, err = codediff.resolve_cursor_target(opts)
    if not target then
      vim.notify("review-mcp: " .. tostring(err), vim.log.levels.WARN)
      return 0, err
    end

    local threads = scanner.scan_repo(target.git_root, { file = target.file }) or {}
    table.sort(threads, function(a, b)
      return thread_line(a) > thread_line(b)
    end)

    for _, thread in ipairs(threads) do
      local ok = scanner.apply_mutation(target.git_root, "resolve", {
        file = target.file,
        line = thread_line(thread),
        side = thread.side,
      })
      if ok then
        cleaned = cleaned + 1
      end
    end

    local vcleared = virtual.clear_all(target.git_root, target.file)
    if type(vcleared) == "number" and vcleared > 0 and cleaned == 0 then
      cleaned = vcleared
    end

    codediff.refresh_repo(target.git_root)
    codediff.rerender_file(target.git_root, target.file)
  end

  vim.notify(string.format("review-mcp: cleaned %d comment(s)", cleaned), vim.log.levels.INFO)
  return cleaned
end

function M.next_comment()
  ensure_initialized()
  return list.next_comment()
end

function M.prev_comment()
  ensure_initialized()
  return list.prev_comment()
end

function M.list_comments()
  ensure_initialized()
  return list.open_list()
end

function M.start_review(opts)
  opts = opts or {}
  ensure_initialized()

  local root, cur_cd_tab, session = resolve_git_root()
  if session then
    local ok, err = codediff.validate_head_session(cur_cd_tab)
    if not ok then
      vim.notify("review-mcp: " .. tostring(err), vim.log.levels.ERROR)
      return nil, err
    end
  end

  if not root then
    vim.notify("review-mcp: not inside a git repository", vim.log.levels.ERROR)
    return nil, "Not inside a git repository"
  end

  local cd_tab = cur_cd_tab or codediff.find_tab_for_repo(root)
  local changed_files
  if cd_tab then
    local cd_files = codediff.get_files(cd_tab)
    if type(cd_files) == "table" and #cd_files > 0 then
      changed_files = cd_files
    else
      changed_files = git.get_changed_files(root) or {}
    end
  else
    changed_files = git.get_changed_files(root) or {}
  end

  local file_paths = {}
  for _, entry in ipairs(changed_files) do
    if type(entry) == "table" and entry.path and entry.path ~= "" then
      table.insert(file_paths, entry.path)
    end
  end

  local scan_opts = #file_paths > 0 and { files = file_paths } or nil
  local comments = scanner.scan_repo(root, scan_opts) or {}
  local cfg = config.get()
  local default_prompt = (type(cfg) == "table" and type(cfg.default_prompt) == "string" and cfg.default_prompt ~= "")
      and cfg.default_prompt
    or "Please review the code changes and address all review comments."
  local prompt = (type(opts.prompt) == "string" and opts.prompt ~= "") and opts.prompt or default_prompt

  local payload = {
    status = "triggered",
    prompt = prompt,
    git_root = root,
    head_sha = git.get_head_sha(root),
    changed_files = changed_files,
    comments = comments,
  }

  local res, err = ipc.trigger_review(root, payload)
  if not res then
    vim.notify("review-mcp: failed to start review: " .. tostring(err), vim.log.levels.ERROR)
    return nil, err
  end

  if res.delivered and res.delivered > 0 then
    vim.notify(
      string.format(
        "review-mcp: review triggered (%d waiting agent%s notified, %d comment%s)",
        res.delivered,
        res.delivered == 1 and "" or "s",
        #comments,
        #comments == 1 and "" or "s"
      ),
      vim.log.levels.INFO
    )
  else
    vim.notify(
      string.format(
        "review-mcp: review queued for next waiting agent (%d comment%s)",
        #comments,
        #comments == 1 and "" or "s"
      ),
      vim.log.levels.INFO
    )
  end

  return res
end

function M.status()
  ensure_initialized()
  local root, cur_cd_tab, session = resolve_git_root()
  local ipc_status = ipc.status(root)
  local in_codediff = session ~= nil
  local session_valid = false
  local session_reason = "No active codediff session"

  if in_codediff then
    local ok, res = codediff.validate_head_session(cur_cd_tab)
    session_valid = ok
    session_reason = ok and "HEAD session valid" or tostring(res)
  end

  local comment_count = 0
  if root then
    local comments = scanner.scan_repo(root) or {}
    comment_count = #comments
  end

  local lines = {
    "review-mcp status:",
    "  git_root: " .. tostring(root or "<none>"),
    "  ipc_running: " .. tostring(ipc_status.running),
    "  socket_path: " .. tostring(ipc_status.socket_path or "<none>"),
    "  waiters: " .. tostring(ipc_status.waiters),
    "  pending_trigger: " .. tostring(ipc_status.has_pending_trigger),
    "  codediff: " .. (in_codediff and session_reason or "not active in current tab"),
    "  comments: " .. tostring(comment_count),
  }
  vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO)

  return {
    git_root = root,
    ipc = ipc_status,
    in_codediff = in_codediff,
    session_valid = session_valid,
    session_reason = session_reason,
    comment_count = comment_count,
  }
end

function M.install(on_done)
  ensure_initialized()
  return installer.install(on_done)
end

return M
