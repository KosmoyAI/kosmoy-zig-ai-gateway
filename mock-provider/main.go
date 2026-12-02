// Command mock-provider is the benchmark's upstream: an OpenAI-compatible chat
// completions server with deterministic bodies and configurable delays. It is
// a compose service of the `bench` profile only, never part of the served
// stack. README.md describes the routes and knobs; the repository-level
// AGENTS.md describes the components around it.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"
)

// Config is the resolved configuration: MOCK_PROVIDER_* environment values,
// overridden by the flags of the same names.
type Config struct {
	Listen        string
	HeadDelay     time.Duration // before the first response byte
	ChunkDelay    time.Duration // between streamed events
	Jitter        time.Duration // uniform +/- applied to both delays
	DefaultChunks int           // completion tokens when max_tokens is absent
	MaxChunks     int           // upper bound on completion tokens
	APIKey        string        // required as bearer or x-api-key when set
}

func main() {
	config, healthcheck, err := parseConfig(os.Args[1:], os.Getenv)
	if err != nil {
		fmt.Fprintln(os.Stderr, "mock-provider:", err)
		os.Exit(2)
	}
	if healthcheck {
		if err := probeHealth(config.Listen); err != nil {
			fmt.Fprintln(os.Stderr, "mock-provider:", err)
			os.Exit(1)
		}
		return
	}
	if err := run(config); err != nil {
		fmt.Fprintln(os.Stderr, "mock-provider:", err)
		os.Exit(1)
	}
}

func parseConfig(args []string, getenv func(string) string) (Config, bool, error) {
	var envErrors []error
	text := func(name, fallback string) string {
		if value := getenv(name); value != "" {
			return value
		}
		return fallback
	}
	number := func(name string, fallback int) int {
		value := getenv(name)
		if value == "" {
			return fallback
		}
		parsed, err := strconv.Atoi(value)
		if err != nil {
			envErrors = append(envErrors, fmt.Errorf("%s=%q is not an integer", name, value))
			return fallback
		}
		return parsed
	}

	flags := flag.NewFlagSet("mock-provider", flag.ContinueOnError)
	listen := flags.String("listen", text("MOCK_PROVIDER_LISTEN", ":18080"),
		"address to listen on (MOCK_PROVIDER_LISTEN)")
	head := flags.Int("head-delay-ms", number("MOCK_PROVIDER_HEAD_DELAY_MS", 0),
		"milliseconds before the first response byte (MOCK_PROVIDER_HEAD_DELAY_MS)")
	chunk := flags.Int("chunk-delay-ms", number("MOCK_PROVIDER_CHUNK_DELAY_MS", 0),
		"milliseconds between streamed events (MOCK_PROVIDER_CHUNK_DELAY_MS)")
	jitter := flags.Int("jitter-ms", number("MOCK_PROVIDER_JITTER_MS", 0),
		"uniform +/- jitter on both delays (MOCK_PROVIDER_JITTER_MS)")
	defaultChunks := flags.Int("default-chunks", number("MOCK_PROVIDER_DEFAULT_CHUNKS", 20),
		"completion tokens when the request has no max_tokens (MOCK_PROVIDER_DEFAULT_CHUNKS)")
	maxChunks := flags.Int("max-chunks", number("MOCK_PROVIDER_MAX_CHUNKS", 4096),
		"upper bound on completion tokens (MOCK_PROVIDER_MAX_CHUNKS)")
	apiKey := flags.String("api-key", text("MOCK_PROVIDER_API_KEY", ""),
		"when set, the bearer or x-api-key every request must present (MOCK_PROVIDER_API_KEY)")
	healthcheck := flags.Bool("healthcheck", false,
		"probe GET /healthz on the listen port and exit 0 when it answers")
	if err := flags.Parse(args); err != nil {
		return Config{}, false, err
	}
	if len(envErrors) > 0 {
		return Config{}, false, errors.Join(envErrors...)
	}
	config := Config{
		Listen:        *listen,
		HeadDelay:     time.Duration(*head) * time.Millisecond,
		ChunkDelay:    time.Duration(*chunk) * time.Millisecond,
		Jitter:        time.Duration(*jitter) * time.Millisecond,
		DefaultChunks: *defaultChunks,
		MaxChunks:     *maxChunks,
		APIKey:        *apiKey,
	}
	if err := config.validate(); err != nil {
		return Config{}, false, err
	}
	return config, *healthcheck, nil
}

func (c Config) validate() error {
	switch {
	case c.Listen == "":
		return errors.New("the listen address must not be empty")
	case c.HeadDelay < 0 || c.ChunkDelay < 0 || c.Jitter < 0:
		return errors.New("delays and jitter must not be negative")
	case c.DefaultChunks < 1:
		return errors.New("default chunks must be at least 1")
	case c.MaxChunks < c.DefaultChunks:
		return errors.New("max chunks must be at least the default chunks")
	}
	return nil
}

func run(config Config) error {
	listener, err := net.Listen("tcp", config.Listen)
	if err != nil {
		return err
	}
	server := &http.Server{
		Handler:           newHandler(config),
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       30 * time.Second,
		// Longer than libcurl's 118 s reuse window, so the gateway's pooled
		// connections never find the socket closed. No WriteTimeout: streams
		// run for as long as their delays say.
		IdleTimeout: 300 * time.Second,
	}
	auth := "off"
	if config.APIKey != "" {
		auth = "on"
	}
	log.Printf("mock-provider listening on %s: head delay %s, chunk delay %s, jitter %s, default chunks %d, max chunks %d, auth %s",
		listener.Addr(), config.HeadDelay, config.ChunkDelay, config.Jitter, config.DefaultChunks, config.MaxChunks, auth)

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	served := make(chan error, 1)
	go func() { served <- server.Serve(listener) }()
	select {
	case err := <-served:
		return err
	case <-ctx.Done():
	}
	shutdown, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := server.Shutdown(shutdown); err != nil {
		// Streams still open after the grace period are cut.
		return server.Close()
	}
	return nil
}

// probeHealth is the compose healthcheck: the scratch image has no curl.
func probeHealth(listen string) error {
	host, port, err := net.SplitHostPort(listen)
	if err != nil {
		return fmt.Errorf("listen address %q: %w", listen, err)
	}
	if host == "" || host == "0.0.0.0" || host == "::" {
		host = "127.0.0.1"
	}
	client := &http.Client{Timeout: 2 * time.Second}
	response, err := client.Get("http://" + net.JoinHostPort(host, port) + "/healthz")
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return fmt.Errorf("GET /healthz answered HTTP %d", response.StatusCode)
	}
	return nil
}
