package tests

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/debdutdeb/review-mcp.nvim/internal/ipc"
)

type mcpResponse struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Result  json.RawMessage `json:"result"`
	Error   *struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
	} `json:"error"`
}

type mcpToolResult struct {
	Content []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	} `json:"content"`
	IsError bool `json:"isError"`
}

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

type mcpClient struct {
	t      *testing.T
	stdin  io.WriteCloser
	reader *bufio.Reader
	mu     sync.Mutex
	nextID int
}

func (c *mcpClient) send(req map[string]any) {
	c.t.Helper()
	c.mu.Lock()
	defer c.mu.Unlock()
	b, err := json.Marshal(req)
	if err != nil {
		c.t.Fatalf("marshal mcp request: %v", err)
	}
	b = append(b, '\n')
	if _, err := c.stdin.Write(b); err != nil {
		c.t.Fatalf("write mcp request: %v", err)
	}
}

func (c *mcpClient) call(method string, params any) mcpResponse {
	c.t.Helper()
	c.mu.Lock()
	c.nextID++
	id := c.nextID
	c.mu.Unlock()

	c.send(map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"method":  method,
		"params":  params,
	})
	return c.readResp()
}

func (c *mcpClient) readResp() mcpResponse {
	c.t.Helper()
	line, err := c.reader.ReadBytes('\n')
	if err != nil {
		c.t.Fatalf("read mcp response: %v (partial=%q)", err, string(line))
	}
	var resp mcpResponse
	if err := json.Unmarshal(bytes.TrimSpace(line), &resp); err != nil {
		c.t.Fatalf("decode mcp response %q: %v", string(line), err)
	}
	return resp
}

func (c *mcpClient) callTool(name string, args map[string]any) mcpToolResult {
	c.t.Helper()
	resp := c.call("tools/call", map[string]any{
		"name":      name,
		"arguments": args,
	})
	if resp.Error != nil {
		c.t.Fatalf("tools/call %s rpc error: %+v", name, resp.Error)
	}
	var tr mcpToolResult
	if err := json.Unmarshal(resp.Result, &tr); err != nil {
		c.t.Fatalf("unmarshal tool result for %s: %v", name, err)
	}
	return tr
}

func runGit(t *testing.T, dir string, args ...string) {
	t.Helper()
	cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v failed: %v\n%s", args, err, string(out))
	}
}

func shortDir(t *testing.T, prefix string) string {
	t.Helper()
	dir, err := os.MkdirTemp("", prefix)
	if err != nil {
		t.Fatalf("MkdirTemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}

func TestEndToEndReviewMCP(t *testing.T) {
	if _, err := exec.LookPath("nvim"); err != nil {
		t.Skip("nvim not installed")
	}

	repoRoot, err := filepath.Abs("..")
	if err != nil {
		t.Fatalf("abs repo root: %v", err)
	}

	// Verify bundled lua treesitter parser is present before running full e2e.
	if out, err := exec.Command("nvim", "--headless", "-u", "NONE", "-c", `lua assert(pcall(vim.treesitter.language.inspect, "lua"))`, "-c", "qa").CombinedOutput(); err != nil {
		t.Skipf("lua treesitter parser unavailable: %v (%s)", err, string(out))
	}

	// Build static review-mcp binary into a temp path.
	binDir := shortDir(t, "rmcp-bin-")
	binPath := filepath.Join(binDir, "review-mcp")
	buildCmd := exec.Command("go", "build", "-o", binPath, "./cmd/review-mcp")
	buildCmd.Dir = repoRoot
	buildCmd.Env = append(os.Environ(), "CGO_ENABLED=0")
	if out, err := buildCmd.CombinedOutput(); err != nil {
		t.Fatalf("build review-mcp: %v\n%s", err, string(out))
	}

	// Create temporary git repo with modified app.lua and deleted removed.lua.
	gitDir := shortDir(t, "rmcp-git-")
	runGit(t, gitDir, "init", "-b", "main")
	runGit(t, gitDir, "config", "user.email", "test@example.com")
	runGit(t, gitDir, "config", "user.name", "Test User")

	appLua := filepath.Join(gitDir, "app.lua")
	removedLua := filepath.Join(gitDir, "removed.lua")
	if err := os.WriteFile(appLua, []byte("local M = {}\nfunction M.sum(a, b)\n  return a + b\nend\nreturn M\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(removedLua, []byte("return 'old'\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGit(t, gitDir, "add", ".")
	runGit(t, gitDir, "commit", "-m", "initial")

	if err := os.WriteFile(appLua, []byte("local M = {}\nfunction M.sum(a, b)\n  return a + b + 0\nend\nreturn M\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(removedLua); err != nil {
		t.Fatal(err)
	}

	// Use deterministic socket path computed via REVIEW_MCP_SOCKET=="" check AND explicit socket dir.
	sockDir := shortDir(t, "rmcp-sock-")
	dataDir := shortDir(t, "rmcp-data-")
	nvimSock := filepath.Join(sockDir, "nvim.sock")
	ipcSock := filepath.Join(sockDir, "review.sock")

	// Start real headless Neovim with review-mcp.nvim loaded and IPC listening on ipcSock.
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	nvimCmd := exec.CommandContext(ctx, "nvim", "--headless", "-u", "NONE", "--listen", nvimSock,
		"--cmd", fmt.Sprintf("set rtp^=%s", repoRoot),
		"+lua vim.cmd.source(vim.fn.fnameescape(" + fmt.Sprintf("%q", filepath.Join(repoRoot, "plugin", "review-mcp.lua")) + ")); require('review_mcp').setup({ auto_start_ipc = false, auto_save = true }); assert(require('review_mcp.ipc').start(vim.fn.getcwd()))",
	)
	nvimCmd.Dir = gitDir
	nvimCmd.Env = append(os.Environ(),
		"REVIEW_MCP_SOCKET="+ipcSock,
		"XDG_DATA_HOME="+dataDir,
	)
	var nvimStderr syncBuffer
	nvimCmd.Stderr = &nvimStderr
	if err := nvimCmd.Start(); err != nil {
		t.Fatalf("start nvim: %v", err)
	}
	t.Cleanup(func() {
		_ = exec.Command("nvim", "--server", nvimSock, "--remote-send", `<Cmd>qa!<CR>`).Run()
		_ = nvimCmd.Process.Kill()
		_, _ = nvimCmd.Process.Wait()
	})

	// Wait until both Neovim RPC socket and review-mcp IPC socket are ready.
	deadline := time.Now().Add(10 * time.Second)
	for {
		if _, err1 := os.Stat(nvimSock); err1 == nil {
			if _, err2 := os.Stat(ipcSock); err2 == nil {
				break
			}
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for sockets (nvim=%s, ipc=%s)\nnvim stderr: %s", nvimSock, ipcSock, nvimStderr.String())
		}
		time.Sleep(50 * time.Millisecond)
	}

	// Verify SocketPath determinism matches Lua's socket_path when REVIEW_MCP_SOCKET is unset.
	t.Run("socket_path_matches_lua", func(t *testing.T) {
		prev := os.Getenv("REVIEW_MCP_SOCKET")
		_ = os.Unsetenv("REVIEW_MCP_SOCKET")
		defer func() {
			if prev != "" {
				_ = os.Setenv("REVIEW_MCP_SOCKET", prev)
			}
		}()

		goSock, err := ipc.SocketPath(gitDir)
		if err != nil {
			t.Fatalf("go SocketPath: %v", err)
		}
		luaExpr := fmt.Sprintf(`(function() vim.env.REVIEW_MCP_SOCKET = nil; return require("review_mcp.ipc").socket_path(%q) end)()`, gitDir)
		out, err := exec.Command("nvim", "--headless", "-u", "NONE", "--cmd", "set rtp^="+repoRoot, "-c", "lua io.write("+luaExpr+")", "-c", "qa").CombinedOutput()
		if err != nil {
			t.Fatalf("lua socket_path: %v (%s)", err, string(out))
		}
		luaSock := strings.TrimSpace(string(out))
		if goSock != luaSock {
			t.Fatalf("socket path mismatch: go=%q lua=%q", goSock, luaSock)
		}
	})

	// Start real review-mcp binary over stdio pipes.
	mcpCmd := exec.CommandContext(ctx, binPath, "--repo", gitDir, "--socket", ipcSock)
	mcpStdin, err := mcpCmd.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	mcpStdout, err := mcpCmd.StdoutPipe()
	if err != nil {
		t.Fatal(err)
	}
	var mcpStderr syncBuffer
	mcpCmd.Stderr = &mcpStderr
	if err := mcpCmd.Start(); err != nil {
		t.Fatalf("start review-mcp: %v", err)
	}
	t.Cleanup(func() {
		_ = mcpStdin.Close()
		_ = mcpCmd.Process.Kill()
		_, _ = mcpCmd.Process.Wait()
	})

	client := &mcpClient{
		t:      t,
		stdin:  mcpStdin,
		reader: bufio.NewReaderSize(mcpStdout, 64*1024),
	}

	// 1. initialize -> notifications/initialized -> tools/list
	initResp := client.call("initialize", map[string]any{
		"protocolVersion": "2024-11-05",
		"capabilities":    map[string]any{},
		"clientInfo":      map[string]any{"name": "e2e-test", "version": "1.0"},
	})
	if initResp.Error != nil {
		t.Fatalf("initialize error: %+v", initResp.Error)
	}
	client.send(map[string]any{
		"jsonrpc": "2.0",
		"method":  "notifications/initialized",
	})

	toolsResp := client.call("tools/list", map[string]any{})
	if toolsResp.Error != nil {
		t.Fatalf("tools/list error: %+v", toolsResp.Error)
	}
	var toolsList struct {
		Tools []struct {
			Name string `json:"name"`
		} `json:"tools"`
	}
	if err := json.Unmarshal(toolsResp.Result, &toolsList); err != nil {
		t.Fatal(err)
	}
	if len(toolsList.Tools) != 6 {
		t.Fatalf("expected 6 MCP tools, got %d", len(toolsList.Tools))
	}

	promptsResp := client.call("prompts/list", map[string]any{})
	if promptsResp.Error != nil {
		t.Fatalf("prompts/list error: %+v", promptsResp.Error)
	}
	var promptsList struct {
		Prompts []struct {
			Name string `json:"name"`
		} `json:"prompts"`
	}
	if err := json.Unmarshal(promptsResp.Result, &promptsList); err != nil {
		t.Fatal(err)
	}
	if len(promptsList.Prompts) != 2 || promptsList.Prompts[0].Name != "start" || promptsList.Prompts[1].Name != "review" {
		t.Fatalf("unexpected prompts list: %+v", promptsList.Prompts)
	}

	promptGetResp := client.call("prompts/get", map[string]any{
		"name":      "start",
		"arguments": map[string]string{"timeout_seconds": "60", "model": "claude-sonnet-4", "effort": "high"},
	})
	if promptGetResp.Error != nil {
		t.Fatalf("prompts/get error: %+v", promptGetResp.Error)
	}
	var promptGet struct {
		Messages []struct {
			Role    string `json:"role"`
			Content struct {
				Type string `json:"type"`
				Text string `json:"text"`
			} `json:"content"`
		} `json:"messages"`
	}
	if err := json.Unmarshal(promptGetResp.Result, &promptGet); err != nil {
		t.Fatal(err)
	}
	if len(promptGet.Messages) != 1 || promptGet.Messages[0].Role != "user" || !strings.Contains(promptGet.Messages[0].Content.Text, "await_review") {
		t.Fatalf("unexpected prompts/get result: %+v", promptGet)
	}

	// 2. Insert a REVIEW: comment in Neovim via :ReviewComment.
	nvimSend := func(keys string) {
		t.Helper()
		cmd := exec.Command("nvim", "--server", nvimSock, "--remote-send", keys)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("nvim --remote-send %q failed: %v (%s)", keys, err, string(out))
		}
	}
	nvimSend(fmt.Sprintf(`<Cmd>edit %s<CR>`, appLua))
	nvimSend(`<Cmd>3ReviewComment Check this addition<CR>`)

	// Wait until REVIEW: comment is persisted to disk.
	deadline = time.Now().Add(5 * time.Second)
	for {
		b, _ := os.ReadFile(appLua)
		if strings.Contains(string(b), "-- REVIEW: Check this addition") {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("REVIEW comment did not appear in app.lua; got:\n%s\nnvim stderr:\n%s", string(b), nvimStderr.String())
		}
		time.Sleep(50 * time.Millisecond)
	}

	// 3. Call await_review in a goroutine, then trigger :ReviewStart in Neovim.
	awaitDone := make(chan mcpToolResult, 1)
	go func() {
		awaitDone <- client.callTool("await_review", map[string]any{"timeout_seconds": 10})
	}()

	// Give await_review a moment to register on the Neovim waiter queue.
	time.Sleep(200 * time.Millisecond)
	nvimSend(`<Cmd>ReviewStart review my lua changes<CR>`)

	var awaitRes mcpToolResult
	select {
	case awaitRes = <-awaitDone:
	case <-time.After(10 * time.Second):
		t.Fatalf("await_review did not wake up; mcp stderr:\n%s\nnvim stderr:\n%s", mcpStderr.String(), nvimStderr.String())
	}
	if awaitRes.IsError || len(awaitRes.Content) == 0 {
		t.Fatalf("await_review returned error: %+v", awaitRes)
	}
	var triggerPayload struct {
		Status   string `json:"status"`
		Prompt   string `json:"prompt"`
		Comments []struct {
			File    string `json:"file"`
			Source  string `json:"source"`
			Entries []struct {
				Author string `json:"author"`
				Body   string `json:"body"`
			} `json:"entries"`
		} `json:"comments"`
	}
	if err := json.Unmarshal([]byte(awaitRes.Content[0].Text), &triggerPayload); err != nil {
		t.Fatalf("decode await_review payload %q: %v", awaitRes.Content[0].Text, err)
	}
	if triggerPayload.Status != "triggered" {
		t.Fatalf("expected status=triggered, got %q", triggerPayload.Status)
	}
	if triggerPayload.Prompt != "review my lua changes" {
		t.Fatalf("expected prompt=%q, got %q", "review my lua changes", triggerPayload.Prompt)
	}
	if len(triggerPayload.Comments) != 1 || triggerPayload.Comments[0].File != "app.lua" {
		t.Fatalf("unexpected triggered comments: %+v", triggerPayload.Comments)
	}

	// 4. reply_comment with model & effort -> verify disk file contains AGENT(model=...,effort=...) right under REVIEW:
	replyRes := client.callTool("reply_comment", map[string]any{
		"file":   "app.lua",
		"line":   3,
		"body":   "Adding 0 is redundant; consider removing it.",
		"model":  "claude-sonnet-4",
		"effort": "high",
	})
	if replyRes.IsError {
		t.Fatalf("reply_comment failed: %+v", replyRes)
	}
	diskAfterReply, err := os.ReadFile(appLua)
	if err != nil {
		t.Fatal(err)
	}
	diskText := string(diskAfterReply)
	reviewIdx := strings.Index(diskText, "  -- REVIEW: Check this addition")
	agentIdx := strings.Index(diskText, "  -- AGENT(model=claude-sonnet-4,effort=high):")
	if reviewIdx == -1 || agentIdx == -1 || agentIdx <= reviewIdx {
		t.Fatalf("expected REVIEW: followed by AGENT(...) in app.lua, got:\n%s", diskText)
	}
	for _, ln := range strings.Split(diskText, "\n") {
		if strings.Contains(ln, "-- REVIEW:") || strings.Contains(ln, "-- AGENT(") || strings.HasPrefix(ln, "  --   ") {
			if len(ln) > 80 {
				t.Fatalf("expected wrapped comment line <= 80 chars, got (%d): %q", len(ln), ln)
			}
		}
	}

	// 5. add_comment on deleted file (side: "original") -> verify mode == "virtual" and list_comments returns it.
	addVirt := client.callTool("add_comment", map[string]any{
		"file":   "removed.lua",
		"line":   1,
		"side":   "original",
		"body":   "Confirm removal is intended.",
		"model":  "claude-sonnet-4",
		"effort": "medium",
	})
	if addVirt.IsError {
		t.Fatalf("add_comment on removed.lua failed: %+v", addVirt)
	}
	var addVirtPayload struct {
		OK   bool   `json:"ok"`
		Mode string `json:"mode"`
	}
	if err := json.Unmarshal([]byte(addVirt.Content[0].Text), &addVirtPayload); err != nil {
		t.Fatal(err)
	}
	if !addVirtPayload.OK || addVirtPayload.Mode != "virtual" {
		t.Fatalf("expected virtual add_comment result, got %+v", addVirtPayload)
	}

	listRes := client.callTool("list_comments", map[string]any{})
	if listRes.IsError {
		t.Fatalf("list_comments failed: %+v", listRes)
	}
	var listPayload struct {
		Comments []struct {
			File    string `json:"file"`
			Source  string `json:"source"`
			Entries []struct {
				Author string `json:"author"`
				Model  string `json:"model"`
				Effort string `json:"effort"`
				Body   string `json:"body"`
			} `json:"entries"`
		} `json:"comments"`
	}
	if err := json.Unmarshal([]byte(listRes.Content[0].Text), &listPayload); err != nil {
		t.Fatal(err)
	}
	if len(listPayload.Comments) != 2 {
		t.Fatalf("expected 2 comments (1 inline + 1 virtual), got %+v", listPayload.Comments)
	}
	foundReply := false
	for _, c := range listPayload.Comments {
		if c.File == "app.lua" && len(c.Entries) == 2 {
			gotBody := strings.ReplaceAll(c.Entries[1].Body, "\n", " ")
			if gotBody == "Adding 0 is redundant; consider removing it." && c.Entries[1].Model == "claude-sonnet-4" && c.Entries[1].Effort == "high" {
				foundReply = true
			}
		}
	}
	if !foundReply {
		t.Fatalf("expected parsed wrapped reply in list_comments, got %+v", listPayload.Comments)
	}

	// 6. resolve_comment on app.lua -> verify comment lines cleanly stripped from disk.
	resolveRes := client.callTool("resolve_comment", map[string]any{
		"file": "app.lua",
		"line": 3,
	})
	if resolveRes.IsError {
		t.Fatalf("resolve_comment failed: %+v", resolveRes)
	}
	diskAfterResolve, err := os.ReadFile(appLua)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(string(diskAfterResolve), "REVIEW:") || strings.Contains(string(diskAfterResolve), "AGENT(") {
		t.Fatalf("expected comments to be stripped from app.lua, got:\n%s", string(diskAfterResolve))
	}
}
