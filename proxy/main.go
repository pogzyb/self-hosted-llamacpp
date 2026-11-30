package main

import (
	"crypto/sha256"
	"crypto/subtle"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"strings"
	"time"
)

func newProxy(apiKey, backendKey, endpoint string) (http.Handler, error) {
	if apiKey == "" || backendKey == "" {
		return nil, fmt.Errorf("PROXY_API_KEY and LLAMACPP_API_KEY must be set")
	}
	if apiKey == backendKey {
		return nil, fmt.Errorf("PROXY_API_KEY and LLAMACPP_API_KEY must be different")
	}
	if strings.ContainsAny(backendKey, " \t\r\n,") {
		return nil, fmt.Errorf("LLAMACPP_API_KEY must be a single key without whitespace")
	}
	target, err := url.Parse(endpoint)
	if err != nil || target == nil || target.Host == "" || target.User != nil ||
		(target.Path != "" && target.Path != "/") || target.RawQuery != "" || target.Fragment != "" {
		return nil, fmt.Errorf("LLAMACPP_ENDPOINT must be an origin URL without credentials, path, query, or fragment")
	}
	if target.Scheme != "https" {
		ip := net.ParseIP(target.Hostname())
		if target.Scheme != "http" || (target.Hostname() != "localhost" && (ip == nil || !ip.IsLoopback())) {
			return nil, fmt.Errorf("LLAMACPP_ENDPOINT must use HTTPS except on loopback")
		}
	}

	expectedKey := sha256.Sum256([]byte(apiKey))
	proxy := &httputil.ReverseProxy{
		Rewrite: func(r *httputil.ProxyRequest) {
			r.SetURL(target)
			r.Out.Header.Del("X-API-KEY")
			r.Out.Header.Set("Authorization", "Bearer "+backendKey)
		},
		FlushInterval: -1,
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			log.Printf("inference proxy request failed: %v", err)
			http.Error(w, "llama.cpp endpoint unavailable", http.StatusBadGateway)
		},
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		providedKey := sha256.Sum256([]byte(r.Header.Get("X-API-KEY")))
		if subtle.ConstantTimeCompare(providedKey[:], expectedKey[:]) != 1 {
			http.Error(w, "Unauthorized", http.StatusUnauthorized)
			return
		}
		if _, ok := w.(http.Flusher); !ok {
			log.Print("HTTP streaming transport unavailable")
			http.Error(w, "HTTP streaming transport unavailable", http.StatusServiceUnavailable)
			return
		}
		proxy.ServeHTTP(w, r)
	}), nil
}

func main() {
	proxy, err := newProxy(os.Getenv("API_KEY"), os.Getenv("LLAMACPP_API_KEY"), os.Getenv("LLAMACPP_ENDPOINT"))
	if err != nil {
		log.Fatal(err)
	}

	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		fmt.Fprint(w, "OK\n")
	})
	mux.Handle("/", proxy)

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	srv := &http.Server{
		Addr:              ":" + port,
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
	}
	log.Printf("listening on %s", srv.Addr)
	log.Fatal(srv.ListenAndServe())
}
