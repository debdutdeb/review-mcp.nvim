package ipc

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	envSocketOverride = "REVIEW_MCP_SOCKET"
	defaultRetryDelay = 200 * time.Millisecond
	readBufferSize    = 64 * 1024
)

var timeoutResponseJSON = json.RawMessage(`{"status":"timeout"}`)

// RPCError represents an application-level error returned by the Neovim IPC server.
type RPCError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

// Error implements the error interface.
func (e *RPCError) Error() string {
	if e == nil {
		return ""
	}
	return fmt.Sprintf("rpc error %d: %s", e.Code, e.Message)
}

type rpcRequest struct {
	ID     int64  `json:"id"`
	Method string `json:"method"`
	Params any    `json:"params"`
}

type rpcResponse struct {
	ID     int64           `json:"id"`
	Result json.RawMessage `json:"result"`
	Error  *RPCError       `json:"error"`
}

type awaitReviewParams struct {
	TimeoutSeconds int `json:"timeout_seconds"`
}

// SocketPath returns the Unix socket path for the git repository containing repoDir.
// If REVIEW_MCP_SOCKET is set and non-empty, its value is returned verbatim.
func SocketPath(repoDir string) (string, error) {
	if override := os.Getenv(envSocketOverride); override != "" {
		return override, nil
	}

	if repoDir == "" {
		repoDir = "."
	}

	cmd := exec.Command("git", "-C", repoDir, "rev-parse", "--show-toplevel")
	var stdout, stderr bytes.Buffer
	cmd.Stdout = &stdout
	cmd.Stderr = &stderr
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = err.Error()
		}
		return "", fmt.Errorf("resolve git root for %q: %s", repoDir, msg)
	}

	gitRoot := strings.TrimSpace(stdout.String())
	if gitRoot == "" {
		return "", fmt.Errorf("resolve git root for %q: empty output from git rev-parse", repoDir)
	}

	return SocketPathForRoot(gitRoot)
}

// SocketPathForRoot computes the deterministic Unix socket path for a known git root directory.
func SocketPathForRoot(gitRoot string) (string, error) {
	if gitRoot == "" {
		return "", errors.New("git root must not be empty")
	}

	base := os.Getenv("XDG_RUNTIME_DIR")
	if base == "" {
		base = os.Getenv("TMPDIR")
	}
	if base == "" {
		base = "/tmp"
	}

	abs, absErr := filepath.Abs(gitRoot)
	target := gitRoot
	if absErr == nil {
		target = abs
	}

	canonical, err := filepath.EvalSymlinks(target)
	if err != nil {
		if absErr != nil {
			return "", fmt.Errorf("canonicalize git root %q: %w", gitRoot, absErr)
		}
		canonical = abs
	}

	canonical = filepath.Clean(canonical)
	if len(canonical) > 1 {
		canonical = strings.TrimRight(canonical, "/")
		if canonical == "" {
			canonical = "/"
		}
	}

	sum := sha256.Sum256([]byte(canonical))
	hash := hex.EncodeToString(sum[:])[:16]
	return filepath.Join(base, "review-mcp", hash+".sock"), nil
}

// Client communicates with the Neovim review-mcp Unix domain socket server using NDJSON.
type Client struct {
	socketPath string
	repoDir    string
	retryDelay time.Duration
	nextID     atomic.Int64
}

// NewClient creates a new IPC client. If socketPath is empty, the socket path is resolved
// from REVIEW_MCP_SOCKET or the git root of repoDir.
func NewClient(socketPath string, repoDir string) *Client {
	return &Client{
		socketPath: socketPath,
		repoDir:    repoDir,
		retryDelay: defaultRetryDelay,
	}
}

func (c *Client) resolveSocketPath() (string, error) {
	if c.socketPath != "" {
		return c.socketPath, nil
	}
	return SocketPath(c.repoDir)
}

// Call dials the Unix socket, sends a single NDJSON request, and decodes the response result into out.
func (c *Client) Call(ctx context.Context, method string, params any, out any) error {
	if err := ctx.Err(); err != nil {
		return err
	}

	sockPath, err := c.resolveSocketPath()
	if err != nil {
		return err
	}

	return c.callAt(ctx, sockPath, method, params, out)
}

func (c *Client) callAt(ctx context.Context, sockPath string, method string, params any, out any) error {
	if err := ctx.Err(); err != nil {
		return err
	}

	var dialer net.Dialer
	conn, err := dialer.DialContext(ctx, "unix", sockPath)
	if err != nil {
		return fmt.Errorf("connect to review-mcp socket %q: %w", sockPath, err)
	}

	// Ensure blocking reads/writes unblock immediately when ctx is cancelled.
	stopWatch := make(chan struct{})
	doneWatch := make(chan struct{})
	go func() {
		defer close(doneWatch)
		select {
		case <-ctx.Done():
			_ = conn.Close()
		case <-stopWatch:
		}
	}()
	defer func() {
		close(stopWatch)
		<-doneWatch
		_ = conn.Close()
	}()

	if deadline, ok := ctx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	}

	if params == nil {
		params = struct{}{}
	}

	id := c.nextID.Add(1)
	payload, err := json.Marshal(rpcRequest{
		ID:     id,
		Method: method,
		Params: params,
	})
	if err != nil {
		return fmt.Errorf("marshal %s request: %w", method, err)
	}
	payload = append(payload, '\n')

	if _, err := writeAll(conn, payload); err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil {
			return ctxErr
		}
		return fmt.Errorf("write %s request: %w", method, err)
	}

	reader := bufio.NewReaderSize(conn, readBufferSize)
	line, err := reader.ReadBytes('\n')
	if err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil {
			return ctxErr
		}
		if !(errors.Is(err, io.EOF) && len(bytes.TrimSpace(line)) > 0) {
			return fmt.Errorf("read %s response: %w", method, err)
		}
	}

	trimmed := bytes.TrimSpace(line)
	if len(trimmed) == 0 {
		return fmt.Errorf("read %s response: empty response", method)
	}

	var resp rpcResponse
	if err := json.Unmarshal(trimmed, &resp); err != nil {
		return fmt.Errorf("decode %s response: %w", method, err)
	}

	if resp.ID != id {
		return fmt.Errorf("mismatched response id for %s: got %d, want %d", method, resp.ID, id)
	}

	if resp.Error != nil {
		return resp.Error
	}

	if out != nil && len(resp.Result) > 0 {
		if err := json.Unmarshal(resp.Result, out); err != nil {
			return fmt.Errorf("decode %s result: %w", method, err)
		}
	}

	return nil
}

// AwaitReview waits for the Neovim server to trigger a review or until timeoutSeconds elapses.
// If timeoutSeconds <= 0, it waits until triggered or ctx is cancelled.
// If the socket is not yet available or Neovim restarts mid-wait, it retries every 200ms.
func (c *Client) AwaitReview(ctx context.Context, timeoutSeconds int) (json.RawMessage, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	sockPath, err := c.resolveSocketPath()
	if err != nil {
		return nil, err
	}

	waitCtx := ctx
	var (
		hasDeadline bool
		deadline    time.Time
		cancel      context.CancelFunc
	)
	if timeoutSeconds > 0 {
		hasDeadline = true
		deadline = time.Now().Add(time.Duration(timeoutSeconds) * time.Second)
		waitCtx, cancel = context.WithDeadline(ctx, deadline)
		defer cancel()
	}

	delay := c.retryDelay
	if delay <= 0 {
		delay = defaultRetryDelay
	}

	for {
		if err := ctx.Err(); err != nil {
			return nil, err
		}

		reqTimeout := 0
		if hasDeadline {
			remaining := time.Until(deadline)
			if remaining <= 0 {
				return append(json.RawMessage(nil), timeoutResponseJSON...), nil
			}
			reqTimeout = int(math.Ceil(remaining.Seconds()))
			if reqTimeout < 1 {
				reqTimeout = 1
			}
		}

		var raw json.RawMessage
		err := c.callAt(waitCtx, sockPath, "await_review", awaitReviewParams{
			TimeoutSeconds: reqTimeout,
		}, &raw)
		if err == nil {
			if len(bytes.TrimSpace(raw)) == 0 {
				return json.RawMessage(`{}`), nil
			}
			return raw, nil
		}

		if ctxErr := ctx.Err(); ctxErr != nil {
			return nil, ctxErr
		}
		if hasDeadline && errors.Is(waitCtx.Err(), context.DeadlineExceeded) {
			return append(json.RawMessage(nil), timeoutResponseJSON...), nil
		}

		var rpcErr *RPCError
		if errors.As(err, &rpcErr) {
			return nil, err
		}

		if !isRetryableConnectionError(err) {
			return nil, err
		}

		timer := time.NewTimer(delay)
		select {
		case <-waitCtx.Done():
			timer.Stop()
			if ctxErr := ctx.Err(); ctxErr != nil {
				return nil, ctxErr
			}
			return append(json.RawMessage(nil), timeoutResponseJSON...), nil
		case <-timer.C:
		}
	}
}

func writeAll(w io.Writer, data []byte) (int, error) {
	total := 0
	for total < len(data) {
		n, err := w.Write(data[total:])
		total += n
		if err != nil {
			return total, err
		}
	}
	return total, nil
}

func isRetryableConnectionError(err error) bool {
	return errors.Is(err, syscall.ENOENT) ||
		errors.Is(err, syscall.ECONNREFUSED) ||
		errors.Is(err, syscall.ECONNRESET) ||
		errors.Is(err, syscall.ECONNABORTED) ||
		errors.Is(err, syscall.EPIPE) ||
		errors.Is(err, io.EOF) ||
		errors.Is(err, io.ErrUnexpectedEOF) ||
		errors.Is(err, net.ErrClosed)
}
