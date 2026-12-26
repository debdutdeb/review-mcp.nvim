<img src="assets/icon.svg" width="64" height="64" alt="">

# review-mcp.nvim

Inline code review comments for Neovim built on top of [`esmuellert/codediff.nvim`](https://github.com/esmuellert/codediff.nvim), paired with a zero-dependency Go static MCP server (`review-mcp`) that wakes an existing agent session via `await_review`.

## Features

- **Treesitter-first inline comments**: Inserts real source-code comments directly above commented lines using the active Treesitter language grammar and `commentstring` (supporting embedded languages as well as line and block comment syntax):
  ```lua
  -- REVIEW: Why are we mutating state here?
  -- AGENT(model=claude-sonnet-4,effort=high): Mutating in place avoids an allocation.
  ```
- **Wrap-aware comments**: Automatically wraps both inline comments and `virt_lines` comments when Neovim's `wrap` option is enabled (honoring global `wrap` inside CodeDiff panes where `codediff.nvim` resets window-local `wrap = false` for scrollbind).
- **Automatic `virt_lines` fallback**: Falls back to Neovim `virt_lines` extmarks persisted under `stdpath("data")/review-mcp/<repo-hash>.json` when commenting on a removed file (`side = "original"`) or when no Treesitter grammar is available.
- **`HEAD`-only review invariant**: Reviews always target `HEAD` (working tree vs. `HEAD` in `:CodeDiff`). To review an older commit, check out that commit before starting review. History mode and non-`HEAD` commit comparisons are rejected cleanly.
- **Wait-and-wake MCP integration + Slash Commands**: Exposes MCP Prompts (`start` and `review`) so an existing agent session can park on `await_review` with a short slash command instead of pasting a long prompt.

## Requirements

- Neovim `>= 0.10` (`>= 0.12` for `vim.pack`)
- [`esmuellert/codediff.nvim`](https://github.com/esmuellert/codediff.nvim)
- `git`
- Go `>= 1.22` (only needed to build the static `review-mcp` binary; zero third-party Go or Lua dependencies)

## Installation

### `vim.pack` (Neovim 0.12+)

Register the `PackChanged` hook **before** `vim.pack.add()` so `bin/review-mcp` builds automatically on install and update:

```lua
vim.api.nvim_create_autocmd("PackChanged", {
  callback = function(ev)
    local name, kind = ev.data.spec.name, ev.data.kind
    if name == "review-mcp.nvim" and (kind == "install" or kind == "update") then
      if not ev.data.active then
        vim.cmd.packadd("review-mcp.nvim")
      end
      require("review_mcp").install()
    end
  end,
})

vim.pack.add({
  "https://github.com/esmuellert/codediff.nvim",
  "https://github.com/debdutdeb/review-mcp.nvim",
})

require("review_mcp").setup({
  -- All options are optional; see defaults below.
})
```

With `vim.pack`, the binary is built at:

```text
~/.local/share/nvim/site/pack/core/opt/review-mcp.nvim/bin/review-mcp
```

### `lazy.nvim`

```lua
{
  "debdutdeb/review-mcp.nvim",
  dependencies = { "esmuellert/codediff.nvim" },
  build = ":ReviewInstall",
  opts = {
    -- Optional overrides (defaults shown below)
    default_prompt = "Read all REVIEW: inline comments and address them.",
    auto_start_ipc = true,
    auto_save = true,
    context_radius = 5,
    wrap = nil,       -- nil = follow Neovim 'wrap' (global 'wrap' in CodeDiff), true/false to force
    wrap_width = nil, -- nil = textwidth / window text width, or integer max display columns
    keymaps = {
      comment = "<leader>rc",
      reply = "<leader>rr",
      resolve = "<leader>rx",
      next_comment = "]r",
      prev_comment = "[r",
      list = "<leader>rl",
      start_review = "<leader>rs",
    },
  },
}
```

With `lazy.nvim`, the binary is built at:

```text
~/.local/share/nvim/lazy/review-mcp.nvim/bin/review-mcp
```

### Standalone `review-mcp` Binary

If you prefer installing the binary onto your `$PATH` or building it manually:

```sh
# Install to $GOPATH/bin (or $GOBIN)
CGO_ENABLED=0 go install github.com/debdutdeb/review-mcp.nvim/cmd/review-mcp@latest

# Or build from a local checkout
CGO_ENABLED=0 go build -o bin/review-mcp ./cmd/review-mcp
```

## Connecting an Existing Agent Session (MCP Setup)

Both the Neovim plugin and `review-mcp` automatically derive the same repository-scoped Unix domain socket path from the canonical `git rev-parse --show-toplevel` directory:

```text
<$XDG_RUNTIME_DIR|$TMPDIR|/tmp>/review-mcp/<sha256(canonical_git_root)[:16]>.sock
```

Because of this automatic pairing, any Neovim instance and any existing agent session running inside the same git repository discover each other with zero per-repo configuration.

### `agy` (Antigravity CLI)

```sh
# vim.pack (Neovim 0.12+)
agy mcp add review-mcp -- ~/.local/share/nvim/site/pack/core/opt/review-mcp.nvim/bin/review-mcp

# lazy.nvim
agy mcp add review-mcp -- ~/.local/share/nvim/lazy/review-mcp.nvim/bin/review-mcp
```

### Claude Code

```sh
# vim.pack (Neovim 0.12+)
claude mcp add review-mcp -- ~/.local/share/nvim/site/pack/core/opt/review-mcp.nvim/bin/review-mcp

# lazy.nvim
claude mcp add review-mcp -- ~/.local/share/nvim/lazy/review-mcp.nvim/bin/review-mcp
```

### Codex CLI

```sh
# vim.pack (Neovim 0.12+)
codex mcp add review-mcp -- ~/.local/share/nvim/site/pack/core/opt/review-mcp.nvim/bin/review-mcp

# lazy.nvim
codex mcp add review-mcp -- ~/.local/share/nvim/lazy/review-mcp.nvim/bin/review-mcp
```

Or in `~/.codex/config.toml`:

```toml
[mcp_servers.review-mcp]
command = "/home/you/.local/share/nvim/site/pack/core/opt/review-mcp.nvim/bin/review-mcp" # or .../lazy/review-mcp.nvim/bin/review-mcp
```

### Generic MCP JSON (`mcpServers`)

`--repo` defaults to `.` (the agent's working directory), so it can be omitted when the agent launches inside the target repository or passed explicitly when it does not:

```json
{
  "mcpServers": {
    "review-mcp": {
      "command": "/home/you/.local/share/nvim/site/pack/core/opt/review-mcp.nvim/bin/review-mcp"
    }
  }
}
```

Use `/home/you/.local/share/nvim/lazy/review-mcp.nvim/bin/review-mcp` if installed with `lazy.nvim`, or pass `"args": ["--repo", "/path/to/your/repo"]` when the agent starts outside the repository.

### CLI Flags & Environment Variables

- `--repo <dir>`: Target git repository (defaults to `.`)
- `--socket <path>`: Explicit Unix socket path override
- `--version`: Print version and exit
- `REVIEW_MCP_SOCKET`: Environment variable override for the socket path (takes precedence over both Neovim's `socket_path` option and the hashed default path)

## Using Against an Existing Session

1. **Park the existing session using the MCP prompt slash command.**  
   `review-mcp` exposes MCP Prompts (`prompts/list` / `prompts/get`) so you do not have to paste a long prompt every time. Depending on your client, invoke `start` as a slash command (for example `/review-mcp:start` or `/mcp__review-mcp__start`):

   - Optional arguments: `timeout_seconds` (default `120`), `model`, `effort`, `once` (`"true"` to stop after one trigger instead of looping back to `await_review`).
   - For clients that do not expose MCP Prompts as slash commands, send a short instruction like: *"Call `review-mcp`'s `await_review` (re-arming on timeout) and handle each `:ReviewStart` trigger using `reply_comment`/`add_comment`."*

   Startup order does not matter:
   - If Neovim isn't open yet, `await_review` retries connecting every 200ms until the socket appears.
   - If you run `:ReviewStart` before the agent calls `await_review`, Neovim queues the trigger (`pending_trigger`) and delivers it immediately on the next `await_review` call.

2. **Open `:CodeDiff` and leave inline comments.**  
   Review your working tree against `HEAD` (to review an older commit, check it out first before starting review). Add comments with `<leader>rc` (normal or visual mode) or `:ReviewComment [text]`. Run `:ReviewStatus` to verify `ipc_running: true` and `waiters: 1` (or `pending_trigger: true` if you triggered early).

3. **Push `:ReviewStart [prompt]`.**  
   Examples:
   ```vim
   " Review / Q&A only
   :ReviewStart answer my REVIEW comments inline without editing code

   " Fix pass
   :ReviewStart address all REVIEW comments and reply inline
   ```
   Running `:ReviewStart` with no arguments sends `opts.default_prompt` (`"Read all REVIEW: inline comments and address them."`).

4. **Iterate live and clean up before committing.**  
   Any `AGENT(model=...,effort=...):` replies and file edits refresh automatically inside `codediff.nvim`. Follow up with `<leader>rr` / `:ReviewReply [text]` and run `:ReviewStart` again for another round. When finished, strip review blocks with `<leader>rx` (`:ReviewResolve`), `:ReviewClean` (current file), or `:ReviewClean!` (all changed/tracked files in the review).

## MCP Prompts (Slash Commands)

| Prompt | Arguments | Description |
| --- | --- | --- |
| `start` | `timeout_seconds?`, `model?`, `effort?`, `once?` | Parks the agent on `await_review` so `:ReviewStart` wakes it (re-arms on timeout and loops unless `once="true"`). |
| `review` | `instruction?`, `model?`, `effort?` | Immediately inspects existing `REVIEW:` comments via `get_review_context` and `list_comments` without waiting for `:ReviewStart`. |

## MCP Tools

| Tool | Description |
| --- | --- |
| `await_review(timeout_seconds?)` | Blocks until `:ReviewStart [prompt]` is run in Neovim (or returns `{"status":"timeout"}` if `timeout_seconds` elapses). |
| `get_review_context()` | Returns `git_root`, `head_sha`, `has_codediff`, and `changed_files`. |
| `list_comments(file?)` | Lists all inline `REVIEW:`/`AGENT:` threads and virtual fallback threads with surrounding context. |
| `reply_comment(file, line, body, model?, effort?, side?)` | Appends an `AGENT(model=...,effort=...):` reply to an existing thread and refreshes `codediff.nvim`. |
| `add_comment(file, line, body, model?, effort?, side?)` | Inserts a new inline `AGENT(...)` comment (or virtual comment for removed/non-TS files) and refreshes `codediff.nvim`. |
| `resolve_comment(file, line, side?)` | Removes the inline comment block (or virtual thread) and refreshes `codediff.nvim`. |

## Commands & Default Keymaps

Commands work inside `:CodeDiff` tabs and regular git working-tree buffers. Default keymaps are registered tab-locally via `codediff.set_keymap()` inside CodeDiff sessions.

| Command | Keymap | Action |
| --- | --- | --- |
| `:ReviewComment [text]` | `<leader>rc` (`n`/`x`) | Add a `REVIEW:` comment (opens floating composer if no text given). |
| `:ReviewReply [text]` | `<leader>rr` | Reply to the thread at cursor. |
| `:ReviewResolve` | `<leader>rx` | Resolve/remove the thread at cursor. |
| `:ReviewClean[!]` | — | Remove all review comments in the current file (or all files with `!`). |
| `:ReviewNext` | `]r` | Jump to next review comment. |
| `:ReviewPrev` | `[r` | Jump to previous review comment. |
| `:ReviewList` | `<leader>rl` | Open review comments in the quickfix list. |
| `:ReviewStart [prompt]` | `<leader>rs` | Wake a waiting `await_review` agent (or queue for the next call). |
| `:ReviewStatus` | — | Show IPC socket, waiter count, pending trigger, session validity, and comment count. |
| `:ReviewInstall` | — | Build `bin/review-mcp` with `CGO_ENABLED=0 go build`. |

## Comment Format

- User notes: `REVIEW: <text>`
- Agent notes: `AGENT(model=<model_slug>,effort=<effort_level>): <text>` (falls back to `AGENT(model=...):`, `AGENT(effort=...):`, or `AGENT:` when metadata is omitted).
- Multi-line bodies keep every line as a valid comment using two leading spaces after the comment prefix.
- When `wrap` is enabled (or `opts.wrap = true`), both inline and `virt_lines` comments wrap on word boundaries to `opts.wrap_width`, `textwidth`, or the window text width.

## Troubleshooting

- **Socket mismatch / agent never wakes up**: Run `:ReviewStatus` in Neovim and compare `socket_path` with your agent's repo. If the agent was started outside the repo directory, pass `--repo /path/to/repo` (or set the same `REVIEW_MCP_SOCKET` in both Neovim and the MCP server config). Also check `waiters` (should be `1` while the agent is parked on `await_review`) and `ipc_running` (should be `true`).
- **`review-mcp only supports reviewing against HEAD; check out the target commit first`**: `:CodeDiff` is open in history mode or comparing non-`HEAD` revisions. Close it, check out the commit you want to review, and open `:CodeDiff` against `HEAD` (working tree or staged).
- **Comments appear as virtual lines instead of real comments**: `virt_lines` fallback activates intentionally when commenting on a removed file (`side = "original"`) or when no Treesitter parser / `commentstring` is available for that buffer's language.

## Local Dev / Testing Config

An isolated Neovim configuration with `lazy.nvim`, `esmuellert/codediff.nvim`, and your local `review-mcp.nvim` checkout lives in `dev/` (all plugins, lockfile, native binaries, and XDG directories are isolated under `.nvim-dev/` and gitignored so your personal Neovim config is untouched):

```sh
# Launch isolated Neovim (builds bin/review-mcp if missing)
./dev/run.sh

# Launch directly into :CodeDiff
./dev/run.sh --codediff

# Or invoke Neovim directly with isolated XDG dirs
XDG_CONFIG_HOME=.nvim-dev/xdg/config XDG_DATA_HOME=.nvim-dev/xdg/data XDG_STATE_HOME=.nvim-dev/xdg/state XDG_CACHE_HOME=.nvim-dev/xdg/cache nvim -u dev/init.lua
```

Once `.nvim-dev/` is bootstrapped, `go test -v -race ./...` also runs `TestEndToEndWithRealCodeDiff` against the real `esmuellert/codediff.nvim` workspace and `bin/review-mcp` binary.

## Testing

```sh
# Go unit tests (with race detector) and static build
go test -v -race ./...
CGO_ENABLED=0 go test ./...
CGO_ENABLED=0 go build -o bin/review-mcp ./cmd/review-mcp

# Neovim headless Lua tests
nvim --headless -u NONE -l tests/run_lua_tests.lua
```
