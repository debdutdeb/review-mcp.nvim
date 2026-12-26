local git = require("review_mcp.git")
local config = require("review_mcp.config")
local treesitter = require("review_mcp.comments.treesitter")
local virtual = require("review_mcp.comments.virtual")

local M = {}

local function load_codediff()
  local ok, mod = pcall(require, "codediff")
  if not ok or type(mod) ~= "table" then
    return nil
  end
  return mod
end

local function canonical_root(path)
  if not path or path == "" then
    return nil
  end
  return git.get_root(path) or path
end

local function is_head_ref(rev, head_sha)
  if type(rev) ~= "string" or rev == "" then
    return false
  end
  if rev == "HEAD" then
    return true
  end
  if type(head_sha) ~= "string" or head_sha == "" then
    return false
  end
  local r = rev:lower()
  local h = head_sha:lower()
  if r == h then
    return true
  end
  if #r >= 7 and h:sub(1, #r) == r then
    return true
  end
  if #h >= 7 and r:sub(1, #h) == h then
    return true
  end
  return false
end

function M.is_available()
  return load_codediff() ~= nil
end

function M.get_session(tabpage)
  local cd = load_codediff()
  if not cd or type(cd.get_session) ~= "function" then
    return nil
  end
  local ok, session = pcall(cd.get_session, tabpage)
  if not ok or type(session) ~= "table" then
    return nil
  end
  return session
end

function M.get_files(tabpage)
  local cd = load_codediff()
  if not cd or type(cd.get_files) ~= "function" then
    return {}
  end
  local ok, files = pcall(cd.get_files, tabpage)
  if not ok or type(files) ~= "table" then
    return {}
  end
  return files
end

function M.select_file(path, opts)
  local cd = load_codediff()
  if not cd or type(cd.select_file) ~= "function" then
    return false
  end
  local ok, res = pcall(cd.select_file, path, opts)
  return ok and res ~= false
end

function M.refresh(tabpage)
  local cd = load_codediff()
  if not cd or type(cd.refresh) ~= "function" then
    return false
  end
  local ok, res = pcall(cd.refresh, tabpage)
  return ok and res == true
end

function M.jump_to(opts)
  local cd = load_codediff()
  if not cd or type(cd.jump_to) ~= "function" then
    return false
  end
  local ok, res = pcall(cd.jump_to, opts)
  return ok and res == true
end

function M.find_tabs_for_repo(git_root)
  local target = canonical_root(git_root)
  if not target then
    return {}
  end
  local matches = {}
  for _, tab in ipairs(vim.api.nvim_list_tabpages()) do
    local session = M.get_session(tab)
    if session and session.git_root then
      if canonical_root(session.git_root) == target then
        table.insert(matches, { tabpage = tab, session = session })
      end
    end
  end
  return matches
end

function M.find_tab_for_repo(git_root)
  local matches = M.find_tabs_for_repo(git_root)
  if #matches == 0 then
    return nil, nil
  end
  return matches[1].tabpage, matches[1].session
end

function M.refresh_repo(git_root)
  local matches = M.find_tabs_for_repo(git_root)
  local refreshed = 0
  for _, entry in ipairs(matches) do
    if M.refresh(entry.tabpage) then
      refreshed = refreshed + 1
    end
  end
  return refreshed
end

function M.validate_head_session(tabpage)
  local session = M.get_session(tabpage)
  if not session then
    return false, "No active codediff session"
  end
  if session.mode == "history" then
    return false, "review-mcp only supports reviewing against HEAD; check out the target commit first"
  end

  local root = canonical_root(session.git_root)
  local head_sha = root and git.get_head_sha(root) or nil
  local orig_rev = session.original and session.original.revision
  local mod_rev = session.modified and session.modified.revision

  if orig_rev ~= nil and orig_rev ~= "" and not is_head_ref(orig_rev, head_sha) then
    return false, "review-mcp only supports reviewing against HEAD; check out the target commit first"
  end

  if
    mod_rev ~= nil
    and mod_rev ~= ""
    and mod_rev ~= "WORKING"
    and mod_rev ~= ":0"
    and not is_head_ref(mod_rev, head_sha)
  then
    return false, "review-mcp only supports reviewing against HEAD; check out the target commit first"
  end

  return true, session
end

local function resolve_line_range(opts)
  opts = opts or {}
  if opts.line1 and opts.line2 then
    local l1 = tonumber(opts.line1) or 1
    local l2 = tonumber(opts.line2) or l1
    if l1 > l2 then
      l1, l2 = l2, l1
    end
    return l1, l2
  end

  if opts.line then
    local l = tonumber(opts.line) or 1
    local l2 = tonumber(opts.end_line) or l
    if l > l2 then
      l, l2 = l2, l
    end
    return l, l2
  end

  local mode = vim.fn.mode()
  if mode == "v" or mode == "V" or mode == "\22" then
    local l1 = vim.fn.line("v")
    local l2 = vim.fn.line(".")
    if l1 > l2 then
      l1, l2 = l2, l1
    end
    return l1, l2
  end

  local cur = vim.api.nvim_win_get_cursor(0)[1]
  return cur, cur
end

function M.resolve_cursor_target(opts)
  local line1, line2 = resolve_line_range(opts)
  local cur_tab = vim.api.nvim_get_current_tabpage()
  local session = M.get_session(cur_tab)

  if session then
    local ok, err = M.validate_head_session(cur_tab)
    if not ok then
      return nil, err
    end

    local cur_win = vim.api.nvim_get_current_win()
    local cur_buf = vim.api.nvim_get_current_buf()
    local orig = session.original or {}
    local mod = session.modified or {}
    local result = session.result or {}

    local side, bufnr, raw_path
    -- Match buffer identity first (modified before original) so inline layout
    -- (where orig.winid == mod.winid) resolves modified_bufnr to "modified"
    -- while deleted files showing orig.bufnr still resolve to "original".
    if mod.bufnr and cur_buf == mod.bufnr then
      side = "modified"
      bufnr = mod.bufnr
      raw_path = mod.path or orig.path
    elseif orig.bufnr and cur_buf == orig.bufnr then
      side = "original"
      bufnr = orig.bufnr
      raw_path = orig.path or mod.path
    elseif result.bufnr and cur_buf == result.bufnr then
      side = "modified"
      bufnr = result.bufnr
      raw_path = result.path or mod.path or orig.path
    elseif mod.winid and cur_win == mod.winid then
      side = "modified"
      bufnr = mod.bufnr or cur_buf
      raw_path = mod.path or orig.path
    elseif orig.winid and cur_win == orig.winid then
      side = "original"
      bufnr = orig.bufnr or cur_buf
      raw_path = orig.path or mod.path
    elseif result.winid and cur_win == result.winid then
      side = "modified"
      bufnr = result.bufnr or cur_buf
      raw_path = result.path or mod.path or orig.path
    else
      return nil, "Move cursor into the original or modified diff buffer"
    end

    if not raw_path or raw_path == "" then
      return nil, "No file selected in codediff session"
    end

    local root = canonical_root(session.git_root)
    if not root or root == "" then
      return nil, "Unable to determine git root for codediff session"
    end

    return {
      git_root = root,
      file = git.rel_path(root, raw_path),
      side = side,
      bufnr = bufnr,
      line = line1,
      end_line = line2,
      in_codediff = true,
      tabpage = session.tabpage or cur_tab,
    }
  end

  local bufnr = vim.api.nvim_get_current_buf()
  if vim.bo[bufnr].buftype ~= "" then
    return nil, "Not inside a git working-tree buffer or codediff session"
  end

  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return nil, "Not inside a git working-tree buffer or codediff session"
  end

  local root = git.get_root(name)
  if not root then
    return nil, "Not inside a git working-tree buffer or codediff session"
  end

  return {
    git_root = root,
    file = git.rel_path(root, name),
    side = "modified",
    bufnr = bufnr,
    line = line1,
    end_line = line2,
    in_codediff = false,
    tabpage = cur_tab,
  }
end

function M.render_tab(data)
  if type(data) ~= "table" then
    return
  end
  local session = M.get_session(data.tabpage)
  local root = session and canonical_root(session.git_root) or nil
  if not root then
    return
  end

  local raw_path = data.path
    or (session.modified and session.modified.path)
    or (session.original and session.original.path)
  if not raw_path or raw_path == "" then
    return
  end

  local rel = git.rel_path(root, raw_path)

  if data.modified_bufnr and vim.api.nvim_buf_is_valid(data.modified_bufnr) then
    local mod_win = session.modified and session.modified.winid or nil
    treesitter.highlight_buffer(data.modified_bufnr)
    virtual.render_buffer(data.modified_bufnr, root, rel, "modified", { win = mod_win })
  end

  if data.original_bufnr and vim.api.nvim_buf_is_valid(data.original_bufnr) then
    local orig_win = session.original and session.original.winid or nil
    virtual.render_buffer(data.original_bufnr, root, rel, "original", { win = orig_win })
  end
end

function M.rerender_file(git_root, rel_file)
  local root = canonical_root(git_root)
  if not root or not rel_file or rel_file == "" then
    return 0
  end
  local target_rel = git.rel_path(root, rel_file)
  local seen = {}
  local count = 0

  for _, entry in ipairs(M.find_tabs_for_repo(root)) do
    local session = entry.session
    local mod = session.modified or {}
    local orig = session.original or {}

    if mod.bufnr and vim.api.nvim_buf_is_valid(mod.bufnr) and mod.path and mod.path ~= "" then
      if git.rel_path(root, mod.path) == target_rel then
        treesitter.highlight_buffer(mod.bufnr)
        virtual.render_buffer(mod.bufnr, root, target_rel, "modified", { win = mod.winid })
        seen[mod.bufnr] = true
        count = count + 1
      end
    end

    if orig.bufnr and vim.api.nvim_buf_is_valid(orig.bufnr) and orig.path and orig.path ~= "" then
      if git.rel_path(root, orig.path) == target_rel then
        virtual.render_buffer(orig.bufnr, root, target_rel, "original", { win = orig.winid })
        seen[orig.bufnr] = true
        count = count + 1
      end
    end
  end

  for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
    if
      not seen[bufnr]
      and vim.api.nvim_buf_is_valid(bufnr)
      and vim.api.nvim_buf_is_loaded(bufnr)
      and vim.bo[bufnr].buftype == ""
    then
      local name = vim.api.nvim_buf_get_name(bufnr)
      if name ~= "" then
        local broot = git.get_root(name)
        if broot == root and git.rel_path(root, name) == target_rel then
          treesitter.highlight_buffer(bufnr)
          virtual.render_buffer(bufnr, root, target_rel, "modified")
          count = count + 1
        end
      end
    end
  end

  return count
end

function M.register_tab_keymaps(tabpage, actions)
  local cd = load_codediff()
  if not cd or type(cd.set_keymap) ~= "function" then
    return
  end
  actions = actions or {}
  local cfg = config.get()
  local keymaps = (type(cfg) == "table" and type(cfg.keymaps) == "table") and cfg.keymaps or {}

  local function bind(mode, lhs, rhs, desc)
    if type(lhs) ~= "string" or lhs == "" or type(rhs) ~= "function" then
      return
    end
    pcall(cd.set_keymap, tabpage, mode, lhs, rhs, { desc = desc, silent = true })
  end

  if type(actions.comment) == "function" and type(keymaps.comment) == "string" and keymaps.comment ~= "" then
    bind("n", keymaps.comment, function()
      actions.comment()
    end, "review-mcp: add review comment")

    bind("x", keymaps.comment, function()
      local l1 = vim.fn.line("v")
      local l2 = vim.fn.line(".")
      if l1 > l2 then
        l1, l2 = l2, l1
      end
      local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
      vim.api.nvim_feedkeys(esc, "nx", false)
      actions.comment({ line1 = l1, line2 = l2 })
    end, "review-mcp: add review comment on selection")
  end

  bind("n", keymaps.reply, actions.reply, "review-mcp: reply to comment")
  bind("n", keymaps.resolve, actions.resolve, "review-mcp: resolve comment")
  bind("n", keymaps.next_comment, actions.next_comment, "review-mcp: next comment")
  bind("n", keymaps.prev_comment, actions.prev_comment, "review-mcp: previous comment")
  bind("n", keymaps.list, actions.list, "review-mcp: list comments")
  bind("n", keymaps.start_review, actions.start_review, "review-mcp: start review")
end

function M.setup_autocmds(handlers)
  handlers = handlers or {}
  local group = vim.api.nvim_create_augroup("review_mcp_codediff", { clear = true })

  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeDiffOpen",
    callback = function(args)
      if type(handlers.on_open) == "function" then
        handlers.on_open(args.data)
      end
    end,
  })

  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeDiffRender",
    callback = function(args)
      if type(handlers.on_render) == "function" then
        handlers.on_render(args.data)
      end
    end,
  })

  vim.api.nvim_create_autocmd("User", {
    group = group,
    pattern = "CodeDiffClose",
    callback = function(args)
      if type(handlers.on_close) == "function" then
        handlers.on_close(args.data)
      end
    end,
  })

  vim.api.nvim_create_autocmd({ "BufReadPost", "BufWritePost", "TextChanged", "TextChangedI" }, {
    group = group,
    callback = function(args)
      local bufnr = args.buf
      if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].buftype ~= "" then
        return
      end
      local name = vim.api.nvim_buf_get_name(bufnr)
      if name == "" then
        return
      end
      treesitter.highlight_buffer(bufnr)
      if args.event == "BufReadPost" then
        local root = git.get_root(name)
        if root then
          virtual.render_buffer(bufnr, root, git.rel_path(root, name), "modified")
        end
      end
    end,
  })

  local function rerender_win(win)
    if not win or not vim.api.nvim_win_is_valid(win) then
      return
    end
    local tab = vim.api.nvim_win_get_tabpage(win)
    local session = M.get_session(tab)
    if session and session.git_root then
      local root = canonical_root(session.git_root)
      if root then
        local mod = session.modified or {}
        local orig = session.original or {}
        if win == mod.winid and mod.bufnr and vim.api.nvim_buf_is_valid(mod.bufnr) and mod.path and mod.path ~= "" then
          virtual.render_buffer(mod.bufnr, root, git.rel_path(root, mod.path), "modified", { win = win })
          return
        end
        if win == orig.winid and orig.bufnr and vim.api.nvim_buf_is_valid(orig.bufnr) and orig.path and orig.path ~= "" then
          virtual.render_buffer(orig.bufnr, root, git.rel_path(root, orig.path), "original", { win = win })
          return
        end
      end
    end

    local bufnr = vim.api.nvim_win_get_buf(win)
    if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].buftype ~= "" then
      return
    end
    local name = vim.api.nvim_buf_get_name(bufnr)
    if name == "" then
      return
    end
    local root = git.get_root(name)
    if root then
      virtual.render_buffer(bufnr, root, git.rel_path(root, name), "modified", { win = win })
    end
  end

  vim.api.nvim_create_autocmd("WinResized", {
    group = group,
    callback = function()
      local wins = vim.v.event and vim.v.event.windows or {}
      for _, win in ipairs(wins) do
        rerender_win(win)
      end
    end,
  })

  vim.api.nvim_create_autocmd("OptionSet", {
    group = group,
    pattern = "wrap",
    callback = function()
      if vim.v.option_type == "global" then
        for _, win in ipairs(vim.api.nvim_list_wins()) do
          rerender_win(win)
        end
      else
        rerender_win(vim.api.nvim_get_current_win())
      end
    end,
  })
end

return M
