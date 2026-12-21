package main

import (
	"net"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func environment(values map[string]string) func(string) string {
	return func(name string) string { return values[name] }
}

func TestParseConfigDefaults(t *testing.T) {
	config, healthcheck, err := parseConfig(nil, environment(nil))
	if err != nil {
		t.Fatal(err)
	}
	want := Config{Listen: ":18080", DefaultChunks: 20, MaxChunks: 4096}
	if config != want || healthcheck {
		t.Errorf("got %+v healthcheck %v, want %+v", config, healthcheck, want)
	}
}

func TestParseConfigEnvironmentThenFlags(t *testing.T) {
	env := environment(map[string]string{
		"MOCK_PROVIDER_LISTEN":         "127.0.0.1:9000",
		"MOCK_PROVIDER_HEAD_DELAY_MS":  "300",
		"MOCK_PROVIDER_CHUNK_DELAY_MS": "20",
		"MOCK_PROVIDER_JITTER_MS":      "5",
		"MOCK_PROVIDER_DEFAULT_CHUNKS": "8",
		"MOCK_PROVIDER_MAX_CHUNKS":     "64",
		"MOCK_PROVIDER_API_KEY":        "secret",
	})
	config, _, err := parseConfig(nil, env)
	if err != nil {
		t.Fatal(err)
	}
	want := Config{
		Listen: "127.0.0.1:9000", HeadDelay: 300 * time.Millisecond, ChunkDelay: 20 * time.Millisecond,
		Jitter: 5 * time.Millisecond, DefaultChunks: 8, MaxChunks: 64, APIKey: "secret",
	}
	if config != want {
		t.Errorf("from the environment: got %+v, want %+v", config, want)
	}

	config, healthcheck, err := parseConfig([]string{"-head-delay-ms", "1", "-api-key", "", "-healthcheck"}, env)
	if err != nil {
		t.Fatal(err)
	}
	want.HeadDelay = time.Millisecond
	want.APIKey = ""
	if config != want || !healthcheck {
		t.Errorf("flags over the environment: got %+v healthcheck %v, want %+v", config, healthcheck, want)
	}
}

func TestParseConfigRejects(t *testing.T) {
	cases := []struct {
		name string
		args []string
		env  map[string]string
		want string
	}{
		{"non-integer env", nil, map[string]string{"MOCK_PROVIDER_MAX_CHUNKS": "many"}, "not an integer"},
		{"negative delay", []string{"-chunk-delay-ms", "-1"}, nil, "not be negative"},
		{"zero default chunks", []string{"-default-chunks", "0"}, nil, "at least 1"},
		{"max below default", []string{"-max-chunks", "3"}, nil, "at least the default"},
		{"empty listen", []string{"-listen", ""}, nil, "listen address"},
		{"unknown flag", []string{"-port", "1"}, nil, "not defined"},
	}
	for _, c := range cases {
		_, _, err := parseConfig(c.args, environment(c.env))
		if err == nil || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%s: error %v, want one containing %q", c.name, err, c.want)
		}
	}
}

func TestProbeHealth(t *testing.T) {
	server := httptest.NewServer(newHandler(testConfig()))
	defer server.Close()
	if err := probeHealth(strings.TrimPrefix(server.URL, "http://")); err != nil {
		t.Errorf("probe of a live server: %v", err)
	}
	_, port, _ := net.SplitHostPort(strings.TrimPrefix(server.URL, "http://"))
	if err := probeHealth(":" + port); err != nil {
		t.Errorf("probe of a live server through the wildcard address: %v", err)
	}
	server.Close()
	if err := probeHealth(":" + port); err == nil {
		t.Error("probe of a closed port succeeded")
	}
	if err := probeHealth("no-port"); err == nil {
		t.Error("probe of an address without a port succeeded")
	}
}
