local M = {}

M.defaults = {
  default_prompt = "Read all REVIEW: inline comments and address them.",
  auto_start_ipc = true,
  auto_save = true,
  install_on_missing = false,
  binary_path = nil,
  socket_path = nil,
  context_radius = 5,
  wrap = nil,
  wrap_width = nil,
  keymaps = {
    comment = "<leader>rc",
    reply = "<leader>rr",
    resolve = "<leader>rx",
    next_comment = "]r",
    prev_comment = "[r",
    list = "<leader>rl",
    start_review = "<leader>rs",
  },
  highlights = {
    ReviewMcpUserHeader = { fg = "#e5c07b", bold = true },
    ReviewMcpAgentHeader = { fg = "#61afef", bold = true },
    ReviewMcpBody = { fg = "#abb2bf", italic = true },
    ReviewMcpVirtualBorder = { fg = "#5c6370" },
  },
}

M.options = vim.deepcopy(M.defaults)

---@param opts table|nil
---@return table
function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
  return M.options
end

---@return table
function M.get()
  return M.options
end

return M
