-- Run with: nvim --headless -u NONE -l tests/run_lua_tests.lua

local uv = vim.uv or vim.loop

local script_path = debug.getinfo(1, "S").source:sub(2)
local repo_root = vim.fn.fnamemodify(script_path, ":p:h:h")
vim.opt.rtp:prepend(repo_root)

local passed = 0
local failed = 0

local function assert_true(cond, msg)
  if not cond then
    error(msg or "expected truthy value", 2)
  end
end

local function assert_eq(got, want, msg)
  if got ~= want then
    error(string.format("%s: got %s, want %s", msg or "mismatch", vim.inspect(got), vim.inspect(want)), 2)
  end
end

local function test(name, fn)
  local ok, err = pcall(fn)
  if ok then
    passed = passed + 1
    print("PASS: " .. name)
  else
    failed = failed + 1
    print("FAIL: " .. name .. "\n  " .. tostring(err))
  end
end

local function run_cmd(cmd)
  local res = vim.system(cmd, { text = true, timeout = 5000 }):wait()
  if res.code ~= 0 then
    error("command failed: " .. table.concat(cmd, " ") .. "\n" .. (res.stderr or ""))
  end
  return res.stdout or ""
end

local function make_temp_dir(prefix)
  local tmpl = "/tmp/" .. prefix .. "-XXXXXX"
  local out = run_cmd({ "mktemp", "-d", tmpl }):gsub("[\r\n]+$", "")
  return out
end

local function write_file(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
end

local function read_file(path)
  local f = assert(io.open(path, "rb"))
  local content = f:read("*a")
  f:close()
  return content
end

local function rm_rf(path)
  if path and path ~= "" then
    pcall(vim.fn.delete, path, "rf")
  end
end

local function setup_temp_repo()
  local dir = make_temp_dir("rmcp-lua")
  run_cmd({ "git", "-C", dir, "init", "-b", "main" })
  run_cmd({ "git", "-C", dir, "config", "user.email", "test@example.com" })
  run_cmd({ "git", "-C", dir, "config", "user.name", "Test User" })
  write_file(dir .. "/app.lua", "local M = {}\n\nfunction M.add(a, b)\n  return a + b\nend\n\nreturn M\n")
  write_file(dir .. "/removed.lua", "return 42\n")
  write_file(dir .. "/notes.notts", "plain line 1\nplain line 2\n")
  run_cmd({ "git", "-C", dir, "add", "." })
  run_cmd({ "git", "-C", dir, "commit", "-m", "initial" })
  -- Modify app.lua and remove removed.lua
  write_file(dir .. "/app.lua", "local M = {}\n\nfunction M.add(a, b)\n  return a + b + 0\nend\n\nreturn M\n")
  vim.fn.delete(dir .. "/removed.lua")
  return dir
end

local function send_ipc(sock_path, req_tbl, timeout_ms)
  timeout_ms = timeout_ms or 3000
  local pipe = uv.new_pipe(false)
  local done = false
  local response = nil
  local err_msg = nil
  local buf = ""

  pipe:connect(sock_path, function(conn_err)
    if conn_err then
      err_msg = "connect: " .. tostring(conn_err)
      done = true
      return
    end
    pipe:read_start(function(read_err, chunk)
      if read_err then
        err_msg = "read: " .. tostring(read_err)
        done = true
        return
      end
      if not chunk then
        done = true
        return
      end
      buf = buf .. chunk
      local nl = buf:find("\n", 1, true)
      if nl then
        local line = buf:sub(1, nl - 1)
        local ok, dec = pcall(vim.json.decode, line)
        if not ok then
          err_msg = "decode: " .. tostring(dec)
        else
          response = dec
        end
        done = true
      end
    end)
    pipe:write(vim.json.encode(req_tbl) .. "\n")
  end)

  local ok = vim.wait(timeout_ms, function()
    return done
  end, 10)
  pcall(pipe.read_stop, pipe)
  if not pipe:is_closing() then
    pcall(pipe.close, pipe)
  end
  assert_true(ok, "IPC request timed out: " .. tostring(req_tbl.method))
  assert_true(err_msg == nil, "IPC error: " .. tostring(err_msg))
  return response
end

-- Isolate XDG_DATA_HOME so virtual store tests never touch user data.
local orig_data_home = vim.env.XDG_DATA_HOME
local test_data_home = make_temp_dir("rmcp-data")
vim.env.XDG_DATA_HOME = test_data_home

local config = require("review_mcp.config")
local git = require("review_mcp.git")
local treesitter = require("review_mcp.comments.treesitter")
local virtual = require("review_mcp.comments.virtual")
local scanner = require("review_mcp.comments.scanner")
local codediff = require("review_mcp.codediff")
local ipc = require("review_mcp.ipc")
local review_mcp = require("review_mcp")

review_mcp.setup({ auto_start_ipc = false, auto_save = true })

test("treesitter inline comment insert, multi-line reply, parse, highlight, resolve", function()
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].filetype = "lua"
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
    "local M = {}",
    "  function M.foo()",
    "    return 1",
    "  end",
    "return M",
  })

  assert_true(treesitter.has_treesitter(bufnr, 1, 0), "lua treesitter parser should be available")

  local ok, res = treesitter.insert_comment(bufnr, 2, "Why indent here?\nSecond line", {
    author = "user",
    save = false,
  })
  assert_true(ok, "insert_comment failed: " .. tostring(res))
  assert_eq(res.mode, "inline", "insert mode")
  assert_eq(res.start_line, 2, "start_line")
  assert_eq(res.end_line, 3, "end_line")

  local ok_rep, rep = treesitter.reply_thread(bufnr, 2, "Keeping indentation.\nGuard added.", {
    author = "agent",
    model = "claude-sonnet-4",
    effort = "high",
    save = false,
  })
  assert_true(ok_rep, "reply_thread failed: " .. tostring(rep))
  assert_eq(rep.end_line, 5, "reply end_line")

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  assert_eq(lines[2], "  -- REVIEW: Why indent here?", "user header line")
  assert_eq(lines[3], "  --   Second line", "user continuation line")
  assert_eq(lines[4], "  -- AGENT(model=claude-sonnet-4,effort=high): Keeping indentation.", "agent header line")
  assert_eq(lines[5], "  --   Guard added.", "agent continuation line")
  assert_eq(lines[6], "  function M.foo()", "target line preserved")

  local threads = treesitter.parse_buffer(bufnr, "sample.lua")
  assert_eq(#threads, 1, "expected 1 merged thread")
  assert_eq(#threads[1].entries, 2, "expected 2 entries")
  assert_eq(threads[1].entries[1].author, "user", "entry 1 author")
  assert_eq(threads[1].entries[2].author, "agent", "entry 2 author")
  assert_eq(threads[1].entries[2].model, "claude-sonnet-4", "entry 2 model")
  assert_eq(threads[1].entries[2].effort, "high", "entry 2 effort")

  local ns = vim.api.nvim_get_namespaces()["review_mcp_inline"]
  assert_true(ns ~= nil, "review_mcp_inline namespace must exist")
  local marks = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {})
  assert_true(#marks >= 4, "expected highlight extmarks on comment lines")

  local ok_res = treesitter.resolve_thread(bufnr, 6, { save = false })
  assert_true(ok_res, "resolve_thread via target_line should succeed")
  local after = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  assert_eq(#after, 5, "lines restored after resolve")
  assert_eq(after[2], "  function M.foo()", "code line shifted back")

  vim.api.nvim_buf_delete(bufnr, { force = true })
end)

test("virtual fallback on non-treesitter filetype and removed file", function()
  local repo = setup_temp_repo()

  -- Non-treesitter filetype
  local ok1, res1 = scanner.apply_mutation(repo, "add", {
    file = "notes.notts",
    line = 2,
    side = "modified",
    author = "user",
    body = "Check plain note",
  })
  assert_true(ok1, "non-ts add failed: " .. tostring(res1))
  assert_eq(res1.mode, "virtual", "non-ts file should use virtual mode")
  assert_eq(res1.fallback_reason, "no_treesitter", "non-ts fallback_reason")

  -- Removed file on original side
  local ok2, res2 = scanner.apply_mutation(repo, "add", {
    file = "removed.lua",
    line = 1,
    side = "original",
    author = "agent",
    model = "claude-sonnet-4",
    effort = "medium",
    body = "Was this removal intentional?",
  })
  assert_true(ok2, "removed file add failed: " .. tostring(res2))
  assert_eq(res2.mode, "virtual", "removed file should use virtual mode")
  assert_eq(res2.fallback_reason, "original_pane", "original pane fallback_reason")

  -- Removed file on modified side reports file_removed
  local ok3, res3 = scanner.apply_mutation(repo, "add", {
    file = "removed.lua",
    line = 1,
    side = "modified",
    author = "user",
    body = "Removed file modified-side check",
  })
  assert_true(ok3, "file_removed add failed: " .. tostring(res3))
  assert_eq(res3.mode, "virtual", "file_removed should use virtual mode")
  assert_eq(res3.fallback_reason, "file_removed", "file_removed fallback_reason")

  -- Verify persistence via virtual.list
  local vthreads = virtual.list(repo)
  assert_eq(#vthreads, 3, "expected 3 persisted virtual threads")

  -- Verify virt_lines rendering
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].filetype = "reviewmcptestnotts"
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "plain line 1", "plain line 2" })
  virtual.render_buffer(bufnr, repo, "notes.notts", "modified")
  local vns = vim.api.nvim_get_namespaces()["review_mcp_virtual"]
  assert_true(vns ~= nil, "review_mcp_virtual namespace must exist")
  local vmarks = vim.api.nvim_buf_get_extmarks(bufnr, vns, 0, -1, { details = true })
  assert_eq(#vmarks, 1, "expected 1 virt_lines extmark")
  assert_true(vmarks[1][4].virt_lines ~= nil and #vmarks[1][4].virt_lines >= 1, "virt_lines populated")
  assert_eq(vmarks[1][4].virt_lines_above, true, "virt_lines_above should be true")

  vim.api.nvim_buf_delete(bufnr, { force = true })
  virtual.clear_all(repo)
  rm_rf(repo)
end)

test("codediff validate_head_session and CodeDiffRender autocmd", function()
  local repo = setup_temp_repo()
  local head_sha = git.get_head_sha(repo)
  assert_true(head_sha ~= nil and #head_sha >= 7, "head sha must exist")

  local mod_buf = vim.api.nvim_create_buf(false, true)
  vim.bo[mod_buf].filetype = "lua"
  vim.api.nvim_buf_set_lines(mod_buf, 0, -1, false, {
    "-- REVIEW: check this line",
    "return 1",
  })
  local orig_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(orig_buf, 0, -1, false, { "return 42" })
  virtual.add_comment(repo, "removed.lua", "original", 1, 1, "Deleted comment", { author = "user" })

  local mock_session = nil
  local orig_codediff = package.loaded["codediff"]
  package.loaded["codediff"] = {
    get_session = function()
      return mock_session
    end,
    get_files = function()
      return { { path = "app.lua", group = "unstaged", status = "M" } }
    end,
    refresh = function()
      return true
    end,
    set_keymap = function()
      return true
    end,
  }

  local cases = {
    { name = "status mode nil/nil", mode = "explorer", orig = nil, mod = nil, want = true },
    { name = "working tree", mode = "explorer", orig = "HEAD", mod = "WORKING", want = true },
    { name = "staged index", mode = "explorer", orig = head_sha, mod = ":0", want = true },
    { name = "matching head sha", mode = "standalone", orig = head_sha:sub(1, 10), mod = "WORKING", want = true },
    { name = "non-HEAD sha", mode = "explorer", orig = "deadbeef1234", mod = "WORKING", want = false },
    { name = "non-HEAD modified sha", mode = "explorer", orig = "HEAD", mod = "deadbeef1234", want = false },
    { name = "history mode", mode = "history", orig = nil, mod = nil, want = false },
  }

  for _, tc in ipairs(cases) do
    mock_session = {
      tabpage = vim.api.nvim_get_current_tabpage(),
      git_root = repo,
      mode = tc.mode,
      original = { bufnr = orig_buf, revision = tc.orig, path = "removed.lua" },
      modified = { bufnr = mod_buf, revision = tc.mod, path = "app.lua" },
    }
    local ok, err = codediff.validate_head_session()
    assert_eq(ok, tc.want, tc.name .. " (" .. tostring(err) .. ")")
  end

  -- Trigger CodeDiffRender and verify both inline highlight and virtual extmarks are applied
  mock_session = {
    tabpage = vim.api.nvim_get_current_tabpage(),
    git_root = repo,
    mode = "explorer",
    original = { bufnr = orig_buf, revision = "HEAD", path = "removed.lua" },
    modified = { bufnr = mod_buf, revision = "WORKING", path = "app.lua" },
  }
  vim.api.nvim_exec_autocmds("User", {
    pattern = "CodeDiffRender",
    modeline = false,
    data = {
      tabpage = vim.api.nvim_get_current_tabpage(),
      path = "removed.lua",
      original_bufnr = orig_buf,
      modified_bufnr = mod_buf,
      layout = "side-by-side",
    },
  })

  local ins = vim.api.nvim_get_namespaces()["review_mcp_inline"]
  local vns = vim.api.nvim_get_namespaces()["review_mcp_virtual"]
  assert_true(ins ~= nil and #vim.api.nvim_buf_get_extmarks(mod_buf, ins, 0, -1, {}) >= 1, "inline hl applied on CodeDiffRender")
  assert_true(vns ~= nil and #vim.api.nvim_buf_get_extmarks(orig_buf, vns, 0, -1, {}) == 1, "virt_lines applied on CodeDiffRender")

  package.loaded["codediff"] = orig_codediff
  vim.api.nvim_buf_delete(mod_buf, { force = true })
  vim.api.nvim_buf_delete(orig_buf, { force = true })
  virtual.clear_all(repo)
  rm_rf(repo)
end)

test("ipc server ping, list_comments, await_review (queued and live), add/reply/resolve", function()
  local repo = setup_temp_repo()
  local sock = make_temp_dir("rmcp-sock") .. "/test.sock"
  local prev_env = vim.env.REVIEW_MCP_SOCKET
  vim.env.REVIEW_MCP_SOCKET = sock

  local srv, err = ipc.start(repo)
  assert_true(srv ~= nil, "ipc.start failed: " .. tostring(err))
  assert_eq(ipc.socket_path(repo), sock, "socket_path should honor REVIEW_MCP_SOCKET")

  -- 1. ping
  local ping = send_ipc(sock, { id = 1, method = "ping", params = vim.empty_dict() })
  assert_eq(ping.result.ok, true, "ping ok")
  assert_eq(ping.result.git_root, git.get_root(repo), "ping git_root")

  -- 2. add_comment (inline lua)
  local add_res = send_ipc(sock, {
    id = 2,
    method = "add_comment",
    params = {
      file = "app.lua",
      line = 4,
      body = "Review return value",
      model = "claude-sonnet-4",
      effort = "low",
    },
  })
  assert_eq(add_res.result.ok, true, "add_comment ok")
  assert_eq(add_res.result.mode, "inline", "add_comment mode")
  assert_true(read_file(repo .. "/app.lua"):find("AGENT%(model=claude%-sonnet%-4,effort=low%): Review return value") ~= nil, "agent comment written to disk")

  -- 3. list_comments
  local list_res = send_ipc(sock, { id = 3, method = "list_comments", params = vim.empty_dict() })
  assert_eq(#list_res.result.comments, 1, "list_comments count")

  -- 4. reply_comment
  local rep_res = send_ipc(sock, {
    id = 4,
    method = "reply_comment",
    params = {
      file = "app.lua",
      line = 4,
      body = "Follow-up reply",
      model = "claude-sonnet-4",
      effort = "high",
    },
  })
  assert_eq(rep_res.result.ok, true, "reply_comment ok")
  assert_eq(rep_res.result.mode, "inline", "reply_comment mode")

  -- 5. queued-before-await trigger
  local qres = ipc.trigger_review(repo, {
    status = "triggered",
    prompt = "queued prompt",
    git_root = git.get_root(repo),
    head_sha = git.get_head_sha(repo),
    changed_files = {},
    comments = list_res.result.comments,
  })
  assert_eq(qres.queued, true, "should queue when no waiter")
  local await_q = send_ipc(sock, { id = 5, method = "await_review", params = { timeout_seconds = 2 } })
  assert_eq(await_q.result.status, "triggered", "queued await status")
  assert_eq(await_q.result.prompt, "queued prompt", "queued await prompt")

  -- 6. triggered-while-awaiting
  local pipe = uv.new_pipe(false)
  local live_res = nil
  local buf = ""
  pipe:connect(sock, function(conn_err)
    assert(not conn_err, tostring(conn_err))
    pipe:read_start(function(_, chunk)
      if chunk then
        buf = buf .. chunk
        local nl = buf:find("\n", 1, true)
        if nl then
          live_res = vim.json.decode(buf:sub(1, nl - 1))
        end
      end
    end)
    pipe:write(vim.json.encode({ id = 6, method = "await_review", params = { timeout_seconds = 5 } }) .. "\n")
  end)

  assert_true(vim.wait(2000, function()
    return ipc.status(repo).waiters == 1
  end, 10), "waiter did not register")

  local tres = ipc.trigger_review(repo, {
    status = "triggered",
    prompt = "live prompt",
    git_root = git.get_root(repo),
    head_sha = git.get_head_sha(repo),
    changed_files = {},
    comments = {},
  })
  assert_eq(tres.delivered, 1, "should deliver to live waiter")
  assert_true(vim.wait(2000, function()
    return live_res ~= nil
  end, 10), "live waiter did not receive payload")
  assert_eq(live_res.result.status, "triggered", "live status")
  assert_eq(live_res.result.prompt, "live prompt", "live prompt")
  pcall(pipe.read_stop, pipe)
  if not pipe:is_closing() then
    pcall(pipe.close, pipe)
  end

  -- 7. resolve_comment
  local res_res = send_ipc(sock, {
    id = 7,
    method = "resolve_comment",
    params = { file = "app.lua", line = 4 },
  })
  assert_eq(res_res.result.ok, true, "resolve_comment ok")
  assert_true(read_file(repo .. "/app.lua"):find("AGENT%(") == nil, "agent comment removed on resolve")

  ipc.stop(repo)
  vim.env.REVIEW_MCP_SOCKET = prev_env
  rm_rf(vim.fn.fnamemodify(sock, ":h"))
  rm_rf(repo)
end)

test("inline comment wrapping when wrap is enabled and disabled", function()
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].filetype = "lua"
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, {
    "local M = {}",
    "  return 1",
  })

  local long_user = "This is a deliberately long review comment that should wrap cleanly onto multiple lines when wrap is enabled."
  local long_agent = "Here is a detailed agent explanation covering the rationale and edge cases so that the line wraps cleanly after the header."

  local ok_ins, ins = treesitter.insert_comment(bufnr, 2, long_user, {
    author = "user",
    save = false,
    wrap = true,
    wrap_width = 50,
  })
  assert_true(ok_ins, "wrapped insert_comment failed: " .. tostring(ins))
  assert_true(ins.end_line > ins.start_line, "long user comment should wrap across multiple lines")

  local ok_rep, rep = treesitter.reply_thread(bufnr, 2, long_agent, {
    author = "agent",
    model = "claude-sonnet-4",
    effort = "high",
    save = false,
    wrap = true,
    wrap_width = 50,
  })
  assert_true(ok_rep, "wrapped reply_thread failed: " .. tostring(rep))

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  for i = ins.start_line, rep.end_line do
    local w = vim.fn.strdisplaywidth(lines[i])
    assert_true(w <= 50, string.format("wrapped line %d width %d > 50: %q", i, w, lines[i]))
  end

  local threads = treesitter.parse_buffer(bufnr, "wrap_test.lua")
  assert_eq(#threads, 1, "wrapped thread should parse as 1 thread")
  assert_eq(#threads[1].entries, 2, "wrapped thread should have 2 entries")
  assert_eq(threads[1].entries[1].body:gsub("\n", " "), long_user, "user body round-trip")
  assert_eq(threads[1].entries[2].body:gsub("\n", " "), long_agent, "agent body round-trip without leading newline")

  assert_true(treesitter.resolve_thread(bufnr, rep.end_line + 1, { save = false }), "resolve wrapped thread")
  assert_eq(#vim.api.nvim_buf_get_lines(bufnr, 0, -1, false), 2, "buffer restored after resolve")

  -- With wrap = false, comment stays on a single line.
  local ok_nowrap, nw = treesitter.insert_comment(bufnr, 2, long_user, {
    author = "user",
    save = false,
    wrap = false,
  })
  assert_true(ok_nowrap, "unwrapped insert_comment failed")
  assert_eq(nw.start_line, nw.end_line, "wrap = false should keep comment on 1 line")

  vim.api.nvim_buf_delete(bufnr, { force = true })
end)

test("virtual comment wrapping respects window wrap and width", function()
  local repo = setup_temp_repo()
  local long_body = "This virtual review comment is intentionally long so it wraps nicely inside a narrow split window when wrap is enabled."
  virtual.add_comment(repo, "notes.notts", "modified", 1, 1, long_body, {
    author = "agent",
    model = "claude-sonnet-4",
    effort = "high",
  })

  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.bo[bufnr].filetype = "reviewmcptestnotts"
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "line 1", "line 2" })
  vim.cmd("vsplit")
  local win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(win, bufnr)
  vim.api.nvim_win_set_width(win, 42)

  local vns = vim.api.nvim_get_namespaces()["review_mcp_virtual"]
  local wrap_mod = require("review_mcp.comments.wrap")
  local text_w = wrap_mod.win_text_width(win)

  -- Enabled wrap -> multiple virt_lines within window text width
  vim.wo[win].wrap = true
  virtual.render_buffer(bufnr, repo, "notes.notts", "modified", { win = win })
  local marks_wrap = vim.api.nvim_buf_get_extmarks(bufnr, vns, 0, -1, { details = true })
  assert_eq(#marks_wrap, 1, "expected 1 wrapped virtual extmark")
  local vlines = marks_wrap[1][4].virt_lines
  assert_true(#vlines > 2, "expected long virtual comment to wrap into >2 lines, got " .. tostring(#vlines))
  local min_header_w = vim.fn.strdisplaywidth("│ AGENT(model=claude-sonnet-4,effort=high):")
  for i, row in ipairs(vlines) do
    local total_w = 0
    for _, chunk in ipairs(row) do
      total_w = total_w + vim.fn.strdisplaywidth(chunk[1])
    end
    if i == 1 and min_header_w > text_w then
      assert_eq(total_w, min_header_w, "oversized header line should contain header only without body text")
    else
      assert_true(total_w <= text_w, string.format("virt_line %d width %d > text_w %d", i, total_w, text_w))
    end
  end

  -- Disabled wrap -> single unwrapped virtual line
  vim.wo[win].wrap = false
  virtual.render_buffer(bufnr, repo, "notes.notts", "modified", { win = win })
  local marks_nowrap = vim.api.nvim_buf_get_extmarks(bufnr, vns, 0, -1, { details = true })
  assert_eq(#marks_nowrap, 1, "expected 1 unwrapped virtual extmark")
  assert_eq(#marks_nowrap[1][4].virt_lines, 1, "wrap=false should render 1 virt_line")

  vim.api.nvim_win_close(win, true)
  vim.api.nvim_buf_delete(bufnr, { force = true })
  virtual.clear_all(repo)
  rm_rf(repo)
end)

test("codediff resolve_cursor_target in inline layout checks buffer identity before shared winid", function()
  local repo = setup_temp_repo()
  local win = vim.api.nvim_get_current_win()
  local orig_buf = vim.api.nvim_create_buf(false, true)
  local mod_buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(orig_buf, 0, -1, false, { "return 1" })
  vim.api.nvim_buf_set_lines(mod_buf, 0, -1, false, { "return 2" })

  local orig_codediff = package.loaded["codediff"]
  package.loaded["codediff"] = {
    get_session = function()
      return {
        tabpage = vim.api.nvim_get_current_tabpage(),
        git_root = repo,
        layout = "inline",
        mode = "explorer",
        original = { bufnr = orig_buf, winid = win, revision = "HEAD", path = "removed.lua" },
        modified = { bufnr = mod_buf, winid = win, revision = "WORKING", path = "app.lua" },
      }
    end,
  }

  vim.api.nvim_win_set_buf(win, mod_buf)
  local t_mod, err_mod = codediff.resolve_cursor_target({ line = 1 })
  assert_true(t_mod ~= nil, "inline modified target failed: " .. tostring(err_mod))
  assert_eq(t_mod.side, "modified", "inline layout showing mod_buf must resolve to modified")
  assert_eq(t_mod.file, "app.lua", "inline modified file path")

  vim.api.nvim_win_set_buf(win, orig_buf)
  local t_orig, err_orig = codediff.resolve_cursor_target({ line = 1 })
  assert_true(t_orig ~= nil, "inline original target failed: " .. tostring(err_orig))
  assert_eq(t_orig.side, "original", "inline layout showing orig_buf must resolve to original")
  assert_eq(t_orig.file, "removed.lua", "inline original file path")

  package.loaded["codediff"] = orig_codediff
  vim.api.nvim_win_set_buf(win, vim.api.nvim_create_buf(false, true))
  vim.api.nvim_buf_delete(mod_buf, { force = true })
  vim.api.nvim_buf_delete(orig_buf, { force = true })
  rm_rf(repo)
end)

-- Restore env and cleanup
vim.env.XDG_DATA_HOME = orig_data_home
rm_rf(test_data_home)

print(string.format("\nSummary: %d passed, %d failed", passed, failed))
if failed > 0 then
  vim.cmd("cquit 1")
end
