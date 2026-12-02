package main

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

// The pinned vectors in ../gateway/tests/fixtures/: chat_completions_request
// answered as chat_completions_response (compact form) and as the decoded
// chat_completions_sse_body.
const (
	fixtureRequest      = `{"model":"mock-v1","messages":[{"role":"user","content":"Say OK."}],"stream":false}`
	fixtureResponseHash = "ae487bea7ce5118b9dd5ea40680cbf7c2960c185b8223a6a13446a251932243d"
	fixtureSSEHash      = "d73039eb84ffb3d7900725a7760cdcfb592f5de404d45c8b569843ac0701eb2c"
	benchRequest        = `{"model":"mock-chat","messages":[{"role":"user","content":"Reply with OK."}],"max_tokens":3,"stream":%s}`
)

func testConfig() Config {
	return Config{Listen: ":0", DefaultChunks: 20, MaxChunks: 4096}
}

func serve(t *testing.T, config Config) *httptest.Server {
	t.Helper()
	server := httptest.NewServer(newHandler(config))
	t.Cleanup(server.Close)
	return server
}

func post(t *testing.T, server *httptest.Server, path, body string, headers map[string]string) (*http.Response, []byte) {
	t.Helper()
	request, err := http.NewRequest(http.MethodPost, server.URL+path, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	request.Header.Set("Content-Type", "application/json")
	for name, value := range headers {
		request.Header.Set(name, value)
	}
	response, err := server.Client().Do(request)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	payload, err := io.ReadAll(response.Body)
	if err != nil {
		t.Fatal(err)
	}
	return response, payload
}

func digest(body []byte) string {
	sum := sha256.Sum256(body)
	return hex.EncodeToString(sum[:])
}

func TestBufferedCompletionReproducesFixture(t *testing.T) {
	server := serve(t, testConfig())
	response, body := post(t, server, completionsPath, fixtureRequest, nil)
	if response.StatusCode != http.StatusOK {
		t.Fatalf("status %d: %s", response.StatusCode, body)
	}
	if got := response.Header.Get("Content-Type"); got != "application/json" {
		t.Errorf("content-type %q, want application/json", got)
	}
	if response.ContentLength != int64(len(body)) {
		t.Errorf("content-length %d, want %d", response.ContentLength, len(body))
	}
	if got := digest(body); got != fixtureResponseHash {
		t.Errorf("body differs from the pinned fixture (sha256 %s):\n%s", got, body)
	}
}

func TestStreamReproducesFixture(t *testing.T) {
	server := serve(t, testConfig())
	response, body := post(t, server, completionsPath, strings.Replace(fixtureRequest, `"stream":false`, `"stream":true`, 1), nil)
	if response.StatusCode != http.StatusOK {
		t.Fatalf("status %d: %s", response.StatusCode, body)
	}
	if got := response.Header.Get("Content-Type"); got != "text/event-stream" {
		t.Errorf("content-type %q, want text/event-stream", got)
	}
	if got := digest(body); got != fixtureSSEHash {
		t.Errorf("stream differs from the pinned fixture (sha256 %s):\n%s", got, body)
	}
	if !strings.HasSuffix(string(body), "data: [DONE]\n\n") {
		t.Errorf("stream does not end with [DONE]")
	}
}

type parsedChunk struct {
	Choices []struct {
		Delta        map[string]string `json:"delta"`
		FinishReason *string           `json:"finish_reason"`
	} `json:"choices"`
	Usage *usage `json:"usage"`
}

func parseStream(t *testing.T, body []byte) []parsedChunk {
	t.Helper()
	text := string(body)
	if !strings.HasSuffix(text, "\n\n") {
		t.Fatalf("stream does not end with a blank line: %q", text)
	}
	var chunks []parsedChunk
	for _, record := range strings.Split(strings.TrimSuffix(text, "\n\n"), "\n\n") {
		data, ok := strings.CutPrefix(record, "data: ")
		if !ok {
			t.Fatalf("record without data prefix: %q", record)
		}
		if data == "[DONE]" {
			continue
		}
		var parsed parsedChunk
		if err := json.Unmarshal([]byte(data), &parsed); err != nil {
			t.Fatalf("record %q: %v", data, err)
		}
		chunks = append(chunks, parsed)
	}
	return chunks
}

func TestStreamEventSequence(t *testing.T) {
	server := serve(t, testConfig())
	_, body := post(t, server, completionsPath, strings.Replace(benchRequest, "%s", "true", 1), nil)
	chunks := parseStream(t, body)
	if len(chunks) != 5 {
		t.Fatalf("got %d chunks, want role + 3 words + final", len(chunks))
	}
	if chunks[0].Choices[0].Delta["role"] != "assistant" {
		t.Errorf("first delta %v, want the assistant role", chunks[0].Choices[0].Delta)
	}
	for i, want := range []string{"lorem", "ipsum", "dolor"} {
		if got := chunks[i+1].Choices[0].Delta["content"]; got != want {
			t.Errorf("content delta %d is %q, want %q", i, got, want)
		}
		if chunks[i+1].Choices[0].FinishReason != nil {
			t.Errorf("content delta %d carries a finish reason", i)
		}
	}
	final := chunks[4]
	if len(final.Choices[0].Delta) != 0 || final.Choices[0].FinishReason == nil || *final.Choices[0].FinishReason != "stop" {
		t.Errorf("final chunk %+v, want an empty delta and finish_reason stop", final.Choices[0])
	}
	if final.Usage == nil || *final.Usage != (usage{PromptTokens: 3, CompletionTokens: 3, TotalTokens: 6}) {
		t.Errorf("final usage %+v, want prompt 3, completion 3, total 6", final.Usage)
	}
	if strings.Count(string(body), "\n\n") != 6 {
		t.Errorf("stream has %d records, want 6 including [DONE]", strings.Count(string(body), "\n\n"))
	}
}

func TestChunkCount(t *testing.T) {
	config := testConfig()
	config.MaxChunks = 50
	server := serve(t, config)
	cases := []struct {
		body string
		want int
	}{
		{`{"model":"m","messages":[],"stream":false}`, 20},
		{`{"model":"m","messages":[],"stream":false,"max_tokens":null}`, 20},
		{`{"model":"m","messages":[],"stream":false,"max_tokens":0}`, 1},
		{`{"model":"m","messages":[],"stream":false,"max_tokens":7}`, 7},
		{`{"model":"m","messages":[],"stream":false,"max_tokens":100000}`, 50},
		{`{"model":"m","messages":[],"max_completion_tokens":7}`, 7},
		{`{"model":"m","messages":[],"max_tokens":20,"max_completion_tokens":3}`, 3},
		{`{"model":"m","messages":[],"max_completion_tokens":100000}`, 50},
	}
	for _, c := range cases {
		_, body := post(t, server, completionsPath, c.body, nil)
		var parsed completion
		if err := json.Unmarshal(body, &parsed); err != nil {
			t.Fatalf("%s: %v", c.body, err)
		}
		if parsed.Usage.CompletionTokens != c.want {
			t.Errorf("%s: completion tokens %d, want %d", c.body, parsed.Usage.CompletionTokens, c.want)
		}
		if got := len(strings.Fields(parsed.Choices[0].Message.Content)); got != c.want {
			t.Errorf("%s: %d words, want %d", c.body, got, c.want)
		}
		if parsed.Model != "m" || parsed.Usage.TotalTokens != parsed.Usage.PromptTokens+c.want {
			t.Errorf("%s: model %q, usage %+v", c.body, parsed.Model, parsed.Usage)
		}
	}
}

func TestPromptTokens(t *testing.T) {
	cases := []struct {
		messages string
		want     int
	}{
		{`[]`, 0},
		{`[{"role":"user","content":"Say OK."}]`, 1},
		{`[{"role":"user","content":"Reply with OK."}]`, 3},
		{`[{"role":"user","content":""}]`, 1},
		{`[{"role":"system","content":"You are terse."},{"role":"user","content":"Reply with OK."}]`, 6},
		{`[{"role":"user","content":[{"type":"text","text":"hi"}]}]`, 7},
	}
	for _, c := range cases {
		var messages []message
		if err := json.Unmarshal([]byte(c.messages), &messages); err != nil {
			t.Fatal(err)
		}
		if got := promptTokens(messages); got != c.want {
			t.Errorf("%s: %d prompt tokens, want %d", c.messages, got, c.want)
		}
	}
}

func TestParseDelayPrefix(t *testing.T) {
	const ms = time.Millisecond
	cases := []struct {
		path        string
		head, chunk time.Duration
		rest        string
		ok          bool
	}{
		{"/v1/chat/completions", 5 * ms, 7 * ms, "/v1/chat/completions", true},
		{"/delay/300/v1/chat/completions", 300 * ms, 7 * ms, "/v1/chat/completions", true},
		{"/delay/300/20/v1/chat/completions", 300 * ms, 20 * ms, "/v1/chat/completions", true},
		{"/delay/0/0/v1/chat/completions", 0, 0, "/v1/chat/completions", true},
		{"/delay/300", 300 * ms, 7 * ms, "/", true},
		{"/delay/x/v1/chat/completions", 0, 0, "", false},
		{"/delay//v1/chat/completions", 0, 0, "", false},
		{"/delay/-1/v1/chat/completions", 0, 0, "", false},
		{"/delay", 5 * ms, 7 * ms, "/delay", true},
	}
	for _, c := range cases {
		head, chunk, rest, ok := parseDelayPrefix(c.path, 5*ms, 7*ms)
		if ok != c.ok || (ok && (head != c.head || chunk != c.chunk || rest != c.rest)) {
			t.Errorf("%s: got head %s chunk %s rest %q ok %v, want head %s chunk %s rest %q ok %v",
				c.path, head, chunk, rest, ok, c.head, c.chunk, c.rest, c.ok)
		}
	}
}

func TestDelaysApply(t *testing.T) {
	server := serve(t, testConfig())

	started := time.Now()
	response, body := post(t, server, "/delay/60"+completionsPath, strings.Replace(benchRequest, "%s", "false", 1), nil)
	if response.StatusCode != http.StatusOK {
		t.Fatalf("status %d: %s", response.StatusCode, body)
	}
	if elapsed := time.Since(started); elapsed < 55*time.Millisecond {
		t.Errorf("buffered answer after %s, want at least the 60 ms head delay", elapsed)
	}

	// Six events (role, three words, final, [DONE]): the head delay plus five
	// chunk delays.
	started = time.Now()
	response, body = post(t, server, "/delay/5/10"+completionsPath, strings.Replace(benchRequest, "%s", "true", 1), nil)
	if response.StatusCode != http.StatusOK {
		t.Fatalf("status %d: %s", response.StatusCode, body)
	}
	if elapsed := time.Since(started); elapsed < 50*time.Millisecond {
		t.Errorf("stream finished after %s, want at least 5 + 5 x 10 ms", elapsed)
	}
	if got := len(parseStream(t, body)); got != 5 {
		t.Errorf("got %d chunks, want 5", got)
	}

	response, _ = post(t, server, "/delay/x"+completionsPath, fixtureRequest, nil)
	if response.StatusCode != http.StatusNotFound {
		t.Errorf("a non-numeric delay answered %d, want 404", response.StatusCode)
	}
}

func TestStreamStopsWhenTheClientLeaves(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	request := httptest.NewRequestWithContext(ctx, http.MethodPost, "/delay/0/10000"+completionsPath,
		strings.NewReader(strings.Replace(benchRequest, "%s", "true", 1)))
	recorder := httptest.NewRecorder()
	done := make(chan struct{})
	go func() {
		newHandler(testConfig()).ServeHTTP(recorder, request)
		close(done)
	}()
	time.Sleep(20 * time.Millisecond)
	cancel()
	select {
	case <-done:
	case <-time.After(2 * time.Second):
		t.Fatal("the stream kept running after the client left")
	}
	if got := strings.Count(recorder.Body.String(), "\n\n"); got != 1 {
		t.Errorf("%d events were written before the client left, want 1", got)
	}
}

func TestAuth(t *testing.T) {
	open := serve(t, testConfig())
	response, _ := post(t, open, completionsPath, fixtureRequest, map[string]string{"Authorization": "Bearer anything"})
	if response.StatusCode != http.StatusOK {
		t.Errorf("auth off: status %d, want 200", response.StatusCode)
	}

	config := testConfig()
	config.APIKey = "secret"
	locked := serve(t, config)
	cases := []struct {
		name    string
		headers map[string]string
		want    int
	}{
		{"no key", nil, http.StatusUnauthorized},
		{"wrong bearer", map[string]string{"Authorization": "Bearer nope"}, http.StatusUnauthorized},
		{"wrong x-api-key", map[string]string{"X-Api-Key": "nope"}, http.StatusUnauthorized},
		{"bearer", map[string]string{"Authorization": "Bearer secret"}, http.StatusOK},
		{"x-api-key", map[string]string{"X-Api-Key": "secret"}, http.StatusOK},
		{"bearer wins", map[string]string{"Authorization": "Bearer nope", "X-Api-Key": "secret"}, http.StatusUnauthorized},
	}
	for _, c := range cases {
		response, body := post(t, locked, completionsPath, fixtureRequest, c.headers)
		if response.StatusCode != c.want {
			t.Errorf("%s: status %d, want %d", c.name, response.StatusCode, c.want)
		}
		if c.want == http.StatusUnauthorized && !strings.Contains(string(body), `"code":"invalid_api_key"`) {
			t.Errorf("%s: body %s, want the invalid_api_key code", c.name, body)
		}
	}
}

func TestErrors(t *testing.T) {
	server := serve(t, testConfig())

	response, body := post(t, server, "/v1/nope", fixtureRequest, nil)
	if response.StatusCode != http.StatusNotFound || !strings.HasPrefix(string(body), `{"error":{"message":`) {
		t.Errorf("unknown path: status %d body %s", response.StatusCode, body)
	}
	if got := response.Header.Get("Content-Type"); got != "application/json" {
		t.Errorf("error content-type %q, want application/json", got)
	}

	get, err := server.Client().Get(server.URL + completionsPath)
	if err != nil {
		t.Fatal(err)
	}
	get.Body.Close()
	if get.StatusCode != http.StatusMethodNotAllowed || get.Header.Get("Allow") != http.MethodPost {
		t.Errorf("GET: status %d allow %q, want 405 and POST", get.StatusCode, get.Header.Get("Allow"))
	}

	response, _ = post(t, server, completionsPath, `{"model":`, nil)
	if response.StatusCode != http.StatusBadRequest {
		t.Errorf("truncated JSON: status %d, want 400", response.StatusCode)
	}

	response, _ = post(t, server, completionsPath, strings.Repeat(" ", maxRequestBytes+1), nil)
	if response.StatusCode != http.StatusRequestEntityTooLarge {
		t.Errorf("oversized body: status %d, want 413", response.StatusCode)
	}
}

func TestHealthz(t *testing.T) {
	server := serve(t, testConfig())
	response, err := server.Client().Get(server.URL + "/healthz")
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(response.Body)
	response.Body.Close()
	if response.StatusCode != http.StatusOK || string(body) != `{"status":"ok"}` {
		t.Errorf("GET /healthz: status %d body %s", response.StatusCode, body)
	}
	response, _ = post(t, server, "/healthz", "", nil)
	if response.StatusCode != http.StatusMethodNotAllowed {
		t.Errorf("POST /healthz: status %d, want 405", response.StatusCode)
	}
}

func TestKeepAlive(t *testing.T) {
	server := serve(t, testConfig())
	for range 3 {
		response, body := post(t, server, completionsPath, fixtureRequest, nil)
		if response.StatusCode != http.StatusOK || response.Close {
			t.Fatalf("status %d close %v: %s", response.StatusCode, response.Close, body)
		}
	}
}
