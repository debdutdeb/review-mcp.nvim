package tests

import (
	"bufio"
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func nvimRemoteExpr(t *testing.T, nvimSock, expr string) string {
	t.Helper()
	cmd := exec.Command("nvim", "--server", nvimSock, "--remote-expr", expr)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("nvim --remote-expr %q failed: %v\n%s", expr, err, string(out))
	}
	return strings.TrimSpace(string(out))
}

func nvimRemoteSend(t *testing.T, nvimSock, keys string) {
	t.Helper()
	cmd := exec.Command("nvim", "--server", nvimSock, "--remote-send", keys)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("nvim --remote-send %q failed: %v\n%s", keys, err, string(out))
	}
}

func TestEndToEndWithRealCodeDiff(t *testing.T) {
	if _, err := exec.LookPath("nvim"); err != nil {
		t.Skip("nvim not installed")
	}

	repoRoot, err := filepath.Abs("..")
	if err != nil {
		t.Fatalf("abs repo root: %v", err)
	}

	codediffDir := filepath.Join(repoRoot, ".nvim-dev", "lazy", "codediff.nvim")
	if _, err := os.Stat(codediffDir); err != nil {
		t.Skip("codediff.nvim not bootstrapped in .nvim-dev/lazy/codediff.nvim; run ./dev/run.sh or bootstrap with lazy.nvim first")
	}

	if out, err := exec.Command("nvim", "--headless", "-u", "NONE", "-c", `lua assert(pcall(vim.treesitter.language.inspect, "lua"))`, "-c", "qa").CombinedOutput(); err != nil {
		t.Skipf("lua treesitter parser unavailable: %v (%s)", err, string(out))
	}

	// Build static review-mcp binary into temp dir.
	binDir := shortDir(t, "rmcp-cdbin-")
	binPath := filepath.Join(binDir, "review-mcp")
	buildCmd := exec.Command("go", "build", "-o", binPath, "./cmd/review-mcp")
	buildCmd.Dir = repoRoot
	buildCmd.Env = append(os.Environ(), "CGO_ENABLED=0")
	if out, err := buildCmd.CombinedOutput(); err != nil {
		t.Fatalf("build review-mcp: %v\n%s", err, string(out))
	}

	// Create temporary git repo with 2 commits so we can also verify non-HEAD rejection.
	gitDir := shortDir(t, "rmcp-cdgit-")
	runGit(t, gitDir, "init", "-b", "main")
	runGit(t, gitDir, "config", "user.email", "test@example.com")
	runGit(t, gitDir, "config", "user.name", "Test User")

	appLua := filepath.Join(gitDir, "app.lua")
	removedLua := filepath.Join(gitDir, "removed.lua")
	notesFile := filepath.Join(gitDir, "notes.notts")

	if err := os.WriteFile(appLua, []byte("local M = {}\nfunction M.sum(a, b)\n  return a + b\nend\nreturn M\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGit(t, gitDir, "add", ".")
	runGit(t, gitDir, "commit", "-m", "commit 1")

	if err := os.WriteFile(removedLua, []byte("return 'old'\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(notesFile, []byte("plain line 1\nplain line 2\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGit(t, gitDir, "add", ".")
	runGit(t, gitDir, "commit", "-m", "commit 2 (HEAD)")

	// Working tree changes against HEAD.
	if err := os.WriteFile(appLua, []byte("local M = {}\nfunction M.sum(a, b)\n  return a + b + 0\nend\nreturn M\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(removedLua); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(notesFile, []byte("plain line 1 updated\nplain line 2\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	sockDir := shortDir(t, "rmcp-cdsock-")
	xdgDir := shortDir(t, "rmcp-cdxdg-")
	nvimSock := filepath.Join(sockDir, "nvim.sock")
	ipcSock := filepath.Join(sockDir, "review.sock")
	devInit := filepath.Join(repoRoot, "dev", "init.lua")

	ctx, cancel := context.WithTimeout(context.Background(), 45*time.Second)
	defer cancel()

	nvimCmd := exec.CommandContext(ctx, "nvim", "--headless", "-u", devInit, "--listen", nvimSock)
	nvimCmd.Dir = gitDir
	nvimCmd.Env = append(os.Environ(),
		"REVIEW_MCP_SOCKET="+ipcSock,
		"XDG_CONFIG_HOME="+filepath.Join(xdgDir, "config"),
		"XDG_DATA_HOME="+filepath.Join(xdgDir, "data"),
		"XDG_STATE_HOME="+filepath.Join(xdgDir, "state"),
		"XDG_CACHE_HOME="+filepath.Join(xdgDir, "cache"),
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

	// Wait for Neovim RPC socket.
	deadline := time.Now().Add(10 * time.Second)
	for {
		if _, err := os.Stat(nvimSock); err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for nvim socket %s\nstderr: %s", nvimSock, nvimStderr.String())
		}
		time.Sleep(50 * time.Millisecond)
	}

	// Open real :CodeDiff workspace.
	nvimRemoteSend(t, nvimSock, `<Cmd>CodeDiff<CR>`)

	// Wait until codediff session exists AND auto_start_ipc opened ipcSock.
	deadline = time.Now().Add(15 * time.Second)
	for {
		sessReady := nvimRemoteExpr(t, nvimSock, `luaeval('require("codediff").get_session() ~= nil and "yes" or "no"')`)
		_, sockErr := os.Stat(ipcSock)
		if sessReady == "yes" && sockErr == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for real CodeDiff session (%s) and IPC socket (err=%v)\nnvim stderr:\n%s", sessReady, sockErr, nvimStderr.String())
		}
		time.Sleep(100 * time.Millisecond)
	}

	// Spawn real review-mcp binary over stdio pipes.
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
		"clientInfo":      map[string]any{"name": "codediff-e2e", "version": "1.0"},
	})
	if initResp.Error != nil {
		t.Fatalf("initialize error: %+v", initResp.Error)
	}
	client.send(map[string]any{"jsonrpc": "2.0", "method": "notifications/initialized"})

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

	// 2. get_review_context sees active CodeDiff session and all 3 changed files.
	ctxRes := client.callTool("get_review_context", map[string]any{})
	if ctxRes.IsError {
		t.Fatalf("get_review_context failed: %+v", ctxRes)
	}
	var reviewCtx struct {
		HasCodeDiff  bool `json:"has_codediff"`
		ChangedFiles []struct {
			Path string `json:"path"`
		} `json:"changed_files"`
	}
	if err := json.Unmarshal([]byte(ctxRes.Content[0].Text), &reviewCtx); err != nil {
		t.Fatalf("decode get_review_context %q: %v", ctxRes.Content[0].Text, err)
	}
	if !reviewCtx.HasCodeDiff {
		t.Fatalf("expected has_codediff=true, got %+v", reviewCtx)
	}
	seenFiles := map[string]bool{}
	for _, f := range reviewCtx.ChangedFiles {
		seenFiles[f.Path] = true
	}
	for _, want := range []string{"app.lua", "removed.lua", "notes.notts"} {
		if !seenFiles[want] {
			t.Fatalf("expected %q in changed_files, got %+v", want, reviewCtx.ChangedFiles)
		}
	}

	// 3. Select app.lua in real CodeDiff, focus modified window, add inline REVIEW: comment.
	nvimRemoteSend(t, nvimSock, `<Cmd>lua require("codediff").select_file("app.lua")<CR>`)
	deadline = time.Now().Add(10 * time.Second)
	for {
		modPath := nvimRemoteExpr(t, nvimSock, `luaeval('(function() local s = require("codediff").get_session(); return (s and s.modified and s.modified.path) or "" end)()')`)
		modWinValid := nvimRemoteExpr(t, nvimSock, `luaeval('(function() local s = require("codediff").get_session(); return (s ~= nil and s.modified ~= nil and s.modified.winid ~= nil and vim.api.nvim_win_is_valid(s.modified.winid)) and "yes" or "no" end)()')`)
		if strings.HasSuffix(modPath, "app.lua") && modWinValid == "yes" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out selecting app.lua (modPath=%q, winValid=%q)\nnvim stderr:\n%s", modPath, modWinValid, nvimStderr.String())
		}
		time.Sleep(100 * time.Millisecond)
	}

	nvimRemoteSend(t, nvimSock, `<Cmd>lua vim.api.nvim_set_current_win(require("codediff").get_session().modified.winid)<CR>`)
	nvimRemoteSend(t, nvimSock, `<Cmd>3ReviewComment Check via real CodeDiff<CR>`)

	deadline = time.Now().Add(5 * time.Second)
	for {
		b, _ := os.ReadFile(appLua)
		if strings.Contains(string(b), "-- REVIEW: Check via real CodeDiff") {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("REVIEW comment did not appear in app.lua; got:\n%s\nnvim stderr:\n%s", string(b), nvimStderr.String())
		}
		time.Sleep(50 * time.Millisecond)
	}

	// 4. await_review woken by :ReviewStart.
	awaitDone := make(chan mcpToolResult, 1)
	go func() {
		awaitDone <- client.callTool("await_review", map[string]any{"timeout_seconds": 10})
	}()
	time.Sleep(200 * time.Millisecond)
	nvimRemoteSend(t, nvimSock, `<Cmd>ReviewStart review real codediff<CR>`)

	var awaitRes mcpToolResult
	select {
	case awaitRes = <-awaitDone:
	case <-time.After(10 * time.Second):
		t.Fatalf("await_review did not wake up\nmcp stderr:\n%s\nnvim stderr:\n%s", mcpStderr.String(), nvimStderr.String())
	}
	if awaitRes.IsError || len(awaitRes.Content) == 0 {
		t.Fatalf("await_review error: %+v", awaitRes)
	}
	var triggerPayload struct {
		Status   string `json:"status"`
		Prompt   string `json:"prompt"`
		Comments []struct {
			File string `json:"file"`
		} `json:"comments"`
	}
	if err := json.Unmarshal([]byte(awaitRes.Content[0].Text), &triggerPayload); err != nil {
		t.Fatalf("decode await_review %q: %v", awaitRes.Content[0].Text, err)
	}
	if triggerPayload.Status != "triggered" || triggerPayload.Prompt != "review real codediff" {
		t.Fatalf("unexpected await_review payload: %+v", triggerPayload)
	}
	if len(triggerPayload.Comments) != 1 || triggerPayload.Comments[0].File != "app.lua" {
		t.Fatalf("unexpected triggered comments: %+v", triggerPayload.Comments)
	}

	// 5. reply_comment -> verify disk file + inline extmarks on live modified buffer.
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
	reviewIdx := strings.Index(diskText, "  -- REVIEW: Check via real CodeDiff")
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

	deadline = time.Now().Add(5 * time.Second)
	for {
		cnt := nvimRemoteExpr(t, nvimSock, `luaeval('(function() local s = require("codediff").get_session(); local ns = vim.api.nvim_get_namespaces()["review_mcp_inline"]; if not (s and s.modified and s.modified.bufnr and ns) then return 0 end; return #vim.api.nvim_buf_get_extmarks(s.modified.bufnr, ns, 0, -1, {}) end)()')`)
		if cnt != "0" && cnt != "" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("expected review_mcp_inline extmarks on live modified buffer, got %q", cnt)
		}
		time.Sleep(50 * time.Millisecond)
	}

	// 6. Select removed.lua, add virtual comment on original side, verify extmark on original buffer.
	nvimRemoteSend(t, nvimSock, `<Cmd>lua require("codediff").select_file("removed.lua")<CR>`)
	deadline = time.Now().Add(10 * time.Second)
	for {
		origPath := nvimRemoteExpr(t, nvimSock, `luaeval('(function() local s = require("codediff").get_session(); return (s and s.original and s.original.path) or "" end)()')`)
		if strings.HasSuffix(origPath, "removed.lua") {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out selecting removed.lua (origPath=%q)\nnvim stderr:\n%s", origPath, nvimStderr.String())
		}
		time.Sleep(100 * time.Millisecond)
	}

	addRemoved := client.callTool("add_comment", map[string]any{
		"file":   "removed.lua",
		"line":   1,
		"side":   "original",
		"body":   "Confirm removal is intended.",
		"model":  "claude-sonnet-4",
		"effort": "medium",
	})
	if addRemoved.IsError {
		t.Fatalf("add_comment on removed.lua failed: %+v", addRemoved)
	}
	var addRemovedPayload struct {
		OK   bool   `json:"ok"`
		Mode string `json:"mode"`
	}
	if err := json.Unmarshal([]byte(addRemoved.Content[0].Text), &addRemovedPayload); err != nil {
		t.Fatal(err)
	}
	if !addRemovedPayload.OK || addRemovedPayload.Mode != "virtual" {
		t.Fatalf("expected virtual mode for removed.lua, got %+v", addRemovedPayload)
	}

	deadline = time.Now().Add(5 * time.Second)
	for {
		cnt := nvimRemoteExpr(t, nvimSock, `luaeval('(function() local s = require("codediff").get_session(); local ns = vim.api.nvim_get_namespaces()["review_mcp_virtual"]; if not (s and s.original and s.original.bufnr and ns) then return 0 end; return #vim.api.nvim_buf_get_extmarks(s.original.bufnr, ns, 0, -1, {}) end)()')`)
		if cnt != "0" && cnt != "" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("expected review_mcp_virtual extmark on live original buffer for removed.lua, got %q", cnt)
		}
		time.Sleep(50 * time.Millisecond)
	}

	// 7. Add virtual comment on non-Treesitter file notes.notts (modified side).
	addNotes := client.callTool("add_comment", map[string]any{
		"file": "notes.notts",
		"line": 1,
		"side": "modified",
		"body": "No treesitter grammar fallback check.",
	})
	if addNotes.IsError {
		t.Fatalf("add_comment on notes.notts failed: %+v", addNotes)
	}
	var addNotesPayload struct {
		OK   bool   `json:"ok"`
		Mode string `json:"mode"`
	}
	if err := json.Unmarshal([]byte(addNotes.Content[0].Text), &addNotesPayload); err != nil {
		t.Fatal(err)
	}
	if !addNotesPayload.OK || addNotesPayload.Mode != "virtual" {
		t.Fatalf("expected virtual mode for notes.notts, got %+v", addNotesPayload)
	}

	// 8. list_comments returns all 3 threads (1 inline + 2 virtual).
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
	if len(listPayload.Comments) != 3 {
		t.Fatalf("expected 3 comments (1 inline + 2 virtual), got %+v", listPayload.Comments)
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

	// 9. resolve_comment strips REVIEW:/AGENT( lines from app.lua on disk.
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
		t.Fatalf("expected comments stripped from app.lua, got:\n%s", string(diskAfterResolve))
	}

	// 10. Open a non-HEAD diff and confirm validate_head_session() rejects it.
	nvimRemoteSend(t, nvimSock, `<Cmd>CodeDiff HEAD~1 HEAD<CR>`)
	deadline = time.Now().Add(10 * time.Second)
	var validMsg string
	for {
		validMsg = nvimRemoteExpr(t, nvimSock, `luaeval('(function() local ok, err = require("review_mcp.codediff").validate_head_session(); if ok then return "VALID" end; return tostring(err) end)()')`)
		if strings.Contains(validMsg, "only supports reviewing against HEAD") {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("expected non-HEAD session rejection, got %q\nnvim stderr:\n%s", validMsg, nvimStderr.String())
		}
		time.Sleep(100 * time.Millisecond)
	}

	// 11. Open a real inline-layout CodeDiff session, add a REVIEW: comment, close CodeDiff, and verify persistence on disk.
	nvimRemoteSend(t, nvimSock, `<Cmd>lua require("codediff").open({ git_root = "`+filepath.ToSlash(gitDir)+`", layout = "inline" })<CR>`)
	deadline = time.Now().Add(10 * time.Second)
	for {
		layout := nvimRemoteExpr(t, nvimSock, `luaeval('(function() local s = require("codediff").get_session(); return (s and s.layout) or "" end)()')`)
		if layout == "inline" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out opening inline CodeDiff layout (got %q)\nnvim stderr:\n%s", layout, nvimStderr.String())
		}
		time.Sleep(100 * time.Millisecond)
	}

	nvimRemoteSend(t, nvimSock, `<Cmd>lua require("codediff").select_file("app.lua")<CR>`)
	deadline = time.Now().Add(10 * time.Second)
	for {
		modPath := nvimRemoteExpr(t, nvimSock, `luaeval('(function() local s = require("codediff").get_session(); return (s and s.modified and s.modified.path) or "" end)()')`)
		modWinValid := nvimRemoteExpr(t, nvimSock, `luaeval('(function() local s = require("codediff").get_session(); return (s ~= nil and s.modified ~= nil and s.modified.winid ~= nil and vim.api.nvim_win_is_valid(s.modified.winid)) and "yes" or "no" end)()')`)
		if strings.HasSuffix(modPath, "app.lua") && modWinValid == "yes" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("timed out selecting app.lua in inline layout (modPath=%q, winValid=%q)\nnvim stderr:\n%s", modPath, modWinValid, nvimStderr.String())
		}
		time.Sleep(100 * time.Millisecond)
	}

	nvimRemoteSend(t, nvimSock, `<Cmd>lua vim.api.nvim_set_current_win(require("codediff").get_session().modified.winid)<CR>`)
	nvimRemoteSend(t, nvimSock, `<Cmd>3ReviewComment Inline layout persistence check<CR>`)
	deadline = time.Now().Add(5 * time.Second)
	for {
		b, _ := os.ReadFile(appLua)
		s := string(b)
		if strings.Contains(s, "-- REVIEW: Inline layout persistence") && strings.Contains(s, "check") {
			break
		}
		if time.Now().After(deadline) {
			t.Fatalf("inline layout REVIEW comment did not save to app.lua; got:\n%s\nnvim stderr:\n%s", s, nvimStderr.String())
		}
		time.Sleep(50 * time.Millisecond)
	}

	nvimRemoteSend(t, nvimSock, `<Cmd>lua require("codediff.ui.lifecycle").close()<CR>`)
	time.Sleep(150 * time.Millisecond)
	afterClose, err := os.ReadFile(appLua)
	if err != nil {
		t.Fatal(err)
	}
	afterCloseText := string(afterClose)
	if !strings.Contains(afterCloseText, "-- REVIEW: Inline layout persistence") || !strings.Contains(afterCloseText, "check") {
		t.Fatalf("expected inline layout REVIEW comment to remain on disk after closing CodeDiff, got:\n%s", afterCloseText)
	}
}
