local config = require("review_mcp.config")
local git = require("review_mcp.git")
local codediff = require("review_mcp.codediff")
local scanner = require("review_mcp.comments.scanner")

local uv = vim.uv or vim.loop

local M = {}

local servers = {}
local leave_autocmd_set = false

local function canonical_root(git_root)
  if not git_root or git_root == "" then
    return nil
  end
  return git.get_root(git_root) or git_root
end

local function safe_close(handle)
  if handle and not handle:is_closing() then
    pcall(handle.close, handle)
  end
end

local function ensure_dir(dir)
  if not dir or dir == "" or dir == "/" then
    return true
  end
  local stat = uv.fs_stat(dir)
  if stat then
    if stat.type == "directory" then
      return true
    end
    return false, "path exists and is not a directory: " .. dir
  end
  local parent = vim.fs.dirname(dir)
  if parent and parent ~= dir then
    local ok, err = ensure_dir(parent)
    if not ok then
      return false, err
    end
  end
  local ok, err, err_name = uv.fs_mkdir(dir, 448) -- 0700
  if not ok and err_name ~= "EEXIST" then
    return false, err or ("failed to create directory: " .. dir)
  end
  return true
end

local function stop_waiter_timer(waiter)
  if waiter.timer then
    pcall(waiter.timer.stop, waiter.timer)
    safe_close(waiter.timer)
    waiter.timer = nil
  end
end

local function remove_client(server, client_state)
  if client_state.closed then
    return
  end
  client_state.closed = true
  server.clients[client_state.pipe] = nil
  pcall(client_state.pipe.read_stop, client_state.pipe)
  safe_close(client_state.pipe)

  local kept = {}
  for _, waiter in ipairs(server.waiters) do
    if waiter.client == client_state then
      stop_waiter_timer(waiter)
    else
      table.insert(kept, waiter)
    end
  end
  server.waiters = kept
end

local function send_json(client_state, payload)
  if client_state.closed or client_state.pipe:is_closing() then
    return false
  end
  local ok, encoded = pcall(vim.json.encode, payload)
  if not ok then
    return false
  end
  local wrote = pcall(client_state.pipe.write, client_state.pipe, encoded .. "\n")
  return wrote
end

local function send_result(client_state, id, result)
  if result == nil then
    result = vim.empty_dict()
  end
  return send_json(client_state, { id = id, result = result })
end

local function send_error(client_state, id, message, code)
  return send_json(client_state, {
    id = id,
    error = {
      code = code or -32000,
      message = tostring(message),
    },
  })
end

local function remove_waiter(server, target)
  local kept = {}
  local found = false
  for _, waiter in ipairs(server.waiters) do
    if waiter == target then
      found = true
    else
      table.insert(kept, waiter)
    end
  end
  server.waiters = kept
  return found
end

local function handle_request(server, client_state, req)
  local id = req.id
  local method = req.method
  local params = type(req.params) == "table" and req.params or {}

  if type(method) ~= "string" or method == "" then
    send_error(client_state, id, "Invalid request: missing method", -32600)
    return
  end

  if method == "ping" then
    send_result(client_state, id, {
      ok = true,
      git_root = server.git_root,
      pid = vim.fn.getpid(),
    })
    return
  end

  if method == "await_review" then
    if server.pending_trigger ~= nil then
      local payload = server.pending_trigger
      server.pending_trigger = nil
      send_result(client_state, id, payload)
      return
    end

    local waiter = {
      client = client_state,
      id = id,
      timer = nil,
    }
    table.insert(server.waiters, waiter)

    local timeout_s = tonumber(params.timeout_seconds)
    if timeout_s and timeout_s > 0 then
      local timer = uv.new_timer()
      waiter.timer = timer
      timer:start(
        math.floor(timeout_s * 1000),
        0,
        vim.schedule_wrap(function()
          local removed = remove_waiter(server, waiter)
          stop_waiter_timer(waiter)
          if removed and not client_state.closed then
            send_result(client_state, id, { status = "timeout" })
          end
        end)
      )
    end
    return
  end

  if method == "get_review_context" then
    local tab = codediff.find_tab_for_repo(server.git_root)
    local has_codediff = tab ~= nil
    local changed_files
    if has_codediff then
      local cd_files = codediff.get_files(tab)
      if type(cd_files) == "table" and #cd_files > 0 then
        changed_files = cd_files
      else
        changed_files = git.get_changed_files(server.git_root) or {}
      end
    else
      changed_files = git.get_changed_files(server.git_root) or {}
    end

    send_result(client_state, id, {
      git_root = server.git_root,
      head_sha = git.get_head_sha(server.git_root),
      has_codediff = has_codediff,
      changed_files = changed_files,
    })
    return
  end

  if method == "list_comments" then
    local opts = {}
    if type(params.file) == "string" and params.file ~= "" then
      opts.file = git.rel_path(server.git_root, params.file)
    end
    local comments = scanner.scan_repo(server.git_root, opts) or {}
    send_result(client_state, id, {
      git_root = server.git_root,
      head_sha = git.get_head_sha(server.git_root),
      comments = comments,
    })
    return
  end

  local mutation_actions = {
    reply_comment = "reply",
    add_comment = "add",
    resolve_comment = "resolve",
  }
  local action = mutation_actions[method]
  if action then
    local mut_params = vim.deepcopy(params)
    if type(mut_params.file) == "string" and mut_params.file ~= "" then
      mut_params.file = git.rel_path(server.git_root, mut_params.file)
    end
    local ok, res = scanner.apply_mutation(server.git_root, action, mut_params)
    if not ok then
      send_error(client_state, id, res or ("Failed to " .. action .. " comment"))
      return
    end

    codediff.refresh_repo(server.git_root)
    local target_file = (type(res) == "table" and res.file) or mut_params.file
    if type(target_file) == "string" and target_file ~= "" then
      codediff.rerender_file(server.git_root, target_file)
    end

    if type(res) == "table" then
      send_result(client_state, id, res)
    else
      send_result(client_state, id, { ok = true })
    end
    return
  end

  send_error(client_state, id, "Method not found: " .. method, -32601)
end

local function handle_line(server, client_state, line)
  local ok, decoded = pcall(vim.json.decode, line)
  if not ok or type(decoded) ~= "table" then
    send_error(client_state, vim.NIL, "Invalid JSON payload", -32700)
    return
  end
  handle_request(server, client_state, decoded)
end

local function ensure_leave_autocmd()
  if leave_autocmd_set then
    return
  end
  leave_autocmd_set = true
  local group = vim.api.nvim_create_augroup("review_mcp_ipc", { clear = true })
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      M.stop_all()
    end,
  })
end

function M.socket_path(git_root)
  local env_sock = vim.env.REVIEW_MCP_SOCKET
  if env_sock and env_sock ~= "" then
    return env_sock
  end

  local cfg = config.get()
  if type(cfg) == "table" and type(cfg.socket_path) == "string" and cfg.socket_path ~= "" then
    return cfg.socket_path
  end

  local base = vim.env.XDG_RUNTIME_DIR
  if not base or base == "" then
    base = vim.env.TMPDIR
  end
  if not base or base == "" then
    base = "/tmp"
  end
  if #base > 1 then
    base = base:gsub("/+$", "")
  end

  local root = canonical_root(git_root) or ""
  local hash = git.repo_hash(root)
  return base .. "/review-mcp/" .. hash .. ".sock"
end

function M.start(git_root)
  local root = canonical_root(git_root)
  if not root then
    return nil, "Invalid git_root"
  end

  if servers[root] then
    return servers[root]
  end

  local path = M.socket_path(root)
  local dir = vim.fs.dirname(path)
  local dir_ok, dir_err = ensure_dir(dir)
  if not dir_ok then
    return nil, dir_err
  end

  local stat = uv.fs_stat(path)
  if stat then
    uv.fs_unlink(path)
  end

  local pipe = uv.new_pipe(false)
  if not pipe then
    return nil, "Failed to allocate IPC pipe"
  end

  local bind_ok, bind_err = pipe:bind(path)
  if not bind_ok then
    safe_close(pipe)
    return nil, "Failed to bind IPC socket " .. path .. ": " .. tostring(bind_err)
  end

  pcall(uv.fs_chmod, path, 384) -- 0600

  local server = {
    git_root = root,
    path = path,
    pipe = pipe,
    clients = {},
    waiters = {},
    pending_trigger = nil,
  }

  local listen_ok, listen_err = pipe:listen(16, function(err)
    if err then
      return
    end
    local client = uv.new_pipe(false)
    if not client then
      return
    end
    local accept_ok = pipe:accept(client)
    if not accept_ok then
      safe_close(client)
      return
    end

    local client_state = {
      pipe = client,
      buf = "",
      closed = false,
    }
    server.clients[client] = client_state

    client:read_start(function(read_err, chunk)
      if read_err or not chunk then
        vim.schedule(function()
          remove_client(server, client_state)
        end)
        return
      end

      client_state.buf = client_state.buf .. chunk
      local lines = {}
      while true do
        local nl = client_state.buf:find("\n", 1, true)
        if not nl then
          break
        end
        local line = client_state.buf:sub(1, nl - 1):gsub("\r$", "")
        client_state.buf = client_state.buf:sub(nl + 1)
        if line ~= "" then
          table.insert(lines, line)
        end
      end

      if #lines > 0 then
        vim.schedule(function()
          if client_state.closed then
            return
          end
          for _, line in ipairs(lines) do
            handle_line(server, client_state, line)
          end
        end)
      end
    end)
  end)

  if not listen_ok then
    safe_close(pipe)
    pcall(uv.fs_unlink, path)
    return nil, "Failed to listen on IPC socket " .. path .. ": " .. tostring(listen_err)
  end

  servers[root] = server
  ensure_leave_autocmd()
  return server
end

function M.stop(git_root)
  local root = git_root and canonical_root(git_root) or nil
  if not root then
    M.stop_all()
    return
  end

  local server = servers[root]
  if not server then
    return
  end
  servers[root] = nil

  for _, waiter in ipairs(server.waiters) do
    stop_waiter_timer(waiter)
  end
  server.waiters = {}

  local clients = {}
  for _, client_state in pairs(server.clients) do
    table.insert(clients, client_state)
  end
  for _, client_state in ipairs(clients) do
    client_state.closed = true
    pcall(client_state.pipe.read_stop, client_state.pipe)
    safe_close(client_state.pipe)
  end
  server.clients = {}

  safe_close(server.pipe)
  if server.path then
    pcall(uv.fs_unlink, server.path)
  end
end

function M.stop_all()
  local roots = {}
  for root in pairs(servers) do
    table.insert(roots, root)
  end
  for _, root in ipairs(roots) do
    M.stop(root)
  end
end

function M.status(git_root)
  local root = git_root and canonical_root(git_root) or nil
  local server
  if root then
    server = servers[root]
  else
    local first_root, first_server = next(servers)
    root = first_root
    server = first_server
  end

  return {
    running = server ~= nil,
    socket_path = server and server.path or (root and M.socket_path(root) or nil),
    git_root = root,
    waiters = server and #server.waiters or 0,
    has_pending_trigger = server ~= nil and server.pending_trigger ~= nil,
  }
end

function M.trigger_review(git_root, payload)
  local server, err = M.start(git_root)
  if not server then
    return nil, err
  end

  if #server.waiters > 0 then
    local waiters = server.waiters
    server.waiters = {}
    local delivered = 0
    for _, waiter in ipairs(waiters) do
      stop_waiter_timer(waiter)
      if send_result(waiter.client, waiter.id, payload) then
        delivered = delivered + 1
      end
    end
    server.pending_trigger = nil
    return { delivered = delivered, queued = false }
  end

  server.pending_trigger = payload
  return { delivered = 0, queued = true }
end

return M
