-- Isolated local Neovim configuration for testing review-mcp.nvim end-to-end
-- with esmuellert/codediff.nvim without touching your personal Neovim config.
--
-- Usage:
--   ./dev/run.sh
--   ./dev/run.sh --codediff
--   nvim -u dev/init.lua

local source = debug.getinfo(1, "S").source:sub(2)
local repo_root = vim.fn.fnamemodify(source, ":p:h:h")
local dev_root = repo_root .. "/.nvim-dev"
local lazypath = dev_root .. "/lazy/lazy.nvim"

vim.fn.mkdir(dev_root .. "/lazy", "p")
vim.fn.mkdir(dev_root .. "/readme", "p")

vim.g.mapleader = " "
vim.g.maplocalleader = " "

vim.opt.number = true
vim.opt.relativenumber = false
vim.opt.termguicolors = true
vim.opt.signcolumn = "yes"
vim.opt.updatetime = 250

if not (vim.uv or vim.loop).fs_stat(lazypath) then
  local out = vim.system({
    "git",
    "clone",
    "--filter=blob:none",
    "--branch=stable",
    "https://github.com/folke/lazy.nvim.git",
    lazypath,
  }, { text = true }):wait()
  if out.code ~= 0 then
    error("Failed to clone lazy.nvim:\n" .. (out.stderr or out.stdout or ""))
  end
end

vim.opt.rtp:prepend(lazypath)

require("lazy").setup({
  root = dev_root .. "/lazy",
  lockfile = dev_root .. "/lazy-lock.json",
  state = dev_root .. "/state.json",
  pkg = { cache = dev_root .. "/pkg-cache.lua" },
  readme = { root = dev_root .. "/readme" },
  rocks = { enabled = false },
  change_detection = { enabled = false },
  checker = { enabled = false },
  spec = {
    {
      "esmuellert/codediff.nvim",
      lazy = false,
      opts = {},
    },
    {
      dir = repo_root,
      name = "review-mcp.nvim",
      dependencies = { "esmuellert/codediff.nvim" },
      lazy = false,
      opts = {
        auto_start_ipc = true,
        auto_save = true,
      },
    },
  },
})
