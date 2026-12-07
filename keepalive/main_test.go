package main

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"
)

const testInterval = 50 * time.Millisecond

// fakeOllama answers after delay with status and body, and records the
// request body it received.
func fakeOllama(t *testing.T, delay time.Duration, status int, body string) (*httptest.Server, chan string) {
	t.Helper()
	got := make(chan string, 1)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		b, _ := io.ReadAll(r.Body)
		got <- string(b)
		select {
		case <-time.After(delay):
		case <-r.Context().Done():
			return
		}
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		w.WriteHeader(status)
		io.WriteString(w, body)
	}))
	t.Cleanup(srv.Close)
	return srv, got
}

func proxyTo(t *testing.T, upstream string) *httptest.Server {
	t.Helper()
	u, err := url.Parse(upstream)
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(newHandler(u, testInterval))
	t.Cleanup(srv.Close)
	return srv
}

func post(t *testing.T, base, path, body string) (*http.Response, string) {
	t.Helper()
	resp, err := http.Post(base+path, "application/json", strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	return resp, string(b)
}

func TestFastNonStreamingPassesThrough(t *testing.T) {
	up, got := fakeOllama(t, 0, http.StatusNotFound, `{"error":"model not found"}`)
	px := proxyTo(t, up.URL)

	req := `{"model":"m","prompt":"hi","stream":false}`
	resp, body := post(t, px.URL, "/api/generate", req)
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("status = %d, want 404", resp.StatusCode)
	}
	if body != `{"error":"model not found"}` {
		t.Fatalf("body = %q", body)
	}
	if g := <-got; g != req {
		t.Fatalf("upstream got body %q, want %q", g, req)
	}
}

func TestSlowNonStreamingIsPadded(t *testing.T) {
	want := `{"model":"m","response":"hello","done":true}`
	up, got := fakeOllama(t, 6*testInterval, http.StatusOK, want)
	px := proxyTo(t, up.URL)

	req := `{"model":"m","prompt":"hi","stream":false}`
	resp, body := post(t, px.URL, "/api/generate", req)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d, want 200", resp.StatusCode)
	}
	pad := len(body) - len(strings.TrimLeft(body, " "))
	if pad < 2 {
		t.Fatalf("got %d padding bytes, want several; body %q", pad, body)
	}
	if strings.TrimLeft(body, " ") != want {
		t.Fatalf("body after padding = %q, want %q", strings.TrimLeft(body, " "), want)
	}
	var v map[string]any
	if err := json.Unmarshal([]byte(body), &v); err != nil {
		t.Fatalf("padded body is not valid JSON: %v", err)
	}
	if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(ct, "application/json") {
		t.Fatalf("Content-Type = %q", ct)
	}
	if cc := resp.Header.Get("Cache-Control"); !strings.Contains(cc, "no-transform") {
		t.Fatalf("Cache-Control = %q, want no-transform", cc)
	}
	if s := resp.Trailer.Get(upstreamStatusTrailer); s != "200" {
		t.Fatalf("%s trailer = %q, want 200", upstreamStatusTrailer, s)
	}
	if g := <-got; g != req {
		t.Fatalf("upstream got body %q, want %q", g, req)
	}
}

func TestSlowErrorAfterPaddingReportsStatusInTrailer(t *testing.T) {
	up, _ := fakeOllama(t, 4*testInterval, http.StatusInternalServerError, `{"error":"out of memory"}`)
	px := proxyTo(t, up.URL)

	resp, body := post(t, px.URL, "/v1/chat/completions", `{"model":"m","messages":[]}`)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d, want 200 (committed by padding)", resp.StatusCode)
	}
	if strings.TrimSpace(body) != `{"error":"out of memory"}` {
		t.Fatalf("body = %q", body)
	}
	if s := resp.Trailer.Get(upstreamStatusTrailer); s != "500" {
		t.Fatalf("%s trailer = %q, want 500", upstreamStatusTrailer, s)
	}
}

func TestStreamingIsNotPadded(t *testing.T) {
	cases := []struct{ path, body string }{
		{"/api/generate", `{"model":"m","prompt":"hi"}`}, // native API streams by default
		{"/api/chat", `{"model":"m","messages":[],"stream":true}`},
		{"/v1/chat/completions", `{"model":"m","messages":[],"stream":true}`},
	}
	for _, c := range cases {
		t.Run(c.path, func(t *testing.T) {
			up, _ := fakeOllama(t, 4*testInterval, http.StatusTeapot, `{"x":1}`)
			px := proxyTo(t, up.URL)
			resp, body := post(t, px.URL, c.path, c.body)
			if resp.StatusCode != http.StatusTeapot || body != `{"x":1}` {
				t.Fatalf("got %d %q, want untouched 418 {\"x\":1}", resp.StatusCode, body)
			}
		})
	}
}

func TestOtherEndpointsAreNotPadded(t *testing.T) {
	up, _ := fakeOllama(t, 4*testInterval, http.StatusOK, `{"models":[]}`)
	px := proxyTo(t, up.URL)
	resp, err := http.Get(px.URL + "/api/tags")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(resp.Body)
	if string(b) != `{"models":[]}` {
		t.Fatalf("body = %q", b)
	}
}

func TestStreamedChunksAreFlushedImmediately(t *testing.T) {
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/x-ndjson")
		io.WriteString(w, "{\"n\":1}\n")
		w.(http.Flusher).Flush()
		time.Sleep(10 * testInterval)
		io.WriteString(w, "{\"n\":2}\n")
	}))
	t.Cleanup(up.Close)
	px := proxyTo(t, up.URL)

	resp, err := http.Post(px.URL+"/api/chat", "application/json", strings.NewReader(`{"model":"m"}`))
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	start := time.Now()
	buf := make([]byte, 64)
	n, err := resp.Body.Read(buf)
	if err != nil {
		t.Fatal(err)
	}
	if string(buf[:n]) != "{\"n\":1}\n" {
		t.Fatalf("first chunk = %q", buf[:n])
	}
	if time.Since(start) > 5*testInterval {
		t.Fatalf("first chunk took %s; it was buffered", time.Since(start))
	}
}

func TestClientCancelReachesUpstream(t *testing.T) {
	canceled := make(chan struct{})
	testDone := make(chan struct{})
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// Read the body like a real server does: net/http only watches for
		// the client going away (and cancels r.Context()) once the request
		// body has been read to EOF.
		io.Copy(io.Discard, r.Body)
		select {
		case <-r.Context().Done():
			close(canceled)
		case <-testDone: // don't block up.Close if the test already failed
		}
	}))
	t.Cleanup(up.Close)
	// Cleanups run last-in first-out: release the handler before up.Close.
	t.Cleanup(func() { close(testDone) })
	px := proxyTo(t, up.URL)

	ctx, cancel := context.WithCancel(context.Background())
	req, _ := http.NewRequestWithContext(ctx, http.MethodPost, px.URL+"/api/generate",
		strings.NewReader(`{"model":"m","stream":false}`))
	go func() {
		time.Sleep(3 * testInterval) // after padding has started
		cancel()
	}()
	if resp, err := http.DefaultClient.Do(req); err == nil {
		io.Copy(io.Discard, resp.Body) // returns once the client context is canceled
		resp.Body.Close()
	}
	select {
	case <-canceled:
	case <-time.After(2 * time.Second):
		t.Fatal("upstream request was not canceled when the client went away")
	}
}

func TestUpstreamDownGivesJSON502(t *testing.T) {
	up := httptest.NewServer(http.NotFoundHandler())
	addr := up.URL
	up.Close()
	px := proxyTo(t, addr)

	resp, body := post(t, px.URL, "/api/generate", `{"model":"m","stream":false}`)
	if resp.StatusCode != http.StatusBadGateway {
		t.Fatalf("status = %d, want 502", resp.StatusCode)
	}
	if !json.Valid([]byte(body)) {
		t.Fatalf("body is not JSON: %q", body)
	}
}

// Checked on wantsPadding directly: over a real connection the server may
// close before the client finishes sending, which makes the client side racy.
func TestOversizedBodyRejected(t *testing.T) {
	big := `{"model":"m","prompt":"` + strings.Repeat("a", maxBodyBytes) + `"}`
	r := httptest.NewRequest(http.MethodPost, "/api/generate", strings.NewReader(big))
	_, err := wantsPadding(httptest.NewRecorder(), r)
	var mbe *http.MaxBytesError
	if !errors.As(err, &mbe) {
		t.Fatalf("err = %v, want *http.MaxBytesError", err)
	}
}

func TestWantsPadding(t *testing.T) {
	cases := []struct {
		method, path, body string
		want               bool
	}{
		{"POST", "/api/generate", `{"stream":false}`, true},
		{"POST", "/api/generate", `{}`, false},
		{"POST", "/api/chat", `{"stream":false}`, true},
		{"POST", "/api/embed", `{"input":"x"}`, true},
		{"POST", "/v1/chat/completions", `{}`, true},
		{"POST", "/v1/chat/completions", `{"stream":true}`, false},
		{"POST", "/api/show", `{"model":"m"}`, false},
		{"POST", "/api/generate", `not json`, false},
		{"GET", "/api/tags", ``, false},
	}
	for _, c := range cases {
		r := httptest.NewRequest(c.method, c.path, strings.NewReader(c.body))
		got, err := wantsPadding(httptest.NewRecorder(), r)
		if err != nil {
			t.Fatalf("%s %s %s: %v", c.method, c.path, c.body, err)
		}
		if got != c.want {
			t.Errorf("%s %s %s: got %v, want %v", c.method, c.path, c.body, got, c.want)
		}
		if c.method == "POST" {
			if b, _ := io.ReadAll(r.Body); string(b) != c.body {
				t.Errorf("%s %s: body not restored: %q", c.method, c.path, b)
			}
		}
	}
}

// fakeVLLM answers every request with a JSON body naming itself, and serves
// /v1/models with the given model ids.
func fakeVLLM(t *testing.T, name string, models ...string) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.Method == http.MethodGet && r.URL.Path == "/v1/models" {
			data := make([]map[string]string, 0, len(models))
			for _, m := range models {
				data = append(data, map[string]string{"id": m, "object": "model"})
			}
			json.NewEncoder(w).Encode(map[string]any{"object": "list", "data": data})
			return
		}
		b, _ := io.ReadAll(r.Body)
		json.NewEncoder(w).Encode(map[string]string{"server": name, "path": r.URL.Path, "body": string(b)})
	}))
	t.Cleanup(srv.Close)
	return srv
}

func routedProxy(t *testing.T, def string, routes string) *httptest.Server {
	t.Helper()
	u, err := url.Parse(def)
	if err != nil {
		t.Fatal(err)
	}
	r, err := parseRoutes(routes)
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(newRoutingHandler(u, r, testInterval))
	t.Cleanup(srv.Close)
	return srv
}

func get(t *testing.T, u string) (*http.Response, string) {
	t.Helper()
	resp, err := http.Get(u)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		t.Fatal(err)
	}
	return resp, string(b)
}

func servedBy(t *testing.T, body string) string {
	t.Helper()
	var v struct {
		Server string `json:"server"`
	}
	if err := json.Unmarshal([]byte(strings.TrimSpace(body)), &v); err != nil {
		t.Fatalf("body %q: %v", body, err)
	}
	return v.Server
}

func TestRoutesByModel(t *testing.T) {
	a := fakeVLLM(t, "a", "qwen")
	b := fakeVLLM(t, "b", "llama")
	px := routedProxy(t, a.URL, "qwen="+a.URL+", llama="+b.URL)

	for _, c := range []struct{ path, body, want string }{
		{"/v1/chat/completions", `{"model":"qwen","messages":[]}`, "a"},
		{"/v1/chat/completions", `{"model":"llama","messages":[]}`, "b"},
		{"/v1/completions", `{"model":"llama","prompt":"hi","stream":true}`, "b"},
		{"/v1/embeddings", `{"model":"llama","input":"x"}`, "b"},
		// No model: default upstream.
		{"/v1/chat/completions", `{"messages":[]}`, "a"},
		// Not an inference path: default upstream, body not inspected.
		{"/tokenize", `{"model":"llama","prompt":"x"}`, "a"},
	} {
		resp, body := post(t, px.URL, c.path, c.body)
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("%s %s: status %d", c.path, c.body, resp.StatusCode)
		}
		if got := servedBy(t, body); got != c.want {
			t.Errorf("%s %s: served by %q, want %q", c.path, c.body, got, c.want)
		}
	}
}

func TestRoutedSlowRequestIsPadded(t *testing.T) {
	a := fakeVLLM(t, "a", "qwen")
	slow, got := fakeOllama(t, 3*testInterval, http.StatusOK, `{"server":"slow"}`)
	px := routedProxy(t, a.URL, "qwen="+a.URL+" big="+slow.URL)

	req := `{"model":"big","messages":[]}`
	resp, body := post(t, px.URL, "/v1/chat/completions", req)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d", resp.StatusCode)
	}
	if !strings.HasPrefix(body, " ") {
		t.Fatalf("body %q not padded", body)
	}
	if servedBy(t, body) != "slow" {
		t.Fatalf("body %q not from the routed upstream", body)
	}
	if g := <-got; g != req {
		t.Fatalf("upstream got body %q, want %q", g, req)
	}
}

func TestUnknownModelIs404(t *testing.T) {
	a := fakeVLLM(t, "a", "qwen")
	px := routedProxy(t, a.URL, "qwen="+a.URL)

	resp, body := post(t, px.URL, "/v1/chat/completions", `{"model":"nope","messages":[]}`)
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("status = %d, want 404", resp.StatusCode)
	}
	var v struct {
		Error struct {
			Message string `json:"message"`
			Code    int    `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal([]byte(body), &v); err != nil {
		t.Fatalf("body %q: %v", body, err)
	}
	if v.Error.Code != 404 || !strings.Contains(v.Error.Message, "nope") {
		t.Fatalf("error = %+v", v.Error)
	}
}

func TestWithoutRoutesModelIsIgnored(t *testing.T) {
	a := fakeVLLM(t, "a")
	px := proxyTo(t, a.URL)

	resp, body := post(t, px.URL, "/v1/chat/completions", `{"model":"anything","messages":[]}`)
	if resp.StatusCode != http.StatusOK || servedBy(t, body) != "a" {
		t.Fatalf("status %d, body %q", resp.StatusCode, body)
	}
	// /v1/models is passed through, not merged.
	resp, body = get(t, px.URL+"/v1/models")
	if resp.StatusCode != http.StatusOK || !strings.Contains(body, `"data":[]`) {
		t.Fatalf("status %d, body %q", resp.StatusCode, body)
	}
}

func TestModelsAreMerged(t *testing.T) {
	a := fakeVLLM(t, "a", "qwen")
	b := fakeVLLM(t, "b", "llama", "llama-alias")
	// Two names on one upstream must not list its models twice.
	px := routedProxy(t, a.URL, "qwen="+a.URL+" llama="+b.URL+" llama-alias="+b.URL)

	resp, body := get(t, px.URL+"/v1/models")
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d, body %q", resp.StatusCode, body)
	}
	var list struct {
		Object string `json:"object"`
		Data   []struct {
			ID string `json:"id"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(body), &list); err != nil {
		t.Fatalf("body %q: %v", body, err)
	}
	var ids []string
	for _, d := range list.Data {
		ids = append(ids, d.ID)
	}
	// Route-name order: llama, llama-alias (same upstream, skipped), qwen.
	if list.Object != "list" || strings.Join(ids, ",") != "llama,llama-alias,qwen" {
		t.Fatalf("object %q, ids %v", list.Object, ids)
	}
}

func TestModelsMergeFailsIfAnUpstreamIsDown(t *testing.T) {
	a := fakeVLLM(t, "a", "qwen")
	down := httptest.NewServer(http.NotFoundHandler())
	addr := down.URL
	down.Close()
	px := routedProxy(t, a.URL, "qwen="+a.URL+" gone="+addr)

	resp, body := get(t, px.URL+"/v1/models")
	if resp.StatusCode != http.StatusBadGateway {
		t.Fatalf("status = %d, want 502", resp.StatusCode)
	}
	if !json.Valid([]byte(body)) {
		t.Fatalf("body is not JSON: %q", body)
	}
}

func TestParseRoutes(t *testing.T) {
	r, err := parseRoutes("")
	if err != nil || len(r) != 0 {
		t.Fatalf("empty: %v, %v", r, err)
	}
	r, err = parseRoutes(" a=http://vllm-a:8000,b=http://vllm-b:8000\n c=https://x/y ")
	if err != nil {
		t.Fatal(err)
	}
	if len(r) != 3 || r["a"].Host != "vllm-a:8000" || r["c"].Path != "/y" {
		t.Fatalf("routes = %v", r)
	}
	for _, bad := range []string{
		"a",
		"=http://x:1",
		"a=",
		"a=vllm-a:8000",
		"a=ftp://x",
		"a=http://",
		"a=http://x:1 a=http://y:1",
	} {
		if _, err := parseRoutes(bad); err == nil {
			t.Errorf("parseRoutes(%q): want error", bad)
		}
	}
}

func TestInspectReadsModel(t *testing.T) {
	r := httptest.NewRequest(http.MethodPost, "/v1/chat/completions", strings.NewReader(`{"model":"m","stream":true}`))
	pad, model, err := inspect(httptest.NewRecorder(), r)
	if err != nil || pad || model != "m" {
		t.Fatalf("pad %v, model %q, err %v", pad, model, err)
	}
}
