if vim.g.loaded_review_mcp then
  return
end
vim.g.loaded_review_mcp = true

if vim.fn.has("nvim-0.10") == 0 then
  return
end

vim.api.nvim_create_user_command("ReviewComment", function(opts)
  require("review_mcp").comment({
    line1 = opts.line1,
    line2 = opts.line2,
    body = opts.args ~= "" and opts.args or nil,
  })
end, {
  range = true,
  nargs = "*",
  desc = "Add a review comment",
})

vim.api.nvim_create_user_command("ReviewReply", function(opts)
  require("review_mcp").reply({
    body = opts.args ~= "" and opts.args or nil,
  })
end, {
  nargs = "*",
  desc = "Reply to review comment at cursor",
})

vim.api.nvim_create_user_command("ReviewResolve", function()
  require("review_mcp").resolve()
end, {
  desc = "Resolve review comment at cursor",
})

vim.api.nvim_create_user_command("ReviewClean", function(opts)
  require("review_mcp").clean({ bang = opts.bang })
end, {
  bang = true,
  desc = "Clean review comments (use ! for all files)",
})

vim.api.nvim_create_user_command("ReviewNext", function()
  require("review_mcp").next_comment()
end, {
  desc = "Jump to next review comment",
})

vim.api.nvim_create_user_command("ReviewPrev", function()
  require("review_mcp").prev_comment()
end, {
  desc = "Jump to previous review comment",
})

vim.api.nvim_create_user_command("ReviewList", function()
  require("review_mcp").list_comments()
end, {
  desc = "List review comments in quickfix",
})

vim.api.nvim_create_user_command("ReviewStart", function(opts)
  require("review_mcp").start_review({ prompt = opts.args })
end, {
  nargs = "*",
  desc = "Start or queue an agent review",
})

vim.api.nvim_create_user_command("ReviewStatus", function()
  require("review_mcp").status()
end, {
  desc = "Show review-mcp IPC and session status",
})

vim.api.nvim_create_user_command("ReviewInstall", function()
  require("review_mcp").install()
end, {
  desc = "Build and install the review-mcp binary",
})
