local config = require("review_mcp.config")

local M = {}

---@param bufnr integer|nil
---@return integer|nil
function M.find_win_for_buf(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  local cur_win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_is_valid(cur_win) and vim.api.nvim_win_get_buf(cur_win) == bufnr then
    return cur_win
  end
  local wins = vim.fn.win_findbuf(bufnr)
  if type(wins) == "table" then
    for _, w in ipairs(wins) do
      if vim.api.nvim_win_is_valid(w) then
        return w
      end
    end
  end
  return nil
end

---@param win integer
---@return integer
function M.win_text_width(win)
  local win_w = vim.api.nvim_win_get_width(win)
  local info = vim.fn.getwininfo(win)
  local textoff = (type(info) == "table" and info[1] and info[1].textoff) or 0
  return math.max(20, win_w - textoff)
end

---@param win integer|nil
---@return boolean
function M.is_codediff_win(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local ok, codediff = pcall(require, "review_mcp.codediff")
  if not ok or type(codediff) ~= "table" or type(codediff.get_session) ~= "function" then
    return false
  end
  local tab = vim.api.nvim_win_get_tabpage(win)
  local session = codediff.get_session(tab)
  if not session then
    return false
  end
  if session.original and session.original.winid == win then
    return true
  end
  if session.modified and session.modified.winid == win then
    return true
  end
  if session.result and session.result.winid == win then
    return true
  end
  return false
end

---@param bufnr integer|nil
---@param win? integer
---@return boolean
function M.is_enabled(bufnr, win)
  local cfg = config.get()
  if type(cfg) == "table" and cfg.wrap ~= nil then
    return cfg.wrap == true
  end

  local w = win or M.find_win_for_buf(bufnr)
  if w and vim.api.nvim_win_is_valid(w) then
    if vim.wo[w].wrap == true then
      return true
    end
    -- codediff.nvim resets window-local wrap = false on every render for scrollbind alignment.
    -- Use vim.go.wrap (not vim.o.wrap) because vim.o reflects the current window's local value.
    if M.is_codediff_win(w) then
      return vim.go.wrap == true
    end
    return false
  end

  return vim.go.wrap == true
end

---@param bufnr integer|nil
---@param win? integer
---@param kind? "inline"|"virtual"
---@return integer
function M.target_width(bufnr, win, kind)
  local cfg = config.get()
  if type(cfg) == "table" and type(cfg.wrap_width) == "number" and cfg.wrap_width > 0 then
    return math.floor(cfg.wrap_width)
  end

  local w = win or M.find_win_for_buf(bufnr)
  if kind == "virtual" then
    if w and vim.api.nvim_win_is_valid(w) then
      return M.win_text_width(w)
    end
    return 80
  end

  if bufnr and vim.api.nvim_buf_is_valid(bufnr) and vim.bo[bufnr].textwidth > 0 then
    return vim.bo[bufnr].textwidth
  end
  if w and vim.api.nvim_win_is_valid(w) then
    return math.max(40, M.win_text_width(w))
  end
  return 80
end

---@param s string
---@param max_width integer
---@return string[]
local function split_long_word(s, max_width)
  local limit = math.max(1, max_width)
  local total_chars = vim.fn.strchars(s)
  local chunks = {}
  local idx = 0
  while idx < total_chars do
    local chunk = ""
    local chunk_w = 0
    local start_idx = idx
    while idx < total_chars do
      local ch = vim.fn.strcharpart(s, idx, 1)
      local ch_w = vim.fn.strdisplaywidth(ch)
      if idx > start_idx and chunk_w + ch_w > limit then
        break
      end
      chunk = chunk .. ch
      chunk_w = chunk_w + ch_w
      idx = idx + 1
    end
    chunks[#chunks + 1] = chunk
  end
  return chunks
end

---@param text string
---@param first_width integer|nil
---@param cont_width integer|nil
---@return string[]
function M.wrap_line(text, first_width, cont_width)
  if type(text) ~= "string" or text == "" then
    return { "" }
  end

  local words = {}
  for w in text:gmatch("%S+") do
    words[#words + 1] = w
  end
  if #words == 0 then
    return { "" }
  end

  local cont_w = math.max(10, math.floor(cont_width or 60))
  local first_w = math.floor(first_width or cont_w)

  local lines = {}
  local cur = ""
  local cur_w = 0
  local limit = first_w

  local first_word_w = vim.fn.strdisplaywidth(words[1])
  if first_w < 10 or (first_word_w > first_w and cont_w > first_w) then
    lines[#lines + 1] = ""
    limit = cont_w
  end

  for _, word in ipairs(words) do
    local w_width = vim.fn.strdisplaywidth(word)
    if cur == "" then
      if w_width <= limit then
        cur = word
        cur_w = w_width
      else
        local parts = split_long_word(word, limit)
        for i = 1, #parts - 1 do
          lines[#lines + 1] = parts[i]
          limit = cont_w
        end
        cur = parts[#parts]
        cur_w = vim.fn.strdisplaywidth(cur)
      end
    elseif cur_w + 1 + w_width <= limit then
      cur = cur .. " " .. word
      cur_w = cur_w + 1 + w_width
    else
      lines[#lines + 1] = cur
      limit = cont_w
      if w_width <= limit then
        cur = word
        cur_w = w_width
      else
        local parts = split_long_word(word, limit)
        for i = 1, #parts - 1 do
          lines[#lines + 1] = parts[i]
          limit = cont_w
        end
        cur = parts[#parts]
        cur_w = vim.fn.strdisplaywidth(cur)
      end
    end
  end

  if cur ~= "" or #lines == 0 then
    lines[#lines + 1] = cur
  end

  return lines
end

return M
