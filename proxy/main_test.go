package main

import (
	"bufio"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestConfiguration(t *testing.T) {
	tests := []struct {
		apiKey, backendKey, endpoint string
	}{
		{"", "backend", "https://example.com"},
		{"client", "", "https://example.com"},
		{"same", "same", "https://example.com"},
		{"client", "a,b", "https://example.com"},
		{"client", "backend", "http://example.com"},
		{"client", "backend", "https://example.com/path"},
		{"client", "backend", "https://user@example.com"},
	}
	for _, tt := range tests {
		if _, err := newProxy(tt.apiKey, tt.backendKey, tt.endpoint); err == nil {
			t.Errorf("accepted invalid configuration: %#v", tt)
		}
	}
}

func TestProxy(t *testing.T) {
	called := 0
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		called++
		if r.Method != "POST" || r.URL.EscapedPath() != "/v1/chat%20completions" || r.URL.RawQuery != "a=1&a=2" {
			t.Errorf("unexpected request: %s %s", r.Method, r.URL.String())
		}
		if r.Header.Get("X-API-KEY") != "" || r.Header.Get("Authorization") != "Bearer backend-secret" {
			t.Error("upstream received incorrect credentials")
		}
		body, err := io.ReadAll(r.Body)
		if err != nil || string(body) != `{"stream":false}` {
			t.Errorf("unexpected request body %q: %v", body, err)
		}
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusTooManyRequests)
		fmt.Fprint(w, `{"error":"busy"}`)
	}))
	defer upstream.Close()
	handler, err := newProxy("client-secret", "backend-secret", upstream.URL)
	if err != nil {
		t.Fatal(err)
	}

	for _, key := range []string{"", "wrong"} {
		r := httptest.NewRequest("POST", "/v1/chat%20completions?a=1&a=2", nil)
		r.Header.Set("X-API-KEY", key)
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, r)
		if w.Code != http.StatusUnauthorized || called != 0 {
			t.Fatalf("unauthorized request returned %d; upstream calls: %d", w.Code, called)
		}
	}

	r := httptest.NewRequest("POST", "/v1/chat%20completions?a=1&a=2", strings.NewReader(`{"stream":false}`))
	r.Header.Set("X-API-KEY", "client-secret")
	r.Header.Set("Authorization", "Bearer untrusted")
	w := httptest.NewRecorder()
	handler.ServeHTTP(w, r)
	if w.Code != http.StatusTooManyRequests || w.Header().Get("Content-Type") != "application/json" || w.Body.String() != `{"error":"busy"}` || called != 1 {
		t.Fatalf("unexpected proxy response: %d %q %q, calls: %d", w.Code, w.Header().Get("Content-Type"), w.Body.String(), called)
	}
}

func TestStreaming(t *testing.T) {
	release := make(chan struct{}, 1)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: first\n\n")
		w.(http.Flusher).Flush()
		select {
		case <-release:
			fmt.Fprint(w, "data: second\n\n")
		case <-r.Context().Done():
		}
	}))
	defer upstream.Close()
	handler, err := newProxy("client-secret", "backend-secret", upstream.URL)
	if err != nil {
		t.Fatal(err)
	}
	server := httptest.NewServer(handler)
	defer server.Close()
	defer close(release)

	client := &http.Client{Timeout: 3 * time.Second}
	req, err := http.NewRequest("GET", server.URL+"/v1/responses", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("X-API-KEY", "client-secret")
	resp, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	reader := bufio.NewReader(resp.Body)
	line, err := reader.ReadString('\n')
	if err != nil || line != "data: first\n" {
		t.Fatalf("first event not delivered before stream ended: %q, %v", line, err)
	}
	release <- struct{}{}
	if _, err := reader.ReadString('\n'); err != nil {
		t.Fatal(err)
	}
	line, err = reader.ReadString('\n')
	if err != nil || line != "data: second\n" {
		t.Fatalf("second event missing: %q, %v", line, err)
	}
}

func TestUnavailableUpstream(t *testing.T) {
	upstream := httptest.NewServer(http.NotFoundHandler())
	endpoint := upstream.URL
	upstream.Close()
	handler, err := newProxy("client-secret", "backend-secret", endpoint)
	if err != nil {
		t.Fatal(err)
	}
	r := httptest.NewRequest("GET", "/v1/models", nil)
	r.Header.Set("X-API-KEY", "client-secret")
	w := httptest.NewRecorder()
	handler.ServeHTTP(w, r)
	if w.Code != http.StatusBadGateway {
		t.Fatalf("got %d, want 502", w.Code)
	}
}

type bufferedWriter struct{ header http.Header }

func (w *bufferedWriter) Header() http.Header         { return w.header }
func (w *bufferedWriter) Write(b []byte) (int, error) { return len(b), nil }
func (w *bufferedWriter) WriteHeader(code int)        { w.header.Set("status", fmt.Sprint(code)) }

func TestBufferedTransportRejected(t *testing.T) {
	handler, err := newProxy("client-secret", "backend-secret", "https://example.com")
	if err != nil {
		t.Fatal(err)
	}
	r := httptest.NewRequest("GET", "/v1/models", nil)
	r.Header.Set("X-API-KEY", "client-secret")
	w := &bufferedWriter{header: make(http.Header)}
	handler.ServeHTTP(w, r)
	if w.header.Get("status") != "503" {
		t.Fatalf("got status %q, want 503", w.header.Get("status"))
	}
}
