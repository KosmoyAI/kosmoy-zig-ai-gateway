package main

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"io"
	"math/rand/v2"
	"net/http"
	"strconv"
	"strings"
	"time"
)

const (
	completionsPath = "/v1/chat/completions"
	maxRequestBytes = 1 << 20
)

type handler struct {
	config Config
}

func newHandler(config Config) http.Handler {
	return &handler{config: config}
}

// chatRequest holds the only fields the mock reads. Everything else in the
// body is ignored, so the request the gateway splices passes through unread.
type chatRequest struct {
	Model               string    `json:"model"`
	Messages            []message `json:"messages"`
	Stream              bool      `json:"stream"`
	MaxTokens           *int      `json:"max_tokens"`
	MaxCompletionTokens *int      `json:"max_completion_tokens"`
}

type message struct {
	Content json.RawMessage `json:"content"`
}

func (h *handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path == "/healthz" {
		if r.Method != http.MethodGet && r.Method != http.MethodHead {
			w.Header().Set("Allow", http.MethodGet)
			writeError(w, http.StatusMethodNotAllowed, "method not allowed", "")
			return
		}
		writeJSON(w, http.StatusOK, []byte(`{"status":"ok"}`))
		return
	}
	head, chunk, rest, ok := parseDelayPrefix(r.URL.Path, h.config.HeadDelay, h.config.ChunkDelay)
	if !ok || rest != completionsPath {
		writeError(w, http.StatusNotFound, "not found", "")
		return
	}
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		writeError(w, http.StatusMethodNotAllowed, "method not allowed", "")
		return
	}
	if !h.authorized(r) {
		writeError(w, http.StatusUnauthorized, "incorrect API key", "invalid_api_key")
		return
	}
	request, err := decodeRequest(w, r)
	if err != nil {
		status := http.StatusBadRequest
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			status = http.StatusRequestEntityTooLarge
		}
		writeError(w, status, "invalid request body: "+err.Error(), "")
		return
	}
	limit := request.MaxTokens
	if request.MaxCompletionTokens != nil {
		limit = request.MaxCompletionTokens
	}
	chunks := h.chunkCount(limit)
	prompt := promptTokens(request.Messages)
	if request.Stream {
		h.stream(w, r, request.Model, prompt, chunks, head, chunk)
		return
	}
	if !h.wait(r.Context(), head) {
		return
	}
	writeJSON(w, http.StatusOK, bufferedBody(request.Model, prompt, chunks))
}

// parseDelayPrefix reads an optional `/delay/{head_ms}[/{chunk_ms}]` prefix
// and returns the delays to use and the path that follows it. Without the
// prefix the defaults are returned with the path unchanged; a prefix that is
// not followed by an integer is not a route at all.
func parseDelayPrefix(path string, head, chunk time.Duration) (time.Duration, time.Duration, string, bool) {
	rest, found := strings.CutPrefix(path, "/delay/")
	if !found {
		return head, chunk, path, true
	}
	segments := strings.Split(rest, "/")
	var values [2]time.Duration
	count := 0
	for count < 2 && count < len(segments) {
		parsed, err := strconv.ParseUint(segments[count], 10, 31)
		if err != nil {
			break
		}
		values[count] = time.Duration(parsed) * time.Millisecond
		count++
	}
	if count == 0 {
		return 0, 0, "", false
	}
	head = values[0]
	if count == 2 {
		chunk = values[1]
	}
	return head, chunk, "/" + strings.Join(segments[count:], "/"), true
}

func (h *handler) authorized(r *http.Request) bool {
	if h.config.APIKey == "" {
		return true
	}
	presented := r.Header.Get("X-Api-Key")
	if bearer, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer "); ok {
		presented = bearer
	}
	return subtle.ConstantTimeCompare([]byte(presented), []byte(h.config.APIKey)) == 1
}

func decodeRequest(w http.ResponseWriter, r *http.Request) (chatRequest, error) {
	var request chatRequest
	body := http.MaxBytesReader(w, r.Body, maxRequestBytes)
	err := json.NewDecoder(body).Decode(&request)
	// Drain what the decoder left (trailing whitespace), so the connection
	// stays reusable.
	_, _ = io.Copy(io.Discard, body)
	return request, err
}

func (h *handler) chunkCount(maxTokens *int) int {
	if maxTokens == nil {
		return h.config.DefaultChunks
	}
	return min(max(*maxTokens, 1), h.config.MaxChunks)
}

// promptTokens is the deterministic estimate the usage object reports: a
// quarter of each message's content length, at least one per message.
func promptTokens(messages []message) int {
	total := 0
	for _, m := range messages {
		length := len(m.Content)
		var text string
		if json.Unmarshal(m.Content, &text) == nil {
			length = len(text)
		}
		total += max(length/4, 1)
	}
	return total
}

// wait sleeps for the delay, with jitter, unless the client goes away first.
func (h *handler) wait(ctx context.Context, delay time.Duration) bool {
	if h.config.Jitter > 0 {
		delay += time.Duration(rand.Int64N(int64(2*h.config.Jitter)+1)) - h.config.Jitter
	}
	if delay <= 0 {
		return ctx.Err() == nil
	}
	timer := time.NewTimer(delay)
	defer timer.Stop()
	select {
	case <-timer.C:
		return true
	case <-ctx.Done():
		return false
	}
}

func (h *handler) stream(w http.ResponseWriter, r *http.Request, model string, prompt, chunks int, head, chunk time.Duration) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		writeError(w, http.StatusInternalServerError, "streaming is not supported by this server", "")
		return
	}
	if !h.wait(r.Context(), head) {
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.WriteHeader(http.StatusOK)
	for i, event := range streamEvents(model, prompt, chunks) {
		if i > 0 && !h.wait(r.Context(), chunk) {
			return
		}
		if _, err := w.Write(event); err != nil {
			return
		}
		flusher.Flush()
	}
}

func writeJSON(w http.ResponseWriter, status int, body []byte) {
	// Exactly application/json: the gateway relays only that value or
	// text/event-stream and turns anything else into octet-stream.
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Content-Length", strconv.Itoa(len(body)))
	w.WriteHeader(status)
	_, _ = w.Write(body)
}

type errorBody struct {
	Error errorDetail `json:"error"`
}

type errorDetail struct {
	Message string  `json:"message"`
	Type    string  `json:"type"`
	Code    *string `json:"code"`
}

func writeError(w http.ResponseWriter, status int, message, code string) {
	detail := errorDetail{Message: message, Type: "invalid_request_error"}
	if code != "" {
		detail.Code = &code
	}
	body, err := json.Marshal(errorBody{Error: detail})
	if err != nil {
		panic(err) // static types always marshal
	}
	writeJSON(w, status, body)
}
