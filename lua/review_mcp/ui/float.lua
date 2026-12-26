local M = {}

local function trim_trailing_blank_lines(lines)
  local last = #lines
  while last > 0 and lines[last]:match("^%s*$") do
    last = last - 1
  end
  local out = {}
  for i = 1, last do
    out[i] = lines[i]
  end
  return out
end

function M.open_composer(opts, on_submit)
  opts = opts or {}
  local title = opts.title or "Review Comment"

  local max_w = math.max(10, vim.o.columns - 4)
  local max_h = math.max(3, vim.o.lines - 4)
  local width = math.min(max_w, opts.width or math.max(40, math.min(80, math.floor(vim.o.columns * 0.6))))
  local height = math.min(max_h, opts.height or math.max(6, math.min(18, math.floor(vim.o.lines * 0.3))))
  local row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1)
  local col = math.max(0, math.floor((vim.o.columns - width) / 2))

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "acwrite"
  vim.bo[buf].filetype = "markdown"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.api.nvim_buf_set_name(buf, "review-mcp://composer/" .. buf)

  if type(opts.initial_text) == "string" and opts.initial_text ~= "" then
    local initial_lines = vim.split(opts.initial_text, "\n", { plain = true })
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, initial_lines)
  end

  local win_opts = {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = "rounded",
    title = " " .. title .. " ",
    title_pos = "center",
  }

  local footer = " <C-s>/:w submit | q/<Esc> cancel "
  if vim.fn.has("nvim-0.10") == 1 then
    win_opts.footer = footer
    win_opts.footer_pos = "center"
  end

  local ok, win = pcall(vim.api.nvim_open_win, buf, true, win_opts)
  if not ok then
    win_opts.footer = nil
    win_opts.footer_pos = nil
    win = vim.api.nvim_open_win(buf, true, win_opts)
  end

  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.bo[buf].modified = false

  local closed = false

  local function close_win()
    if closed then
      return
    end
    closed = true
    pcall(vim.cmd, "stopinsert")
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
    if vim.api.nvim_buf_is_valid(buf) then
      pcall(vim.api.nvim_buf_delete, buf, { force = true })
    end
  end

  local function cancel()
    if closed then
      return
    end
    close_win()
  end

  local function submit()
    if closed then
      return
    end
    local raw_lines = vim.api.nvim_buf_is_valid(buf) and vim.api.nvim_buf_get_lines(buf, 0, -1, false) or {}
    local lines = trim_trailing_blank_lines(raw_lines)
    local body = table.concat(lines, "\n")

    if vim.api.nvim_buf_is_valid(buf) then
      vim.bo[buf].modified = false
    end

    if vim.trim(body) == "" then
      vim.notify("review-mcp: comment is empty, cancelled", vim.log.levels.WARN)
      close_win()
      return
    end

    close_win()
    if type(on_submit) == "function" then
      on_submit(body)
    end
  end

  local map_opts = { buffer = buf, nowait = true, silent = true }
  vim.keymap.set({ "n", "i" }, "<C-s>", submit, map_opts)
  vim.keymap.set("n", "q", cancel, map_opts)
  vim.keymap.set("n", "<Esc>", cancel, map_opts)

  local group = vim.api.nvim_create_augroup("review_mcp_composer_" .. buf, { clear = true })
  vim.api.nvim_create_autocmd("BufWriteCmd", {
    group = group,
    buffer = buf,
    callback = function()
      submit()
    end,
  })

  return {
    bufnr = buf,
    winid = win,
    submit = submit,
    cancel = cancel,
  }
end

return M
