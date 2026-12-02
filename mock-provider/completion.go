package main

import (
	"encoding/json"
	"strconv"
	"strings"
)

// Bodies are byte-deterministic: a fixed `created`, ids derived from the
// completion token count, content from a fixed word pool, compact JSON. For
// the request in ../gateway/tests/fixtures/chat_completions_request.json they
// reproduce the pinned chat_completions_response and chat_completions_sse_body
// vectors, so the gateway forwards bodies its own tests already cover.

const created = 1700000000

var words = strings.Fields(`lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod
tempor incididunt ut labore et dolore magna aliqua ut enim ad minim veniam
quis nostrud exercitation ullamco laboris nisi aliquip ex ea commodo
consequat duis aute irure in reprehenderit in voluptate velit esse cillum`)

func word(index int) string {
	return words[index%len(words)]
}

type usage struct {
	PromptTokens     int `json:"prompt_tokens"`
	CompletionTokens int `json:"completion_tokens"`
	TotalTokens      int `json:"total_tokens"`
}

type completion struct {
	ID      string   `json:"id"`
	Object  string   `json:"object"`
	Created int64    `json:"created"`
	Model   string   `json:"model"`
	Choices []choice `json:"choices"`
	Usage   usage    `json:"usage"`
}

type choice struct {
	Index        int         `json:"index"`
	Message      chatMessage `json:"message"`
	FinishReason string      `json:"finish_reason"`
}

type chatMessage struct {
	Role    string `json:"role"`
	Content string `json:"content"`
}

type chunk struct {
	ID      string        `json:"id"`
	Object  string        `json:"object"`
	Created int64         `json:"created"`
	Model   string        `json:"model"`
	Choices []chunkChoice `json:"choices"`
	Usage   *usage        `json:"usage,omitempty"`
}

type chunkChoice struct {
	Index        int     `json:"index"`
	Delta        delta   `json:"delta"`
	FinishReason *string `json:"finish_reason"`
}

type delta struct {
	Role    string `json:"role,omitempty"`
	Content string `json:"content,omitempty"`
}

// bufferedBody is the complete chat completion: the first `chunks` words of
// the pool as one message.
func bufferedBody(model string, prompt, chunks int) []byte {
	content := make([]string, chunks)
	for i := range content {
		content[i] = word(i)
	}
	return marshal(completion{
		ID:      "chatcmpl-mock-buf-" + strconv.Itoa(chunks),
		Object:  "chat.completion",
		Created: created,
		Model:   model,
		Choices: []choice{{
			Index:        0,
			Message:      chatMessage{Role: "assistant", Content: strings.Join(content, " ")},
			FinishReason: "stop",
		}},
		Usage: usage{PromptTokens: prompt, CompletionTokens: chunks, TotalTokens: prompt + chunks},
	})
}

// streamEvents is the SSE sequence, each element one `data:` event ending in
// a blank line: a role delta, one word per content delta, a final chunk that
// carries `finish_reason` and the usage object (the last usage the gateway
// sees is the one it records), then `[DONE]`.
func streamEvents(model string, prompt, chunks int) [][]byte {
	id := "chatcmpl-mock-stream-" + strconv.Itoa(chunks)
	base := chunk{ID: id, Object: "chat.completion.chunk", Created: created, Model: model}
	events := make([][]byte, 0, chunks+3)

	event := base
	event.Choices = []chunkChoice{{Delta: delta{Role: "assistant"}}}
	events = append(events, sseEvent(event))
	for i := range chunks {
		event := base
		event.Choices = []chunkChoice{{Delta: delta{Content: word(i)}}}
		events = append(events, sseEvent(event))
	}
	stop := "stop"
	event = base
	event.Choices = []chunkChoice{{FinishReason: &stop}}
	event.Usage = &usage{PromptTokens: prompt, CompletionTokens: chunks, TotalTokens: prompt + chunks}
	events = append(events, sseEvent(event))
	return append(events, []byte("data: [DONE]\n\n"))
}

func sseEvent(payload chunk) []byte {
	body := marshal(payload)
	event := make([]byte, 0, len(body)+8)
	event = append(event, "data: "...)
	event = append(event, body...)
	return append(event, "\n\n"...)
}

func marshal(payload any) []byte {
	body, err := json.Marshal(payload)
	if err != nil {
		panic(err) // static types always marshal
	}
	return body
}
