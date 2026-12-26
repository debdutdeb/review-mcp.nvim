package mcp

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"io"
	"strings"
	"sync"
	"testing"
	"time"
)

type mockBackend struct {
	awaitFn func(ctx context.Context, timeoutSeconds int) (json.RawMessage, error)
	callFn  func(ctx context.Context, method string, params any, out any) error

	mu    sync.Mutex
	calls []recordedCall
}

type recordedCall struct {
	method string
	params json.RawMessage
}

func (m *mockBackend) AwaitReview(ctx context.Context, timeoutSeconds int) (json.RawMessage, error) {
	b, _ := json.Marshal(map[string]int{"timeout_seconds": timeoutSeconds})
	m.mu.Lock()
	m.calls = append(m.calls, recordedCall{method: "await_review", params: b})
	m.mu.Unlock()
	if m.awaitFn != nil {
		return m.awaitFn(ctx, timeoutSeconds)
	}
	return json.RawMessage(`{"status":"triggered","prompt":"review please"}`), nil
}

func (m *mockBackend) Call(ctx context.Context, method string, params any, out any) error {
	b, _ := json.Marshal(params)
	m.mu.Lock()
	m.calls = append(m.calls, recordedCall{method: method, params: b})
	m.mu.Unlock()
	if m.callFn != nil {
		return m.callFn(ctx, method, params, out)
	}
	if out != nil {
		return json.Unmarshal([]byte(`{"ok":true}`), out)
	}
	return nil
}

type testHarness struct {
	t      *testing.T
	inW    *io.PipeWriter
	outR   *bufio.Reader
	done   chan error
	cancel context.CancelFunc
}

func newTestHarness(t *testing.T, backend Backend) *testHarness {
	t.Helper()
	inR, inW := io.Pipe()
	outR, outW := io.Pipe()
	ctx, cancel := context.WithCancel(context.Background())
	srv := NewServer(inR, outW, backend, "0.1.0")

	done := make(chan error, 1)
	go func() {
		err := srv.Run(ctx)
		_ = outW.Close()
		done <- err
	}()

	h := &testHarness{
		t:      t,
		inW:    inW,
		outR:   bufio.NewReaderSize(outR, 64*1024),
		done:   done,
		cancel: cancel,
	}
	t.Cleanup(func() {
		_ = inW.Close()
		cancel()
		select {
		case <-done:
		case <-time.After(2 * time.Second):
			t.Errorf("server did not shut down cleanly")
		}
	})
	return h
}

func (h *testHarness) send(line string) {
	h.t.Helper()
	if _, err := io.WriteString(h.inW, line+"\n"); err != nil {
		h.t.Fatalf("write request failed: %v", err)
	}
}

func (h *testHarness) readMsg() map[string]any {
	h.t.Helper()
	type result struct {
		line []byte
		err  error
	}
	ch := make(chan result, 1)
	go func() {
		line, err := h.outR.ReadBytes('\n')
		ch <- result{line: line, err: err}
	}()
	select {
	case res := <-ch:
		if res.err != nil {
			h.t.Fatalf("read response failed: %v", res.err)
		}
		var obj map[string]any
		if err := json.Unmarshal(res.line, &obj); err != nil {
			h.t.Fatalf("invalid JSON response %q: %v", res.line, err)
		}
		return obj
	case <-time.After(2 * time.Second):
		h.t.Fatal("timed out waiting for response")
		return nil
	}
}

func (h *testHarness) expectNoMsg(wait time.Duration) {
	h.t.Helper()
	ch := make(chan []byte, 1)
	go func() {
		line, err := h.outR.ReadBytes('\n')
		if err == nil {
			ch <- line
		}
	}()
	select {
	case line := <-ch:
		h.t.Fatalf("expected no message, got %q", line)
	case <-time.After(wait):
	}
}

func TestInitializePingToolsListAndNotifications(t *testing.T) {
	h := newTestHarness(t, &mockBackend{})

	// Initialize with supported protocol version.
	h.send(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}`)
	resp := h.readMsg()
	result := resp["result"].(map[string]any)
	if result["protocolVersion"] != "2025-03-26" {
		t.Fatalf("unexpected protocolVersion: %v", result["protocolVersion"])
	}
	info := result["serverInfo"].(map[string]any)
	if info["name"] != "review-mcp" || info["version"] != "0.1.0" {
		t.Fatalf("unexpected serverInfo: %+v", info)
	}
	caps := result["capabilities"].(map[string]any)
	if _, ok := caps["tools"]; !ok {
		t.Fatalf("expected tools capability, got %+v", caps)
	}
	if _, ok := caps["prompts"]; !ok {
		t.Fatalf("expected prompts capability, got %+v", caps)
	}

	// Unsupported protocol version falls back to 2024-11-05.
	h.send(`{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}`)
	resp = h.readMsg()
	if resp["result"].(map[string]any)["protocolVersion"] != "2024-11-05" {
		t.Fatalf("expected fallback protocolVersion, got %v", resp["result"])
	}

	// notifications/initialized produces no response; ping immediately replies next.
	h.send(`{"jsonrpc":"2.0","method":"notifications/initialized"}`)
	h.send(`{"jsonrpc":"2.0","id":3,"method":"ping"}`)
	resp = h.readMsg()
	if resp["id"] != float64(3) {
		t.Fatalf("expected id 3 (no response for notification), got %+v", resp)
	}

	// tools/list returns all 6 tools with conventions documented.
	h.send(`{"jsonrpc":"2.0","id":4,"method":"tools/list"}`)
	resp = h.readMsg()
	tools := resp["result"].(map[string]any)["tools"].([]any)
	wantTools := map[string]bool{
		"await_review":       false,
		"get_review_context": false,
		"list_comments":      false,
		"reply_comment":      false,
		"add_comment":        false,
		"resolve_comment":    false,
	}
	for _, rawTool := range tools {
		tool := rawTool.(map[string]any)
		name := tool["name"].(string)
		if _, ok := wantTools[name]; !ok {
			t.Fatalf("unexpected tool %q", name)
		}
		wantTools[name] = true
		desc := tool["description"].(string)
		if name == "reply_comment" || name == "add_comment" {
			if !strings.Contains(desc, "REVIEW:") || !strings.Contains(desc, "AGENT(model=...,effort=...):") {
				t.Fatalf("tool %s description missing convention guidance: %q", name, desc)
			}
		}
	}
	for name, seen := range wantTools {
		if !seen {
			t.Fatalf("missing tool %q", name)
		}
	}

	// Unknown method returns -32601.
	h.send(`{"jsonrpc":"2.0","id":5,"method":"nope/method"}`)
	resp = h.readMsg()
	errObj := resp["error"].(map[string]any)
	if errObj["code"] != float64(-32601) {
		t.Fatalf("expected -32601, got %+v", errObj)
	}

	// Malformed JSON returns -32700 with id null.
	h.send(`{not valid json`)
	resp = h.readMsg()
	if resp["id"] != nil {
		t.Fatalf("expected null id on parse error, got %v", resp["id"])
	}
	if resp["error"].(map[string]any)["code"] != float64(-32700) {
		t.Fatalf("expected -32700, got %+v", resp["error"])
	}
}

func TestAllToolCallsAndBackendError(t *testing.T) {
	backend := &mockBackend{
		awaitFn: func(ctx context.Context, timeoutSeconds int) (json.RawMessage, error) {
			if timeoutSeconds != 12 {
				t.Errorf("expected timeout 12, got %d", timeoutSeconds)
			}
			return json.RawMessage(`{"status":"triggered","prompt":"check nil"}`), nil
		},
		callFn: func(ctx context.Context, method string, params any, out any) error {
			switch method {
			case "get_review_context":
				return json.Unmarshal([]byte(`{"git_root":"/repo","head_sha":"abc","has_codediff":true,"changed_files":[]}`), out)
			case "list_comments":
				return json.Unmarshal([]byte(`{"git_root":"/repo","head_sha":"abc","comments":[]}`), out)
			case "reply_comment":
				return json.Unmarshal([]byte(`{"ok":true,"mode":"inline","file":"a.go","start_line":10,"end_line":12}`), out)
			case "add_comment":
				return errors.New("socket unavailable")
			case "resolve_comment":
				return json.Unmarshal([]byte(`{"ok":true,"mode":"virtual","file":"a.go"}`), out)
			default:
				return errors.New("unexpected method")
			}
		},
	}
	h := newTestHarness(t, backend)

	cases := []struct {
		id      int
		req     string
		wantErr bool
		substr  string
	}{
		{
			id:     1,
			req:    `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"await_review","arguments":{"timeout_seconds":12}}}`,
			substr: `"check nil"`,
		},
		{
			id:     2,
			req:    `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_review_context","arguments":{}}}`,
			substr: `"has_codediff":true`,
		},
		{
			id:     3,
			req:    `{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_comments","arguments":{"file":"a.go"}}}`,
			substr: `"comments":[]`,
		},
		{
			id:     4,
			req:    `{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"reply_comment","arguments":{"file":"a.go","line":10,"body":"fixed","model":"m","effort":"high","side":"right"}}}`,
			substr: `"mode":"inline"`,
		},
		{
			id:      5,
			req:     `{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"add_comment","arguments":{"file":"a.go","line":10,"body":"note"}}}`,
			wantErr: true,
			substr:  "socket unavailable",
		},
		{
			id:     6,
			req:    `{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"resolve_comment","arguments":{"file":"a.go","line":10}}}`,
			substr: `"mode":"virtual"`,
		},
	}

	for _, tc := range cases {
		h.send(tc.req)
		resp := h.readMsg()
		result := resp["result"].(map[string]any)
		if result["isError"] != tc.wantErr {
			t.Fatalf("case %d: isError=%v, want %v (resp=%+v)", tc.id, result["isError"], tc.wantErr, resp)
		}
		text := result["content"].([]any)[0].(map[string]any)["text"].(string)
		if !strings.Contains(text, tc.substr) {
			t.Fatalf("case %d: text=%q missing %q", tc.id, text, tc.substr)
		}
	}

	// Verify reply_comment forwarded model/effort/side.
	backend.mu.Lock()
	defer backend.mu.Unlock()
	for _, call := range backend.calls {
		if call.method == "reply_comment" {
			s := string(call.params)
			if !strings.Contains(s, `"model":"m"`) || !strings.Contains(s, `"effort":"high"`) || !strings.Contains(s, `"side":"right"`) {
				t.Fatalf("reply_comment params missing optional fields: %s", s)
			}
		}
	}
}

func TestConcurrencyAndCancellation(t *testing.T) {
	entered := make(chan struct{}, 1)
	cancelled := make(chan struct{}, 1)

	backend := &mockBackend{
		awaitFn: func(ctx context.Context, timeoutSeconds int) (json.RawMessage, error) {
			entered <- struct{}{}
			<-ctx.Done()
			cancelled <- struct{}{}
			return nil, ctx.Err()
		},
		callFn: func(ctx context.Context, method string, params any, out any) error {
			return json.Unmarshal([]byte(`{"comments":[]}`), out)
		},
	}
	h := newTestHarness(t, backend)

	// Start blocking await_review with id 100.
	h.send(`{"jsonrpc":"2.0","id":100,"method":"tools/call","params":{"name":"await_review","arguments":{}}}`)
	select {
	case <-entered:
	case <-time.After(2 * time.Second):
		t.Fatal("await_review did not start")
	}

	// While await_review is blocked, ping and list_comments both succeed.
	h.send(`{"jsonrpc":"2.0","id":101,"method":"ping"}`)
	h.send(`{"jsonrpc":"2.0","id":102,"method":"tools/call","params":{"name":"list_comments","arguments":{}}}`)

	seen := map[float64]bool{}
	for len(seen) < 2 {
		resp := h.readMsg()
		id := resp["id"].(float64)
		if id == 100 {
			t.Fatalf("unexpected early response for blocked await_review: %+v", resp)
		}
		seen[id] = true
	}
	if !seen[101] || !seen[102] {
		t.Fatalf("expected responses for 101 and 102, got %+v", seen)
	}

	// Cancel await_review; backend ctx cancels and no response is emitted for id 100.
	h.send(`{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":100}}`)
	select {
	case <-cancelled:
	case <-time.After(2 * time.Second):
		t.Fatal("await_review context was not cancelled")
	}
	h.expectNoMsg(150 * time.Millisecond)
}

func TestLargeInputLineOver64KB(t *testing.T) {
	var gotBodyLen int
	backend := &mockBackend{
		callFn: func(ctx context.Context, method string, params any, out any) error {
			args := params.(commentArgs)
			gotBodyLen = len(args.Body)
			return json.Unmarshal([]byte(`{"ok":true}`), out)
		},
	}
	h := newTestHarness(t, backend)

	bigBody := strings.Repeat("x", 120*1024)
	req, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      7,
		"method":  "tools/call",
		"params": map[string]any{
			"name": "add_comment",
			"arguments": map[string]any{
				"file": "big.go",
				"line": 1,
				"body": bigBody,
			},
		},
	})
	h.send(string(req))
	resp := h.readMsg()
	if resp["result"].(map[string]any)["isError"] != false {
		t.Fatalf("expected success for large line, got %+v", resp)
	}
	if gotBodyLen != len(bigBody) {
		t.Fatalf("got body len %d, want %d", gotBodyLen, len(bigBody))
	}
}

func TestPromptsListAndGet(t *testing.T) {
	h := newTestHarness(t, &mockBackend{})

	// prompts/list returns start and review with argument metadata.
	h.send(`{"jsonrpc":"2.0","id":10,"method":"prompts/list"}`)
	listResp := h.readMsg()
	prompts := listResp["result"].(map[string]any)["prompts"].([]any)
	if len(prompts) != 2 {
		t.Fatalf("expected 2 prompts, got %d: %+v", len(prompts), prompts)
	}

	p0 := prompts[0].(map[string]any)
	if p0["name"] != "start" {
		t.Fatalf("expected first prompt 'start', got %v", p0["name"])
	}
	p0Args := p0["arguments"].([]any)
	if len(p0Args) != 4 {
		t.Fatalf("expected 4 args on start prompt, got %d", len(p0Args))
	}

	p1 := prompts[1].(map[string]any)
	if p1["name"] != "review" {
		t.Fatalf("expected second prompt 'review', got %v", p1["name"])
	}
	p1Args := p1["arguments"].([]any)
	if len(p1Args) != 3 {
		t.Fatalf("expected 3 args on review prompt, got %d", len(p1Args))
	}

	// prompts/get start with defaults (loops back to await_review).
	h.send(`{"jsonrpc":"2.0","id":11,"method":"prompts/get","params":{"name":"start"}}`)
	startDef := h.readMsg()["result"].(map[string]any)
	msg0 := startDef["messages"].([]any)[0].(map[string]any)
	text0 := msg0["content"].(map[string]any)["text"].(string)
	if msg0["role"] != "user" || !strings.Contains(text0, `"timeout_seconds": 120`) || !strings.Contains(text0, "call `await_review` again") {
		t.Fatalf("unexpected default start prompt text: %q", text0)
	}

	// prompts/get start with custom args and once=true.
	h.send(`{"jsonrpc":"2.0","id":12,"method":"prompts/get","params":{"name":"start","arguments":{"timeout_seconds":"45","model":"claude-sonnet-4","effort":"high","once":"true"}}}`)
	startCustom := h.readMsg()["result"].(map[string]any)
	text1 := startCustom["messages"].([]any)[0].(map[string]any)["content"].(map[string]any)["text"].(string)
	if !strings.Contains(text1, `"timeout_seconds": 45`) ||
		!strings.Contains(text1, `AGENT(model=claude-sonnet-4,effort=high):`) ||
		!strings.Contains(text1, "and stop.") ||
		strings.Contains(text1, "call `await_review` again to wait") {
		t.Fatalf("unexpected custom start prompt text: %q", text1)
	}

	// prompts/get review with instruction, model, effort.
	h.send(`{"jsonrpc":"2.0","id":13,"method":"prompts/get","params":{"name":"review","arguments":{"instruction":"reply inline only","model":"gemini-2.5-pro","effort":"medium"}}}`)
	revResp := h.readMsg()["result"].(map[string]any)
	revText := revResp["messages"].([]any)[0].(map[string]any)["content"].(map[string]any)["text"].(string)
	if !strings.Contains(revText, "reply inline only") || !strings.Contains(revText, `AGENT(model=gemini-2.5-pro,effort=medium):`) {
		t.Fatalf("unexpected review prompt text: %q", revText)
	}

	// Unknown prompt returns -32602.
	h.send(`{"jsonrpc":"2.0","id":14,"method":"prompts/get","params":{"name":"nonexistent"}}`)
	errResp := h.readMsg()["error"].(map[string]any)
	if int(errResp["code"].(float64)) != -32602 {
		t.Fatalf("expected -32602 for unknown prompt, got %+v", errResp)
	}
}
