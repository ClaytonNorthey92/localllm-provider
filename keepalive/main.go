// keepalive is a small reverse proxy between cloudflared and the model server
// (Ollama, or one or more vLLM servers).
//
// Cloudflare drops a request (524) when the origin sends no bytes for about
// 100s. A non-streaming request to a large model can take longer than that
// before the server writes anything. For such requests, if it hasn't answered
// within KEEPALIVE_INTERVAL, this proxy commits a 200 response with a JSON
// content type and writes a single space every KEEPALIVE_INTERVAL until the
// real body is ready. Leading whitespace is valid JSON, so clients parse the
// body as usual.
//
// Trade-off: once padding has started the status code is already sent, so an
// upstream error arrives as 200 with an {"error": ...} body. The real status
// is sent in the X-Upstream-Status trailer and logged.
//
// Streaming requests, and everything else, pass through unchanged.
//
// Routing (vLLM, one server per model): if KEEPALIVE_ROUTES is set, e.g.
// "qwen=http://vllm-a:8000 llama=http://vllm-b:8000", inference requests go
// to the upstream named by their "model" field, an unknown model gets a 404,
// and GET /v1/models merges the model lists of every upstream. Requests with
// no model, and all other paths, go to KEEPALIVE_UPSTREAM. Without
// KEEPALIVE_ROUTES everything goes to KEEPALIVE_UPSTREAM, as before.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	// Request bodies are buffered to read the "stream" and "model" fields. Chat requests
	// with base64 images can be several MB.
	maxBodyBytes = 64 << 20

	upstreamStatusTrailer = "X-Upstream-Status"
)

// paddable maps the inference endpoints to their default "stream" value.
// Only requests that end up non-streaming are padded.
var paddable = map[string]bool{
	"/api/generate":        true,
	"/api/chat":            true,
	"/api/embed":           false,
	"/api/embeddings":      false,
	"/v1/chat/completions": false,
	"/v1/completions":      false,
	"/v1/embeddings":       false,
	"/v1/responses":        false,
}

func main() {
	listen := getenv("KEEPALIVE_LISTEN", ":8080")
	if len(os.Args) > 1 && os.Args[1] == "healthcheck" {
		os.Exit(healthcheck(listen))
	}

	upstream, err := url.Parse(getenv("KEEPALIVE_UPSTREAM", "http://ollama:11434"))
	if err != nil || upstream.Scheme == "" || upstream.Host == "" {
		log.Fatalf("invalid KEEPALIVE_UPSTREAM: %v", err)
	}
	routes, err := parseRoutes(os.Getenv("KEEPALIVE_ROUTES"))
	if err != nil {
		log.Fatalf("invalid KEEPALIVE_ROUTES: %v", err)
	}
	interval, err := time.ParseDuration(getenv("KEEPALIVE_INTERVAL", "20s"))
	if err != nil || interval <= 0 || interval >= 90*time.Second {
		log.Fatalf("KEEPALIVE_INTERVAL must be a duration between 0 and 90s (Cloudflare gives up at ~100s)")
	}

	srv := &http.Server{
		Addr:              listen,
		Handler:           newRoutingHandler(upstream, routes, interval),
		ReadHeaderTimeout: 30 * time.Second,
		IdleTimeout:       2 * time.Minute,
		// No WriteTimeout: responses may legitimately take many minutes.
	}
	log.Printf("listening on %s, upstream %s, padding interval %s", listen, upstream, interval)
	for _, name := range sortedNames(routes) {
		log.Printf("route: model %q -> %s", name, routes[name])
	}
	log.Fatal(srv.ListenAndServe())
}

func getenv(key, def string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return def
}

// healthcheck exits 0 if something accepts TCP connections on the listen port.
// The image is distroless, so the container healthcheck runs this binary.
func healthcheck(listen string) int {
	_, port, err := net.SplitHostPort(listen)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	c, err := net.DialTimeout("tcp", net.JoinHostPort("127.0.0.1", port), 3*time.Second)
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		return 1
	}
	c.Close()
	return 0
}

// parseRoutes parses KEEPALIVE_ROUTES: model=url pairs separated by
// whitespace and/or commas. An empty string means no routing.
func parseRoutes(s string) (map[string]*url.URL, error) {
	routes := make(map[string]*url.URL)
	sep := func(r rune) bool { return r == ',' || r == ' ' || r == '\t' || r == '\n' || r == '\r' }
	for _, f := range strings.FieldsFunc(s, sep) {
		name, raw, ok := strings.Cut(f, "=")
		if !ok || name == "" {
			return nil, fmt.Errorf("%q: want model=url", f)
		}
		if _, dup := routes[name]; dup {
			return nil, fmt.Errorf("model %q listed twice", name)
		}
		u, err := url.Parse(raw)
		if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
			return nil, fmt.Errorf("%q: invalid upstream URL", f)
		}
		routes[name] = u
	}
	return routes, nil
}

func sortedNames(routes map[string]*url.URL) []string {
	names := make([]string, 0, len(routes))
	for n := range routes {
		names = append(names, n)
	}
	sort.Strings(names)
	return names
}

// upstreamKey holds the routed upstream (*url.URL) in a request's context.
type upstreamKey struct{}

// newHandler proxies everything to a single upstream (no routing).
func newHandler(upstream *url.URL, interval time.Duration) http.Handler {
	return newRoutingHandler(upstream, nil, interval)
}

// newRoutingHandler proxies to def or, for an inference request whose
// "model" is in routes, to that model's upstream. With no routes it is a
// plain single-upstream proxy.
func newRoutingHandler(def *url.URL, routes map[string]*url.URL, interval time.Duration) http.Handler {
	rp := &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			u, ok := pr.In.Context().Value(upstreamKey{}).(*url.URL)
			if !ok {
				u = def
			}
			pr.SetURL(u)
			pr.Out.Host = pr.In.Host // same Host header the server saw from cloudflared before
		},
		FlushInterval: -1, // flush every write, so streamed tokens aren't held back
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			log.Printf("upstream error: %s %s: %v", r.Method, r.URL.Path, err)
			// A JSON body, so a client whose response was already committed
			// by padding still gets something parseable.
			w.Header().Set("Content-Type", "application/json; charset=utf-8")
			w.WriteHeader(http.StatusBadGateway)
			io.WriteString(w, `{"error":"upstream unavailable"}`)
		},
	}

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if len(routes) > 0 && r.Method == http.MethodGet && r.URL.Path == "/v1/models" {
			serveMergedModels(w, r, routes)
			return
		}
		pad, model, err := inspect(w, r)
		if err != nil {
			status := http.StatusBadRequest
			var mbe *http.MaxBytesError
			if errors.As(err, &mbe) {
				status = http.StatusRequestEntityTooLarge
			}
			http.Error(w, err.Error(), status)
			return
		}
		if len(routes) > 0 && model != "" {
			u, ok := routes[model]
			if !ok {
				writeJSON(w, http.StatusNotFound, map[string]any{"error": map[string]any{
					"message": fmt.Sprintf("model %q not found", model),
					"type":    "NotFoundError",
					"code":    http.StatusNotFound,
				}})
				return
			}
			r = r.WithContext(context.WithValue(r.Context(), upstreamKey{}, u))
		}
		if !pad {
			rp.ServeHTTP(w, r)
			return
		}

		pw := &padWriter{w: w, rc: http.NewResponseController(w), header: make(http.Header)}
		stop := make(chan struct{})
		done := make(chan struct{})
		go func() { pw.padEvery(interval, stop); close(done) }()
		start := time.Now()
		defer func() {
			close(stop)
			<-done
			if pw.pads > 0 {
				log.Printf("padded %s %s: %d keep-alive bytes, upstream status %d, %s",
					r.Method, r.URL.Path, pw.pads, pw.status, time.Since(start).Round(time.Millisecond))
			}
		}()
		rp.ServeHTTP(pw, r)
	})
}

// wantsPadding reports whether r is a non-streaming inference request.
func wantsPadding(w http.ResponseWriter, r *http.Request) (bool, error) {
	pad, _, err := inspect(w, r)
	return pad, err
}

// inspect reports whether r is a non-streaming inference request, and its
// "model" field. It buffers the body to read them, then restores it for the
// proxy. Other requests' bodies are not read.
func inspect(w http.ResponseWriter, r *http.Request) (pad bool, model string, err error) {
	if r.Method != http.MethodPost {
		return false, "", nil
	}
	streamDefault, ok := paddable[r.URL.Path]
	if !ok {
		return false, "", nil
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxBodyBytes))
	if err != nil {
		return false, "", err
	}
	r.Body = io.NopCloser(bytes.NewReader(body))
	r.ContentLength = int64(len(body))

	var req struct {
		Stream *bool  `json:"stream"`
		Model  string `json:"model"`
	}
	if err := json.Unmarshal(body, &req); err != nil {
		return false, "", nil // not JSON: let the upstream reject it with its usual error
	}
	stream := streamDefault
	if req.Stream != nil {
		stream = *req.Stream
	}
	return !stream, req.Model, nil
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	json.NewEncoder(w).Encode(v)
}

var modelsClient = &http.Client{Timeout: 30 * time.Second}

// serveMergedModels answers GET /v1/models with the models of every routed
// upstream, in route-name order. If any upstream fails it returns 502, so a
// partial list is never mistaken for the full one.
func serveMergedModels(w http.ResponseWriter, r *http.Request, routes map[string]*url.URL) {
	seen := make(map[string]bool)
	data := []json.RawMessage{}
	for _, name := range sortedNames(routes) {
		u := routes[name].JoinPath("/v1/models").String()
		if seen[u] {
			continue
		}
		seen[u] = true
		models, err := fetchModels(r.Context(), u)
		if err != nil {
			log.Printf("upstream error: GET %s: %v", u, err)
			writeJSON(w, http.StatusBadGateway, map[string]string{"error": "upstream unavailable"})
			return
		}
		data = append(data, models...)
	}
	writeJSON(w, http.StatusOK, map[string]any{"object": "list", "data": data})
}

func fetchModels(ctx context.Context, u string) ([]json.RawMessage, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return nil, err
	}
	resp, err := modelsClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("status %d", resp.StatusCode)
	}
	var list struct {
		Data []json.RawMessage `json:"data"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, maxBodyBytes)).Decode(&list); err != nil {
		return nil, err
	}
	return list.Data, nil
}

// padWriter wraps the client's ResponseWriter. Until the proxy writes the
// upstream status, padEvery may commit a 200 and write spaces. After that,
// the upstream status goes into a trailer and its headers are dropped.
type padWriter struct {
	mu          sync.Mutex
	w           http.ResponseWriter
	rc          *http.ResponseController
	header      http.Header // headers the proxy sets from the upstream response
	committed   bool        // we sent our own 200 before the upstream answered
	wroteHeader bool        // the upstream status has been handled
	status      int
	pads        int
}

func (p *padWriter) Header() http.Header { return p.header }

func (p *padWriter) WriteHeader(code int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.writeHeaderLocked(code)
}

func (p *padWriter) writeHeaderLocked(code int) {
	if p.wroteHeader {
		return
	}
	if code >= 100 && code < 200 {
		return // ignore informational responses
	}
	p.wroteHeader = true
	p.status = code
	if p.committed {
		p.w.Header().Set(upstreamStatusTrailer, strconv.Itoa(code))
		return
	}
	dst := p.w.Header()
	for k, v := range p.header {
		dst[k] = v
	}
	p.w.WriteHeader(code)
}

func (p *padWriter) Write(b []byte) (int, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.writeHeaderLocked(http.StatusOK)
	return p.w.Write(b)
}

// FlushError lets ReverseProxy's per-write flushes reach the client.
func (p *padWriter) FlushError() error {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.writeHeaderLocked(http.StatusOK)
	return p.rc.Flush()
}

func (p *padWriter) padEvery(interval time.Duration, stop <-chan struct{}) {
	t := time.NewTicker(interval)
	defer t.Stop()
	for {
		select {
		case <-stop:
			return
		case <-t.C:
			if !p.padOnce() {
				return
			}
		}
	}
}

// padOnce writes one space, committing the response first if needed. It
// returns false once padding is no longer possible or needed.
func (p *padWriter) padOnce() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.wroteHeader {
		return false
	}
	if !p.committed {
		h := p.w.Header()
		h.Set("Content-Type", "application/json; charset=utf-8")
		// no-transform: stop Cloudflare from compressing (and so buffering) the padding.
		h.Set("Cache-Control", "no-store, no-transform")
		h.Set("X-Accel-Buffering", "no")
		h.Set("Trailer", upstreamStatusTrailer)
		p.w.WriteHeader(http.StatusOK)
		p.committed = true
	}
	if _, err := p.w.Write([]byte{' '}); err != nil {
		return false
	}
	if err := p.rc.Flush(); err != nil {
		return false
	}
	p.pads++
	return true
}
