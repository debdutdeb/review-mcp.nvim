local wrap = require("review_mcp.comments.wrap")

local M = {}

local NS = vim.api.nvim_create_namespace("review_mcp_inline")

local FALLBACK_COMMENTSTRINGS = {
  lua = "-- %s",
  sql = "-- %s",
  haskell = "-- %s",
  ada = "-- %s",
  vhdl = "-- %s",
  elm = "-- %s",
  go = "// %s",
  javascript = "// %s",
  typescript = "// %s",
  tsx = "// %s",
  jsx = "// %s",
  javascriptreact = "// %s",
  typescriptreact = "// %s",
  c = "// %s",
  cpp = "// %s",
  objc = "// %s",
  objcpp = "// %s",
  rust = "// %s",
  java = "// %s",
  kotlin = "// %s",
  swift = "// %s",
  scala = "// %s",
  groovy = "// %s",
  cs = "// %s",
  c_sharp = "// %s",
  dart = "// %s",
  zig = "// %s",
  proto = "// %s",
  jsonc = "// %s",
  json5 = "// %s",
  scss = "// %s",
  less = "// %s",
  php = "// %s",
  prisma = "// %s",
  solidity = "// %s",
  glsl = "// %s",
  wgsl = "// %s",
  python = "# %s",
  ruby = "# %s",
  perl = "# %s",
  r = "# %s",
  julia = "# %s",
  elixir = "# %s",
  bash = "# %s",
  sh = "# %s",
  zsh = "# %s",
  fish = "# %s",
  make = "# %s",
  cmake = "# %s",
  yaml = "# %s",
  toml = "# %s",
  ini = "# %s",
  nix = "# %s",
  dockerfile = "# %s",
  graphql = "# %s",
  gitignore = "# %s",
  conf = "# %s",
  hcl = "# %s",
  terraform = "# %s",
  meson = "# %s",
  starlark = "# %s",
  css = "/* %s */",
  html = "<!-- %s -->",
  xml = "<!-- %s -->",
  svg = "<!-- %s -->",
  markdown = "<!-- %s -->",
  vue = "<!-- %s -->",
  svelte = "<!-- %s -->",
  vim = '" %s',
  lisp = "; %s",
  clojure = "; %s",
  scheme = "; %s",
  fennel = "; %s",
  asm = "; %s",
  erlang = "% %s",
  latex = "% %s",
  tex = "% %s",
  matlab = "% %s",
  ocaml = "(* %s *)",
}

-- Ordered longest-first so multi-char tokens match before single-char prefixes.
local COMMON_DELIMS = {
  { left = "<!--", right = "-->" },
  { left = "/*", right = "*/" },
  { left = "(*", right = "*)" },
  { left = "--", right = "" },
  { left = "//", right = "" },
  { left = "#", right = "" },
  { left = ";", right = "", exts = { lisp = true, cl = true, clj = true, cljs = true, cljc = true, edn = true, scm = true, ss = true, rkt = true, fnl = true, el = true, asm = true, s = true, ini = true } },
  { left = '"', right = "", exts = { vim = true, vimrc = true } },
  { left = "%", right = "", exts = { tex = true, latex = true, bib = true, erl = true, hrl = true, m = true, pro = true } },
}

---@param s string
---@return string
local function trim(s)
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

---@param cs any
---@return boolean
local function is_valid_commentstring(cs)
  if type(cs) ~= "string" or cs == "" then
    return false
  end
  local left, right = M.split_commentstring(cs)
  return left ~= nil and right ~= nil
end

---@param author string|nil
---@param model? string
---@param effort? string
---@return string
function M.format_header(author, model, effort)
  if author == "agent" then
    local parts = {}
    if model and model ~= "" then
      parts[#parts + 1] = "model=" .. tostring(model)
    end
    if effort and effort ~= "" then
      parts[#parts + 1] = "effort=" .. tostring(effort)
    end
    if #parts > 0 then
      return "AGENT(" .. table.concat(parts, ",") .. "):"
    end
    return "AGENT:"
  end
  return "REVIEW:"
end

---@param text string
---@return { author: "user"|"agent", model: string|nil, effort: string|nil, rest: string }|nil
function M.parse_header(text)
  if type(text) ~= "string" then
    return nil
  end

  local user_rest = text:match("^REVIEW:%s*(.*)$")
  if user_rest ~= nil then
    return {
      author = "user",
      model = nil,
      effort = nil,
      rest = user_rest:gsub("%s+$", ""),
    }
  end

  local meta, agent_meta_rest = text:match("^AGENT%(([^)]*)%):%s*(.*)$")
  if meta ~= nil then
    local model = nil
    local effort = nil
    for pair in meta:gmatch("[^,]+") do
      local k, v = pair:match("^([^=]+)=(.*)$")
      if k and v then
        k = trim(k)
        v = trim(v)
        if k == "model" and v ~= "" then
          model = v
        elseif k == "effort" and v ~= "" then
          effort = v
        end
      end
    end
    return {
      author = "agent",
      model = model,
      effort = effort,
      rest = agent_meta_rest:gsub("%s+$", ""),
    }
  end

  local agent_rest = text:match("^AGENT:%s*(.*)$")
  if agent_rest ~= nil then
    return {
      author = "agent",
      model = nil,
      effort = nil,
      rest = agent_rest:gsub("%s+$", ""),
    }
  end

  return nil
end

---@param bufnr integer
---@param row_0idx? integer
---@param col_0idx? integer
---@return string|nil
local function get_ts_lang(bufnr, row_0idx, col_0idx)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return nil
  end
  local ok, parser = pcall(vim.treesitter.get_parser, bufnr)
  if not ok or not parser then
    return nil
  end

  local lang = nil
  if row_0idx ~= nil then
    local r = math.max(0, math.floor(row_0idx))
    local c = math.max(0, math.floor(col_0idx or 0))
    local ok_tree, tree = pcall(function()
      return parser:language_for_range({ r, c, r, c })
    end)
    if ok_tree and tree then
      local ok_l, l = pcall(tree.lang, tree)
      if ok_l and l and l ~= "" then
        lang = l
      end
    end
  end

  if not lang or lang == "" then
    local ok_l, l = pcall(parser.lang, parser)
    if ok_l and l and l ~= "" then
      lang = l
    end
  end

  return lang
end

---@param bufnr integer
---@param row_0idx? integer
---@param col_0idx? integer
---@return boolean
function M.has_treesitter(bufnr, row_0idx, col_0idx)
  local lang = get_ts_lang(bufnr, row_0idx, col_0idx)
  if not lang or lang == "" then
    return false
  end
  local ok_inspect = pcall(vim.treesitter.language.inspect, lang)
  return ok_inspect == true
end

---@param cs string
---@return string|nil cs_left
---@return string|nil cs_right
function M.split_commentstring(cs)
  if type(cs) ~= "string" or cs == "" then
    return nil, nil
  end
  local s, e = cs:find("%s", 1, true)
  if not s then
    return nil, nil
  end
  local left = cs:sub(1, s - 1)
  local right = cs:sub(e + 1)
  if left == "" and right == "" then
    return nil, nil
  end
  if left ~= "" and not left:match("%s$") then
    left = left .. " "
  end
  if right ~= "" and not right:match("^%s") then
    right = " " .. right
  end
  return left, right
end

---@param bufnr integer
---@param row_0idx? integer
---@param col_0idx? integer
---@return string|nil cs
---@return string|nil lang
function M.get_commentstring(bufnr, row_0idx, col_0idx)
  if not M.has_treesitter(bufnr, row_0idx, col_0idx) then
    return nil, nil
  end
  local lang = get_ts_lang(bufnr, row_0idx, col_0idx)
  if not lang then
    return nil, nil
  end

  local ok_ft, ft_cs = pcall(vim.filetype.get_option, lang, "commentstring")
  if ok_ft and is_valid_commentstring(ft_cs) then
    return ft_cs, lang
  end

  local fallback = FALLBACK_COMMENTSTRINGS[lang]
  if fallback and is_valid_commentstring(fallback) then
    return fallback, lang
  end

  local ok_bo, buf_cs = pcall(function()
    return vim.bo[bufnr].commentstring
  end)
  if ok_bo and is_valid_commentstring(buf_cs) then
    return buf_cs, lang
  end

  return nil, nil
end

---@param indent string
---@param cs_left string
---@param cs_right string
---@param header string
---@param body string
---@param opts? { max_width?: integer }
---@return string[]
function M.format_lines(indent, cs_left, cs_right, header, body, opts)
  indent = indent or ""
  cs_left = cs_left or ""
  cs_right = cs_right or ""
  header = header or "REVIEW:"
  local text = tostring(body or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
  local raw_lines = vim.split(text, "\n", { plain = true })

  local body_lines = raw_lines
  local max_width = opts and tonumber(opts.max_width) or nil
  if max_width and max_width > 0 then
    local indent_w = vim.fn.strdisplaywidth(indent)
    local left_w = vim.fn.strdisplaywidth(cs_left)
    local right_w = vim.fn.strdisplaywidth(cs_right)
    local header_w = vim.fn.strdisplaywidth(header)
    local first_w = math.floor(max_width) - indent_w - left_w - header_w - 1 - right_w
    local cont_w = math.max(10, math.floor(max_width) - indent_w - left_w - 2 - right_w)

    body_lines = {}
    local wrapped_first = wrap.wrap_line(raw_lines[1] or "", first_w, cont_w)
    for _, ln in ipairs(wrapped_first) do
      body_lines[#body_lines + 1] = ln
    end
    for i = 2, #raw_lines do
      local wrapped = wrap.wrap_line(raw_lines[i], cont_w, cont_w)
      for _, ln in ipairs(wrapped) do
        body_lines[#body_lines + 1] = ln
      end
    end
  end

  local out = {}
  local first = body_lines[1] or ""
  if first ~= "" then
    out[1] = indent .. cs_left .. header .. " " .. first .. cs_right
  elseif cs_right ~= "" then
    out[1] = indent .. cs_left .. header .. cs_right
  else
    out[1] = indent .. cs_left .. header
  end

  local blank_left = cs_left:gsub("%s+$", "")
  for i = 2, #body_lines do
    local ln = body_lines[i]
    if ln ~= "" then
      out[#out + 1] = indent .. cs_left .. "  " .. ln .. cs_right
    elseif cs_right ~= "" then
      out[#out + 1] = indent .. cs_left .. "  " .. cs_right
    else
      out[#out + 1] = indent .. blank_left
    end
  end

  return out
end

---@param file_path string|nil
---@param cs_override string|nil
---@return { left: string, right: string }[]
local function build_delims(file_path, cs_override)
  if cs_override and cs_override ~= "" then
    local left, right = M.split_commentstring(cs_override)
    if left and right then
      return {
        {
          left = left:gsub("%s+$", ""),
          right = trim(right),
        },
      }
    end
  end

  local ext = ""
  if type(file_path) == "string" and file_path ~= "" then
    local base = file_path:match("[^/\\]+$") or file_path
    ext = (base:match("%.([^.]+)$") or ""):lower()
    if ext == "" and base:lower() == "vimrc" then
      ext = "vimrc"
    end
  end

  local list = {}
  for _, d in ipairs(COMMON_DELIMS) do
    if not d.exts or d.exts[ext] then
      list[#list + 1] = { left = d.left, right = d.right }
    end
  end
  return list
end

---@param line string
---@param delims { left: string, right: string }[]
---@param match_indent? string
---@param match_delim? { left: string, right: string }
---@return { indent: string, delim: { left: string, right: string }, inner: string, inner_start_col: integer, inner_end_col: integer }|nil
local function extract_comment(line, delims, match_indent, match_delim)
  local indent, rest = line:match("^([ \t]*)(.*)$")
  if match_indent ~= nil and indent ~= match_indent then
    return nil
  end

  local candidates = match_delim and { match_delim } or delims
  for _, d in ipairs(candidates) do
    local left_len = #d.left
    if left_len > 0 and rest:sub(1, left_len) == d.left then
      local inner = rest:sub(left_len + 1)
      local inner_start_col = #indent + left_len
      local inner_end_col = #line

      if d.right ~= "" then
        local trimmed_right = inner:gsub("[ \t]+$", "")
        local rlen = #d.right
        if #trimmed_right >= rlen and trimmed_right:sub(-rlen) == d.right then
          inner = trimmed_right:sub(1, #trimmed_right - rlen)
          inner_end_col = inner_start_col + #inner
          return {
            indent = indent,
            delim = d,
            inner = inner,
            inner_start_col = inner_start_col,
            inner_end_col = inner_end_col,
          }
        end
      else
        return {
          indent = indent,
          delim = d,
          inner = inner,
          inner_start_col = inner_start_col,
          inner_end_col = inner_end_col,
        }
      end
    end
  end

  return nil
end

---@param lines string[]
---@param file_path string
---@param cs_override? string
---@return table[] threads
---@return table[] spans
local function parse_lines_internal(lines, file_path, cs_override)
  local threads = {}
  local spans = {}
  if type(lines) ~= "table" or #lines == 0 then
    return threads, spans
  end

  local delims = build_delims(file_path, cs_override)
  local current_thread = nil
  local current_entry = nil
  local current_body = nil
  local current_indent = nil
  local current_delim = nil
  local total_lines = #lines

  local function close_entry()
    if current_entry then
      if #current_body > 1 and current_body[1] == "" then
        table.remove(current_body, 1)
      end
      current_entry.body = table.concat(current_body, "\n")
      current_thread.entries[#current_thread.entries + 1] = current_entry
      current_thread.end_line = current_entry.end_line
      current_entry = nil
      current_body = nil
    end
  end

  local function close_thread()
    close_entry()
    if current_thread then
      local end_line = current_thread.end_line
      current_thread.target_line = (end_line < total_lines) and (end_line + 1) or total_lines
      threads[#threads + 1] = current_thread
      current_thread = nil
      current_indent = nil
      current_delim = nil
    end
  end

  for idx, line in ipairs(lines) do
    local c = extract_comment(line, delims, current_indent, current_delim)
    if c then
      local inner = c.inner
      local has_right = c.delim.right ~= ""
      local inner_no_trailing = has_right and inner:gsub(" $", "") or inner
      local lead_ws, after_ws = inner_no_trailing:match("^([ \t]*)(.*)$")

      -- Allow new headers freely outside a thread; inside a thread, require <= 1 leading
      -- space after the delimiter so indented quoted REVIEW:/AGENT: lines stay body text.
      local can_start_header = (not current_thread) or (#lead_ws <= 1)
      local header = can_start_header and M.parse_header(after_ws) or nil

      if header then
        if not current_thread then
          current_thread = {
            id = "inline:" .. file_path .. ":" .. idx,
            source = "inline",
            file = file_path,
            side = "modified",
            start_line = idx,
            end_line = idx,
            target_line = idx,
            entries = {},
            context = "",
          }
          current_indent = c.indent
          current_delim = c.delim
        else
          close_entry()
        end

        local hdr_prefix = after_ws:match("^(REVIEW:)")
          or after_ws:match("^(AGENT%([^)]*%):)")
          or after_ws:match("^(AGENT:)")
          or ""
        local header_start_col = c.inner_start_col + #lead_ws
        local header_end_col = header_start_col + #hdr_prefix
        local after_hdr = after_ws:sub(#hdr_prefix + 1)
        local gap_ws = after_hdr:match("^(%s*)") or ""
        local body_start_col = header_end_col + #gap_ws
        local body_end_col = c.inner_start_col + #inner_no_trailing
        if body_end_col > c.inner_end_col then
          body_end_col = c.inner_end_col
        end

        spans[#spans + 1] = {
          row = idx - 1,
          kind = "header",
          author = header.author,
          header_start_col = header_start_col,
          header_end_col = header_end_col,
          body_start_col = (header.rest ~= "") and body_start_col or nil,
          body_end_col = (header.rest ~= "") and body_end_col or nil,
        }

        current_entry = {
          author = header.author,
          model = header.model,
          effort = header.effort,
          body = "",
          start_line = idx,
          end_line = idx,
        }
        current_body = { header.rest }
      elseif current_entry then
        -- Strip single commentstring space after delimiter, then up to 2 continuation spaces.
        local cont = inner_no_trailing
        if cont:sub(1, 1) == " " then
          cont = cont:sub(2)
        end
        local cont_offset = #inner_no_trailing - #cont
        if cont:sub(1, 2) == "  " then
          cont = cont:sub(3)
          cont_offset = cont_offset + 2
        end
        current_body[#current_body + 1] = cont
        current_entry.end_line = idx

        local cont_start_col = c.inner_start_col + cont_offset
        local cont_end_col = c.inner_start_col + #inner_no_trailing
        if cont_end_col > c.inner_end_col then
          cont_end_col = c.inner_end_col
        end
        if cont_end_col > cont_start_col then
          spans[#spans + 1] = {
            row = idx - 1,
            kind = "body",
            body_start_col = cont_start_col,
            body_end_col = cont_end_col,
          }
        end
      end
    else
      close_thread()
    end
  end

  close_thread()
  return threads, spans
end

---@param lines string[]
---@param file_path string
---@param cs_override? string
---@return table[]
function M.parse_lines(lines, file_path, cs_override)
  local threads = parse_lines_internal(lines, file_path, cs_override)
  return threads
end

---@param bufnr integer
---@param file_path string
---@return table[]
function M.parse_buffer(bufnr, file_path)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return {}
  end
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local cs = M.get_commentstring(bufnr, 0, 0)
  return M.parse_lines(lines, file_path, cs)
end

---@param threads table[]
---@param line_1idx integer
---@return table|nil
function M.find_thread_at(threads, line_1idx)
  if type(threads) ~= "table" or not line_1idx then
    return nil
  end
  local line = tonumber(line_1idx)
  if not line then
    return nil
  end

  for _, t in ipairs(threads) do
    if line >= t.start_line and line <= t.end_line then
      return t
    end
  end
  for _, t in ipairs(threads) do
    if line == t.target_line then
      return t
    end
  end
  return nil
end

---@param bufnr integer
---@return boolean ok
---@return string|nil err
local function maybe_save(bufnr)
  if vim.bo[bufnr].buftype ~= "" then
    return true, nil
  end
  if vim.api.nvim_buf_get_name(bufnr) == "" then
    return true, nil
  end
  if not vim.bo[bufnr].modified then
    return true, nil
  end
  if vim.bo[bufnr].readonly then
    return false, "buffer is readonly"
  end
  if not vim.bo[bufnr].modifiable then
    return false, "buffer is not modifiable"
  end
  local ok, err = pcall(vim.api.nvim_buf_call, bufnr, function()
    vim.cmd("silent write")
  end)
  if not ok then
    return false, tostring(err)
  end
  return true, nil
end

local function resolve_inline_wrap_width(bufnr, opts)
  if opts.wrap == false then
    return nil
  end
  if type(opts.wrap_width) == "number" and opts.wrap_width > 0 then
    return math.floor(opts.wrap_width)
  end
  if opts.wrap == true or wrap.is_enabled(bufnr) then
    return wrap.target_width(bufnr, nil, "inline")
  end
  return nil
end

---@param bufnr integer
---@param line_1idx integer
---@param body string
---@param opts? { author?: "user"|"agent", model?: string, effort?: string, save?: boolean, wrap?: boolean, wrap_width?: integer }
---@return boolean ok
---@return table|string result_or_err
function M.insert_comment(bufnr, line_1idx, body, opts)
  opts = opts or {}
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return false, "Invalid buffer"
  end
  if not vim.bo[bufnr].modifiable then
    return false, "Buffer is not modifiable"
  end

  local line_count = vim.api.nvim_buf_line_count(bufnr)
  local target = math.max(1, math.min(line_count, math.floor(tonumber(line_1idx) or 1)))
  local insert_row = target - 1

  local cs, lang = M.get_commentstring(bufnr, insert_row, 0)
  if not cs then
    return false, "No Treesitter grammar or commentstring available"
  end
  local cs_left, cs_right = M.split_commentstring(cs)
  if not cs_left or not cs_right then
    return false, "Invalid commentstring: " .. tostring(cs)
  end

  local ref_line = vim.api.nvim_buf_get_lines(bufnr, insert_row, insert_row + 1, false)[1] or ""
  local indent = ref_line:match("^([ \t]*)") or ""
  local header = M.format_header(opts.author or "user", opts.model, opts.effort)
  local max_width = resolve_inline_wrap_width(bufnr, opts)
  local new_lines = M.format_lines(indent, cs_left, cs_right, header, body or "", max_width and { max_width = max_width } or nil)

  vim.api.nvim_buf_set_lines(bufnr, insert_row, insert_row, false, new_lines)
  local save_error = nil
  if opts.save then
    local saved, save_err = maybe_save(bufnr)
    if not saved then
      save_error = save_err
    end
  end
  M.highlight_buffer(bufnr)

  return true, {
    ok = true,
    mode = "inline",
    start_line = insert_row + 1,
    end_line = insert_row + #new_lines,
    lang = lang,
    save_error = save_error,
  }
end

---@param bufnr integer
---@param line_1idx integer
---@param body string
---@param opts? { author?: "user"|"agent", model?: string, effort?: string, save?: boolean, wrap?: boolean, wrap_width?: integer }
---@return boolean ok
---@return table|string result_or_err
function M.reply_thread(bufnr, line_1idx, body, opts)
  opts = opts or {}
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return false, "Invalid buffer"
  end
  if not vim.bo[bufnr].modifiable then
    return false, "Buffer is not modifiable"
  end

  local target = math.floor(tonumber(line_1idx) or 1)
  local file_name = vim.api.nvim_buf_get_name(bufnr)
  local threads = M.parse_buffer(bufnr, file_name)
  local thread = M.find_thread_at(threads, target)
  if not thread then
    local local_cs = M.get_commentstring(bufnr, math.max(0, target - 1), 0)
    if local_cs then
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      thread = M.find_thread_at(M.parse_lines(lines, file_name, local_cs), target)
    end
  end
  if not thread then
    return false, "No review thread found at line " .. tostring(target)
  end

  local cs, lang = M.get_commentstring(bufnr, math.max(0, thread.start_line - 1), 0)
  if not cs then
    return false, "No Treesitter grammar or commentstring available"
  end
  local cs_left, cs_right = M.split_commentstring(cs)
  if not cs_left or not cs_right then
    return false, "Invalid commentstring: " .. tostring(cs)
  end

  local start_row = math.max(0, thread.start_line - 1)
  local ref_line = vim.api.nvim_buf_get_lines(bufnr, start_row, start_row + 1, false)[1] or ""
  local indent = ref_line:match("^([ \t]*)") or ""
  local header = M.format_header(opts.author or "user", opts.model, opts.effort)
  local max_width = resolve_inline_wrap_width(bufnr, opts)
  local new_lines = M.format_lines(indent, cs_left, cs_right, header, body or "", max_width and { max_width = max_width } or nil)

  vim.api.nvim_buf_set_lines(bufnr, thread.end_line, thread.end_line, false, new_lines)
  local save_error = nil
  if opts.save then
    local saved, save_err = maybe_save(bufnr)
    if not saved then
      save_error = save_err
    end
  end
  M.highlight_buffer(bufnr)

  return true, {
    ok = true,
    mode = "inline",
    start_line = thread.start_line,
    end_line = thread.end_line + #new_lines,
    lang = lang,
    save_error = save_error,
  }
end

---@param bufnr integer
---@param line_1idx integer
---@param opts? { save?: boolean }
---@return boolean ok
---@return table|string result_or_err
function M.resolve_thread(bufnr, line_1idx, opts)
  opts = opts or {}
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) then
    return false, "Invalid buffer"
  end
  if not vim.bo[bufnr].modifiable then
    return false, "Buffer is not modifiable"
  end

  local target = math.floor(tonumber(line_1idx) or 1)
  local file_name = vim.api.nvim_buf_get_name(bufnr)
  local threads = M.parse_buffer(bufnr, file_name)
  local thread = M.find_thread_at(threads, target)
  if not thread then
    local local_cs = M.get_commentstring(bufnr, math.max(0, target - 1), 0)
    if local_cs then
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      thread = M.find_thread_at(M.parse_lines(lines, file_name, local_cs), target)
    end
  end
  if not thread then
    return false, "No review thread found at line " .. tostring(target)
  end

  vim.api.nvim_buf_set_lines(bufnr, thread.start_line - 1, thread.end_line, false, {})
  local save_error = nil
  if opts.save then
    local saved, save_err = maybe_save(bufnr)
    if not saved then
      save_error = save_err
    end
  end
  M.highlight_buffer(bufnr)

  return true, {
    ok = true,
    mode = "inline",
    start_line = thread.start_line,
    end_line = thread.end_line,
    save_error = save_error,
  }
end

---@param bufnr integer
function M.highlight_buffer(bufnr)
  if not bufnr or not vim.api.nvim_buf_is_valid(bufnr) or not vim.api.nvim_buf_is_loaded(bufnr) then
    return
  end

  vim.api.nvim_buf_clear_namespace(bufnr, NS, 0, -1)
  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  if #lines == 0 then
    return
  end

  local file_name = vim.api.nvim_buf_get_name(bufnr)
  local cs = M.get_commentstring(bufnr, 0, 0)
  local _, spans = parse_lines_internal(lines, file_name, cs)

  for _, sp in ipairs(spans) do
    local line = lines[sp.row + 1]
    if line then
      local line_len = #line
      if sp.kind == "header" then
        local hs = math.max(0, math.min(line_len, sp.header_start_col))
        local he = math.max(hs, math.min(line_len, sp.header_end_col))
        if he > hs then
          local hl = (sp.author == "agent") and "ReviewMcpAgentHeader" or "ReviewMcpUserHeader"
          pcall(vim.api.nvim_buf_set_extmark, bufnr, NS, sp.row, hs, {
            end_col = he,
            hl_group = hl,
          })
        end
        if sp.body_start_col and sp.body_end_col then
          local bs = math.max(0, math.min(line_len, sp.body_start_col))
          local be = math.max(bs, math.min(line_len, sp.body_end_col))
          if be > bs then
            pcall(vim.api.nvim_buf_set_extmark, bufnr, NS, sp.row, bs, {
              end_col = be,
              hl_group = "ReviewMcpBody",
            })
          end
        end
      elseif sp.kind == "body" then
        local bs = math.max(0, math.min(line_len, sp.body_start_col))
        local be = math.max(bs, math.min(line_len, sp.body_end_col))
        if be > bs then
          pcall(vim.api.nvim_buf_set_extmark, bufnr, NS, sp.row, bs, {
            end_col = be,
            hl_group = "ReviewMcpBody",
          })
        end
      end
    end
  end
end

return M
