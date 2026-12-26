package mcp

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"slices"
	"sync"
	"sync/atomic"
)

const (
	defaultProtocolVersion = "2024-11-05"
	serverName             = "review-mcp"
	readBufferSize         = 64 * 1024

	codeParseError     = -32700
	codeInvalidRequest = -32600
	codeMethodNotFound = -32601
	codeInvalidParams  = -32602
)

var supportedProtocolVersions = []string{
	"2024-11-05",
	"2025-03-26",
	"2025-06-18",
}

// Backend executes review-mcp tool calls against the Neovim IPC server.
type Backend interface {
	AwaitReview(ctx context.Context, timeoutSeconds int) (json.RawMessage, error)
	Call(ctx context.Context, method string, params any, out any) error
}

type incomingMessage struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params"`
}

type rpcErrorPayload struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type outgoingMessage struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Result  any             `json:"result,omitempty"`
	Error   *rpcErrorPayload `json:"error,omitempty"`
}

type toolDefinition struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	InputSchema any    `json:"inputSchema"`
}

type toolContent struct {
	Type string `json:"type"`
	Text string `json:"text"`
}

type toolCallResult struct {
	Content []toolContent `json:"content"`
	IsError bool          `json:"isError"`
}

type callToolParams struct {
	Name      string          `json:"name"`
	Arguments json.RawMessage `json:"arguments"`
}

type awaitReviewArgs struct {
	TimeoutSeconds int `json:"timeout_seconds,omitempty"`
}

type listCommentsArgs struct {
	File string `json:"file,omitempty"`
}

type commentArgs struct {
	File   string `json:"file"`
	Line   int    `json:"line"`
	Body   string `json:"body"`
	Model  string `json:"model,omitempty"`
	Effort string `json:"effort,omitempty"`
	Side   string `json:"side,omitempty"`
}

type resolveCommentArgs struct {
	File string `json:"file"`
	Line int    `json:"line"`
	Side string `json:"side,omitempty"`
}

type inFlightRequest struct {
	cancel    context.CancelFunc
	cancelled atomic.Bool
}

// Server implements a stdio JSON-RPC 2.0 MCP server backed by a Backend.
type Server struct {
	in      io.Reader
	out     io.Writer
	backend Backend
	version string

	writeMu    sync.Mutex
	inflightMu sync.Mutex
	inflight   map[string]*inFlightRequest
}

// NewServer creates a new MCP server reading NDJSON from in and writing NDJSON to out.
func NewServer(in io.Reader, out io.Writer, backend Backend, version string) *Server {
	return &Server{
		in:       in,
		out:      out,
		backend:  backend,
		version:  version,
		inflight: make(map[string]*inFlightRequest),
	}
}

// Run serves JSON-RPC messages until EOF on input, a read error, or ctx cancellation.
// On EOF or cancellation, active in-flight tool calls are cancelled and awaited before returning.
func (s *Server) Run(ctx context.Context) error {
	rootCtx, cancelRoot := context.WithCancel(ctx)
	defer cancelRoot()

	type readResult struct {
		line []byte
		err  error
	}

	lines := make(chan readResult)
	go func() {
		defer close(lines)
		reader := bufio.NewReaderSize(s.in, readBufferSize)
		for {
			line, err := reader.ReadBytes('\n')
			if len(line) > 0 || err != nil {
				select {
				case lines <- readResult{line: line, err: err}:
				case <-rootCtx.Done():
					return
				}
			}
			if err != nil {
				return
			}
		}
	}()

	var wg sync.WaitGroup
	var readErr error

loop:
	for {
		select {
		case <-ctx.Done():
			break loop
		case res, ok := <-lines:
			if !ok {
				break loop
			}
			if len(bytes.TrimSpace(res.line)) > 0 {
				s.handleLine(rootCtx, res.line, &wg)
			}
			if res.err != nil {
				if !errors.Is(res.err, io.EOF) {
					readErr = res.err
				}
				break loop
			}
		}
	}

	cancelRoot()
	wg.Wait()

	if readErr != nil {
		return readErr
	}
	if ctx.Err() != nil {
		return ctx.Err()
	}
	return nil
}

func (s *Server) handleLine(rootCtx context.Context, line []byte, wg *sync.WaitGroup) {
	trimmed := bytes.TrimSpace(line)
	var msg incomingMessage
	if err := json.Unmarshal(trimmed, &msg); err != nil {
		_ = s.writeError(json.RawMessage("null"), codeParseError, "Parse error")
		return
	}

	hasID := len(bytes.TrimSpace(msg.ID)) > 0
	if msg.Method == "" {
		if hasID {
			_ = s.writeError(msg.ID, codeInvalidRequest, "Invalid request: missing method")
		} else {
			_ = s.writeError(json.RawMessage("null"), codeInvalidRequest, "Invalid request: missing method")
		}
		return
	}

	if !hasID {
		s.handleNotification(msg)
		return
	}

	switch msg.Method {
	case "initialize":
		s.handleInitialize(msg)
	case "ping":
		_ = s.writeResult(msg.ID, struct{}{})
	case "tools/list":
		_ = s.writeResult(msg.ID, map[string]any{"tools": toolDefinitions()})
	case "tools/call":
		s.handleToolsCall(rootCtx, msg, wg)
	default:
		_ = s.writeError(msg.ID, codeMethodNotFound, fmt.Sprintf("Method not found: %s", msg.Method))
	}
}

func (s *Server) handleNotification(msg incomingMessage) {
	switch msg.Method {
	case "notifications/initialized":
		// No response required.
	case "notifications/cancelled":
		var params struct {
			RequestID json.RawMessage `json:"requestId"`
		}
		if err := json.Unmarshal(msg.Params, &params); err != nil {
			return
		}
		key := canonicalID(params.RequestID)
		if key == "" {
			return
		}
		s.inflightMu.Lock()
		entry, ok := s.inflight[key]
		if ok {
			entry.cancelled.Store(true)
			entry.cancel()
		}
		s.inflightMu.Unlock()
	}
}

func (s *Server) handleInitialize(msg incomingMessage) {
	var params struct {
		ProtocolVersion string `json:"protocolVersion"`
	}
	if len(bytes.TrimSpace(msg.Params)) > 0 {
		if err := json.Unmarshal(msg.Params, &params); err != nil {
			_ = s.writeError(msg.ID, codeInvalidParams, "Invalid initialize params")
			return
		}
	}

	protocolVersion := defaultProtocolVersion
	if slices.Contains(supportedProtocolVersions, params.ProtocolVersion) {
		protocolVersion = params.ProtocolVersion
	}

	_ = s.writeResult(msg.ID, map[string]any{
		"protocolVersion": protocolVersion,
		"capabilities": map[string]any{
			"tools": map[string]any{},
		},
		"serverInfo": map[string]string{
			"name":    serverName,
			"version": s.version,
		},
	})
}

func (s *Server) handleToolsCall(rootCtx context.Context, msg incomingMessage, wg *sync.WaitGroup) {
	var params callToolParams
	if err := json.Unmarshal(msg.Params, &params); err != nil || params.Name == "" {
		_ = s.writeError(msg.ID, codeInvalidParams, "Invalid tools/call params")
		return
	}
	if !isKnownTool(params.Name) {
		_ = s.writeError(msg.ID, codeInvalidParams, fmt.Sprintf("Unknown tool: %s", params.Name))
		return
	}

	reqCtx, cancel := context.WithCancel(rootCtx)
	entry := &inFlightRequest{cancel: cancel}
	key := canonicalID(msg.ID)

	s.inflightMu.Lock()
	s.inflight[key] = entry
	s.inflightMu.Unlock()

	wg.Add(1)
	go func(id json.RawMessage, toolParams callToolParams) {
		defer wg.Done()
		defer func() {
			cancel()
			s.inflightMu.Lock()
			if s.inflight[key] == entry {
				delete(s.inflight, key)
			}
			s.inflightMu.Unlock()
		}()

		raw, err := s.executeTool(reqCtx, toolParams)
		if entry.cancelled.Load() {
			return
		}
		if err != nil {
			_ = s.writeResult(id, toolCallResult{
				Content: []toolContent{{Type: "text", Text: err.Error()}},
				IsError: true,
			})
			return
		}

		text := formatJSONText(raw)
		_ = s.writeResult(id, toolCallResult{
			Content: []toolContent{{Type: "text", Text: text}},
			IsError: false,
		})
	}(append(json.RawMessage(nil), msg.ID...), params)
}

func (s *Server) executeTool(ctx context.Context, params callToolParams) (json.RawMessage, error) {
	argBytes := bytes.TrimSpace(params.Arguments)
	if len(argBytes) == 0 || bytes.Equal(argBytes, []byte("null")) {
		argBytes = []byte("{}")
	}

	switch params.Name {
	case "await_review":
		var args awaitReviewArgs
		if err := json.Unmarshal(argBytes, &args); err != nil {
			return nil, fmt.Errorf("invalid await_review arguments: %w", err)
		}
		if args.TimeoutSeconds < 0 {
			return nil, errors.New("timeout_seconds must be >= 0")
		}
		return s.backend.AwaitReview(ctx, args.TimeoutSeconds)

	case "get_review_context":
		var raw json.RawMessage
		if err := s.backend.Call(ctx, "get_review_context", struct{}{}, &raw); err != nil {
			return nil, err
		}
		return raw, nil

	case "list_comments":
		var args listCommentsArgs
		if err := json.Unmarshal(argBytes, &args); err != nil {
			return nil, fmt.Errorf("invalid list_comments arguments: %w", err)
		}
		var raw json.RawMessage
		if err := s.backend.Call(ctx, "list_comments", args, &raw); err != nil {
			return nil, err
		}
		return raw, nil

	case "reply_comment":
		var args commentArgs
		if err := json.Unmarshal(argBytes, &args); err != nil {
			return nil, fmt.Errorf("invalid reply_comment arguments: %w", err)
		}
		if err := validateCommentArgs(args); err != nil {
			return nil, err
		}
		var raw json.RawMessage
		if err := s.backend.Call(ctx, "reply_comment", args, &raw); err != nil {
			return nil, err
		}
		return raw, nil

	case "add_comment":
		var args commentArgs
		if err := json.Unmarshal(argBytes, &args); err != nil {
			return nil, fmt.Errorf("invalid add_comment arguments: %w", err)
		}
		if err := validateCommentArgs(args); err != nil {
			return nil, err
		}
		var raw json.RawMessage
		if err := s.backend.Call(ctx, "add_comment", args, &raw); err != nil {
			return nil, err
		}
		return raw, nil

	case "resolve_comment":
		var args resolveCommentArgs
		if err := json.Unmarshal(argBytes, &args); err != nil {
			return nil, fmt.Errorf("invalid resolve_comment arguments: %w", err)
		}
		if args.File == "" {
			return nil, errors.New("file is required")
		}
		if args.Line < 1 {
			return nil, errors.New("line must be >= 1")
		}
		var raw json.RawMessage
		if err := s.backend.Call(ctx, "resolve_comment", args, &raw); err != nil {
			return nil, err
		}
		return raw, nil

	default:
		return nil, fmt.Errorf("unknown tool: %s", params.Name)
	}
}

func validateCommentArgs(args commentArgs) error {
	if args.File == "" {
		return errors.New("file is required")
	}
	if args.Line < 1 {
		return errors.New("line must be >= 1")
	}
	if args.Body == "" {
		return errors.New("body is required")
	}
	return nil
}

func isKnownTool(name string) bool {
	switch name {
	case "await_review",
		"get_review_context",
		"list_comments",
		"reply_comment",
		"add_comment",
		"resolve_comment":
		return true
	default:
		return false
	}
}

func toolDefinitions() []toolDefinition {
	return []toolDefinition{
		{
			Name:        "await_review",
			Description: "Wait for the user to trigger a code review in Neovim. Returns {\"status\":\"triggered\", \"prompt\", \"git_root\", \"head_sha\", \"changed_files\", \"comments\"} when triggered, or {\"status\":\"timeout\"} when timeout_seconds expires. Comment threads follow the REVIEW: (user) and AGENT(model=...,effort=...): (agent) conventions.",
			InputSchema: map[string]any{
				"type": "object",
				"properties": map[string]any{
					"timeout_seconds": map[string]any{
						"type":        "integer",
						"minimum":     0,
						"description": "Maximum seconds to wait before returning {\"status\":\"timeout\"}. Omit or pass 0 to wait until triggered or cancelled.",
					},
				},
				"additionalProperties": false,
			},
		},
		{
			Name:        "get_review_context",
			Description: "Return the current repository review context from Neovim: git_root, head_sha, has_codediff, and changed_files.",
			InputSchema: map[string]any{
				"type":                 "object",
				"properties":           map[string]any{},
				"additionalProperties": false,
			},
		},
		{
			Name:        "list_comments",
			Description: "List code review comment threads in the repository, optionally filtered by repo-relative file path. User comments use the REVIEW: prefix and agent comments use the AGENT(model=...,effort=...): prefix.",
			InputSchema: map[string]any{
				"type": "object",
				"properties": map[string]any{
					"file": map[string]any{
						"type":        "string",
						"description": "Optional repo-relative file path to filter comment threads.",
					},
				},
				"additionalProperties": false,
			},
		},
		{
			Name:        "reply_comment",
			Description: "Reply to an existing review comment thread at a file and line in Neovim. Review comments follow REVIEW: (user) and AGENT(model=...,effort=...): (agent) conventions; always pass your model and effort when available so Neovim attributes the reply accurately.",
			InputSchema: map[string]any{
				"type": "object",
				"properties": map[string]any{
					"file": map[string]any{
						"type":        "string",
						"description": "Repo-relative path to the file containing the comment thread.",
					},
					"line": map[string]any{
						"type":        "integer",
						"minimum":     1,
						"description": "1-based line number of or within the comment thread.",
					},
					"body": map[string]any{
						"type":        "string",
						"description": "Reply body text.",
					},
					"model": map[string]any{
						"type":        "string",
						"description": "Optional agent model identifier for AGENT(model=...,effort=...): attribution. Pass whenever available.",
					},
					"effort": map[string]any{
						"type":        "string",
						"description": "Optional agent reasoning effort level for AGENT(model=...,effort=...): attribution. Pass whenever available.",
					},
					"side": map[string]any{
						"type":        "string",
						"description": "Optional diff side selector.",
					},
				},
				"required":             []string{"file", "line", "body"},
				"additionalProperties": false,
			},
		},
		{
			Name:        "add_comment",
			Description: "Add a new review comment anchored at a file and line in Neovim. Review comments follow REVIEW: (user) and AGENT(model=...,effort=...): (agent) conventions; always pass your model and effort when available so Neovim attributes the comment accurately.",
			InputSchema: map[string]any{
				"type": "object",
				"properties": map[string]any{
					"file": map[string]any{
						"type":        "string",
						"description": "Repo-relative path to the file to comment on.",
					},
					"line": map[string]any{
						"type":        "integer",
						"minimum":     1,
						"description": "1-based line number to anchor the comment.",
					},
					"body": map[string]any{
						"type":        "string",
						"description": "Comment body text.",
					},
					"model": map[string]any{
						"type":        "string",
						"description": "Optional agent model identifier for AGENT(model=...,effort=...): attribution. Pass whenever available.",
					},
					"effort": map[string]any{
						"type":        "string",
						"description": "Optional agent reasoning effort level for AGENT(model=...,effort=...): attribution. Pass whenever available.",
					},
					"side": map[string]any{
						"type":        "string",
						"description": "Optional diff side selector.",
					},
				},
				"required":             []string{"file", "line", "body"},
				"additionalProperties": false,
			},
		},
		{
			Name:        "resolve_comment",
			Description: "Resolve a review comment thread at the specified file and line in Neovim.",
			InputSchema: map[string]any{
				"type": "object",
				"properties": map[string]any{
					"file": map[string]any{
						"type":        "string",
						"description": "Repo-relative path to the file containing the comment thread.",
					},
					"line": map[string]any{
						"type":        "integer",
						"minimum":     1,
						"description": "1-based line number of or within the comment thread.",
					},
					"side": map[string]any{
						"type":        "string",
						"description": "Optional diff side selector.",
					},
				},
				"required":             []string{"file", "line"},
				"additionalProperties": false,
			},
		},
	}
}

func canonicalID(raw json.RawMessage) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return ""
	}
	var buf bytes.Buffer
	if err := json.Compact(&buf, trimmed); err == nil {
		return buf.String()
	}
	return string(trimmed)
}

func formatJSONText(raw json.RawMessage) string {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return "{}"
	}
	var buf bytes.Buffer
	if err := json.Compact(&buf, trimmed); err == nil {
		return buf.String()
	}
	return string(trimmed)
}

func (s *Server) writeResult(id json.RawMessage, result any) error {
	return s.writeJSON(outgoingMessage{
		JSONRPC: "2.0",
		ID:      id,
		Result:  result,
	})
}

func (s *Server) writeError(id json.RawMessage, code int, message string) error {
	return s.writeJSON(outgoingMessage{
		JSONRPC: "2.0",
		ID:      id,
		Error: &rpcErrorPayload{
			Code:    code,
			Message: message,
		},
	})
}

func (s *Server) writeJSON(msg outgoingMessage) error {
	data, err := json.Marshal(msg)
	if err != nil {
		return err
	}
	data = append(data, '\n')

	s.writeMu.Lock()
	defer s.writeMu.Unlock()
	_, err = s.out.Write(data)
	return err
}
