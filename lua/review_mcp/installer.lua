local config = require("review_mcp.config")

local M = {}

function M.plugin_root()
  local source = debug.getinfo(1, "S").source
  if source:sub(1, 1) == "@" then
    source = source:sub(2)
  end
  local abs = vim.fn.fnamemodify(source, ":p")
  return vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(abs)))
end

function M.binary_path()
  local cfg = config.get()
  if type(cfg) == "table" and type(cfg.binary_path) == "string" and cfg.binary_path ~= "" then
    return cfg.binary_path
  end
  return M.plugin_root() .. "/bin/review-mcp"
end

function M.install(on_done)
  local root = M.plugin_root()
  local bin = M.binary_path()
  local bin_dir = vim.fs.dirname(bin)
  if bin_dir and bin_dir ~= "" then
    vim.fn.mkdir(bin_dir, "p")
  end

  vim.notify("review-mcp: building binary at " .. bin .. "...", vim.log.levels.INFO)

  vim.system(
    { "go", "build", "-o", bin, "./cmd/review-mcp" },
    {
      cwd = root,
      env = { CGO_ENABLED = "0" },
      text = true,
    },
    function(res)
      vim.schedule(function()
        if res.code == 0 then
          vim.notify("review-mcp: installed binary at " .. bin, vim.log.levels.INFO)
          if type(on_done) == "function" then
            on_done(true, bin)
          end
        else
          local msg = ""
          if type(res.stderr) == "string" and res.stderr ~= "" then
            msg = vim.trim(res.stderr)
          elseif type(res.stdout) == "string" and res.stdout ~= "" then
            msg = vim.trim(res.stdout)
          else
            msg = "exit code " .. tostring(res.code)
          end
          vim.notify("review-mcp: build failed: " .. msg, vim.log.levels.ERROR)
          if type(on_done) == "function" then
            on_done(false, msg)
          end
        end
      end)
    end
  )
end

return M
