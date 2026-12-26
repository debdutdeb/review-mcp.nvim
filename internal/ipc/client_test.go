package ipc

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func shortTempDir(t *testing.T) string {
	t.Helper()
	dir, err := os.MkdirTemp("", "rmcp-")
	if err != nil {
		t.Fatalf("MkdirTemp: %v", err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return dir
}

func initGitRepo(t *testing.T, dir string) {
	t.Helper()
	cmd := exec.Command("git", "init", dir)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("git init failed: %v: %s", err, out)
	}
}

func startUnixServer(t *testing.T, sockPath string, handler func(conn net.Conn, req rpcRequest)) net.Listener {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(sockPath), 0o700); err != nil {
		t.Fatalf("MkdirAll: %v", err)
	}
	ln, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatalf("Listen(%s): %v", sockPath, err)
	}
	t.Cleanup(func() {
		_ = ln.Close()
		_ = os.Remove(sockPath)
	})

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer func() { _ = c.Close() }()
				r := bufio.NewReaderSize(c, 64*1024)
				line, err := r.ReadBytes('\n')
				if err != nil {
					return
				}
				var req rpcRequest
				if err := json.Unmarshal(bytes.TrimSpace(line), &req); err != nil {
					return
				}
				handler(c, req)
			}(conn)
		}
	}()
	return ln
}

func writeRPCResponse(t *testing.T, conn net.Conn, resp rpcResponse) {
	t.Helper()
	b, err := json.Marshal(resp)
	if err != nil {
		t.Errorf("Marshal response: %v", err)
		return
	}
	b = append(b, '\n')
	_, _ = conn.Write(b)
}

func TestSocketPathDeterminismAndSymlinkCanonicalization(t *testing.T) {
	t.Setenv(envSocketOverride, "")
	runtimeDir := shortTempDir(t)
	repoDir := filepath.Join(shortTempDir(t), "repo")
	linkDir := filepath.Join(shortTempDir(t), "repo-link")
	t.Setenv("XDG_RUNTIME_DIR", runtimeDir)
	t.Setenv("TMPDIR", "/should-not-be-used")

	if err := os.MkdirAll(filepath.Join(repoDir, "sub", "dir"), 0o755); err != nil {
		t.Fatalf("MkdirAll: %v", err)
	}
	initGitRepo(t, repoDir)

	if err := os.Symlink(repoDir, linkDir); err != nil {
		t.Fatalf("Symlink: %v", err)
	}

	p1, err := SocketPath(repoDir)
	if err != nil {
		t.Fatalf("SocketPath(repoDir): %v", err)
	}
	p2, err := SocketPath(filepath.Join(repoDir, "sub", "dir"))
	if err != nil {
		t.Fatalf("SocketPath(subdir): %v", err)
	}
	p3, err := SocketPath(linkDir)
	if err != nil {
		t.Fatalf("SocketPath(linkDir): %v", err)
	}
	p4, err := SocketPathForRoot(repoDir + "/")
	if err != nil {
		t.Fatalf("SocketPathForRoot(trailing slash): %v", err)
	}

	if p1 != p2 || p1 != p3 || p1 != p4 {
		t.Fatalf("expected identical paths, got p1=%q p2=%q p3=%q p4=%q", p1, p2, p3, p4)
	}

	canon, err := filepath.EvalSymlinks(repoDir)
	if err != nil {
		t.Fatalf("EvalSymlinks: %v", err)
	}
	sum := sha256.Sum256([]byte(canon))
	want := filepath.Join(runtimeDir, "review-mcp", hex.EncodeToString(sum[:])[:16]+".sock")
	if p1 != want {
		t.Fatalf("got %q, want %q", p1, want)
	}
}

func TestSocketPathOverrideAndFallbacks(t *testing.T) {
	custom := "/custom/path/review.sock"
	t.Setenv(envSocketOverride, custom)

	got, err := SocketPath("/nonexistent/dir")
	if err != nil {
		t.Fatalf("SocketPath with override failed: %v", err)
	}
	if got != custom {
		t.Fatalf("got %q, want %q", got, custom)
	}

	t.Setenv(envSocketOverride, "")
	t.Setenv("XDG_RUNTIME_DIR", "")
	tmpDir := shortTempDir(t)
	t.Setenv("TMPDIR", tmpDir)

	repoDir := filepath.Join(shortTempDir(t), "repo")
	if err := os.MkdirAll(repoDir, 0o755); err != nil {
		t.Fatalf("MkdirAll: %v", err)
	}
	got, err = SocketPathForRoot(repoDir)
	if err != nil {
		t.Fatalf("SocketPathForRoot: %v", err)
	}
	if !strings.HasPrefix(got, filepath.Join(tmpDir, "review-mcp")+string(os.PathSeparator)) {
		t.Fatalf("expected TMPDIR prefix, got %q", got)
	}

	t.Setenv("TMPDIR", "")
	got, err = SocketPathForRoot(repoDir)
	if err != nil {
		t.Fatalf("SocketPathForRoot(/tmp fallback): %v", err)
	}
	if !strings.HasPrefix(got, "/tmp/review-mcp/") {
		t.Fatalf("expected /tmp/review-mcp/ prefix, got %q", got)
	}

	if _, err := SocketPath(shortTempDir(t)); err == nil {
		t.Fatalf("expected error for non-git directory")
	}
}

func TestCallSuccessRPCErrorAndLargeResponse(t *testing.T) {
	dir := shortTempDir(t)
	sock := filepath.Join(dir, "test.sock")
	largeText := strings.Repeat("a", 150*1024)

	startUnixServer(t, sock, func(conn net.Conn, req rpcRequest) {
		switch req.Method {
		case "ping":
			writeRPCResponse(t, conn, rpcResponse{
				ID:     req.ID,
				Result: json.RawMessage(`{"ok":true,"git_root":"/repo","pid":42}`),
			})
		case "fail":
			writeRPCResponse(t, conn, rpcResponse{
				ID:    req.ID,
				Error: &RPCError{Code: -32000, Message: "boom"},
			})
		case "large":
			res, _ := json.Marshal(map[string]string{"payload": largeText})
			writeRPCResponse(t, conn, rpcResponse{ID: req.ID, Result: res})
		}
	})

	client := NewClient(sock, "")

	var pingResp struct {
		OK      bool   `json:"ok"`
		GitRoot string `json:"git_root"`
		PID     int    `json:"pid"`
	}
	if err := client.Call(context.Background(), "ping", nil, &pingResp); err != nil {
		t.Fatalf("ping failed: %v", err)
	}
	if !pingResp.OK || pingResp.GitRoot != "/repo" || pingResp.PID != 42 {
		t.Fatalf("unexpected ping response: %+v", pingResp)
	}

	err := client.Call(context.Background(), "fail", map[string]any{}, nil)
	var rpcErr *RPCError
	if !errors.As(err, &rpcErr) {
		t.Fatalf("expected RPCError, got %T (%v)", err, err)
	}
	if rpcErr.Code != -32000 || rpcErr.Message != "boom" {
		t.Fatalf("unexpected RPCError: %+v", rpcErr)
	}

	var largeResp struct {
		Payload string `json:"payload"`
	}
	if err := client.Call(context.Background(), "large", map[string]any{}, &largeResp); err != nil {
		t.Fatalf("large call failed: %v", err)
	}
	if len(largeResp.Payload) != len(largeText) || largeResp.Payload != largeText {
		t.Fatalf("large payload mismatch: got len %d, want %d", len(largeResp.Payload), len(largeText))
	}
}

func TestCallContextCancellation(t *testing.T) {
	dir := shortTempDir(t)
	sock := filepath.Join(dir, "cancel.sock")
	connected := make(chan struct{}, 1)

	startUnixServer(t, sock, func(conn net.Conn, req rpcRequest) {
		connected <- struct{}{}
		time.Sleep(5 * time.Second)
	})

	client := NewClient(sock, "")
	ctx, cancel := context.WithCancel(context.Background())
	errCh := make(chan error, 1)
	go func() {
		errCh <- client.Call(ctx, "await_review", map[string]any{}, nil)
	}()

	select {
	case <-connected:
	case <-time.After(2 * time.Second):
		t.Fatal("server never received connection")
	}

	start := time.Now()
	cancel()
	select {
	case err := <-errCh:
		if !errors.Is(err, context.Canceled) {
			t.Fatalf("expected context.Canceled, got %v", err)
		}
		if elapsed := time.Since(start); elapsed > 2*time.Second {
			t.Fatalf("cancellation took too long: %v", elapsed)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("Call did not unblock on context cancellation")
	}
}

func TestAwaitReviewDelayedSocketAndTrigger(t *testing.T) {
	dir := shortTempDir(t)
	sock := filepath.Join(dir, "delayed.sock")

	go func() {
		time.Sleep(450 * time.Millisecond)
		startUnixServer(t, sock, func(conn net.Conn, req rpcRequest) {
			if req.Method != "await_review" {
				return
			}
			writeRPCResponse(t, conn, rpcResponse{
				ID:     req.ID,
				Result: json.RawMessage(`{"status":"triggered","prompt":"fix bug"}`),
			})
		})
	}()

	client := NewClient(sock, "")
	raw, err := client.AwaitReview(context.Background(), 5)
	if err != nil {
		t.Fatalf("AwaitReview failed: %v", err)
	}
	var got struct {
		Status string `json:"status"`
		Prompt string `json:"prompt"`
	}
	if err := json.Unmarshal(raw, &got); err != nil {
		t.Fatalf("Unmarshal: %v", err)
	}
	if got.Status != "triggered" || got.Prompt != "fix bug" {
		t.Fatalf("unexpected result: %+v", got)
	}
}

func TestAwaitReviewReconnectsAfterDisconnect(t *testing.T) {
	dir := shortTempDir(t)
	sock := filepath.Join(dir, "reconnect.sock")
	var attempts atomic.Int32

	startUnixServer(t, sock, func(conn net.Conn, req rpcRequest) {
		n := attempts.Add(1)
		if n == 1 {
			_ = conn.Close()
			return
		}
		writeRPCResponse(t, conn, rpcResponse{
			ID:     req.ID,
			Result: json.RawMessage(`{"status":"triggered","prompt":"after restart"}`),
		})
	})

	client := NewClient(sock, "")
	raw, err := client.AwaitReview(context.Background(), 5)
	if err != nil {
		t.Fatalf("AwaitReview failed: %v", err)
	}
	if attempts.Load() < 2 {
		t.Fatalf("expected reconnect attempt, got %d", attempts.Load())
	}
	if !strings.Contains(string(raw), `"after restart"`) {
		t.Fatalf("unexpected result: %s", raw)
	}
}

func TestAwaitReviewTimeoutBeforeSocketAppears(t *testing.T) {
	dir := shortTempDir(t)
	sock := filepath.Join(dir, "missing.sock")

	client := NewClient(sock, "")
	start := time.Now()
	raw, err := client.AwaitReview(context.Background(), 1)
	if err != nil {
		t.Fatalf("expected nil error on timeout, got %v", err)
	}
	if string(raw) != `{"status":"timeout"}` {
		t.Fatalf("got %s, want {\"status\":\"timeout\"}", raw)
	}
	if elapsed := time.Since(start); elapsed < 900*time.Millisecond || elapsed > 3*time.Second {
		t.Fatalf("unexpected timeout duration: %v", elapsed)
	}
}

func TestAwaitReviewTimeoutAfterConnect(t *testing.T) {
	dir := shortTempDir(t)
	sock := filepath.Join(dir, "slow.sock")
	connected := make(chan struct{}, 1)

	startUnixServer(t, sock, func(conn net.Conn, req rpcRequest) {
		connected <- struct{}{}
		time.Sleep(5 * time.Second)
	})

	client := NewClient(sock, "")
	raw, err := client.AwaitReview(context.Background(), 1)
	if err != nil {
		t.Fatalf("expected nil error on timeout, got %v", err)
	}
	select {
	case <-connected:
	default:
		t.Fatal("expected client to connect before timing out")
	}
	if string(raw) != `{"status":"timeout"}` {
		t.Fatalf("got %s, want {\"status\":\"timeout\"}", raw)
	}
}

func TestAwaitReviewContextCancellation(t *testing.T) {
	dir := shortTempDir(t)
	sock := filepath.Join(dir, "await-cancel.sock")
	client := NewClient(sock, "")

	ctx, cancel := context.WithCancel(context.Background())
	go func() {
		time.Sleep(250 * time.Millisecond)
		cancel()
	}()

	_, err := client.AwaitReview(ctx, 0)
	if !errors.Is(err, context.Canceled) {
		t.Fatalf("expected context.Canceled, got %v", err)
	}
}
