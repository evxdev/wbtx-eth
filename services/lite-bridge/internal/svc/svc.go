// Package svc provides the small operational surface every lite-bridge
// daemon exposes identically (LITE-SPEC §7.13 monitor requirements,
// ARCHITECTURE.md "Every daemon: structured JSON logs, /healthz,
// /metrics"): a structured slog logger, a liveness/health HTTP endpoint,
// and a minimal Prometheus-text-exposition metrics counter/gauge registry.
// None of this is bridge-specific — it is intentionally the same tiny
// building block cmd/lite-btx-watcher, cmd/lite-redeem-watcher,
// cmd/lite-btx-releaser, cmd/lite-payout-watcher, cmd/lite-validator,
// cmd/lite-aggregator, cmd/lite-checkpoint-emitter, and
// cmd/lite-reserve-reporter all wire the same way.
package svc

import (
	"encoding/json"
	"fmt"
	"log/slog"
	"net/http"
	"os"
	"sort"
	"sync"
	"sync/atomic"
	"time"
)

// NewLogger returns a structured slog.Logger. format is "json" (the
// default/production format) or "text" (human-readable, local dev); any
// other value falls back to "json".
func NewLogger(format string) *slog.Logger {
	opts := &slog.HandlerOptions{Level: slog.LevelInfo}
	if format == "text" {
		return slog.New(slog.NewTextHandler(os.Stdout, opts))
	}
	return slog.New(slog.NewJSONHandler(os.Stdout, opts))
}

// HealthStatus is the /healthz response shape.
type HealthStatus struct {
	Status  string            `json:"status"` // "ok" or "degraded"
	Details map[string]string `json:"details,omitempty"`
}

// HealthCheck reports this daemon's current health. Returning a non-nil
// error means "degraded" (HTTP 503); the error's message becomes a detail.
type HealthCheck func() error

// Metrics is a minimal thread-safe counter/gauge registry rendered as
// Prometheus text exposition format — enough for the lite bridge's own
// monitor daemon (LITE-SPEC §7.13) to scrape without pulling in the full
// client_golang dependency tree.
type Metrics struct {
	mu       sync.Mutex
	counters map[string]*uint64
	gauges   map[string]*int64
}

// NewMetrics creates an empty Metrics registry.
func NewMetrics() *Metrics {
	return &Metrics{counters: map[string]*uint64{}, gauges: map[string]*int64{}}
}

// Counter returns (creating if needed) a named monotonic counter.
func (m *Metrics) Counter(name string) *uint64 {
	m.mu.Lock()
	defer m.mu.Unlock()
	c, ok := m.counters[name]
	if !ok {
		var v uint64
		c = &v
		m.counters[name] = c
	}
	return c
}

// IncCounter increments a named counter by 1.
func (m *Metrics) IncCounter(name string) {
	atomic.AddUint64(m.Counter(name), 1)
}

// AddCounter increments a named counter by delta.
func (m *Metrics) AddCounter(name string, delta uint64) {
	atomic.AddUint64(m.Counter(name), delta)
}

// Gauge returns (creating if needed) a named gauge.
func (m *Metrics) Gauge(name string) *int64 {
	m.mu.Lock()
	defer m.mu.Unlock()
	g, ok := m.gauges[name]
	if !ok {
		var v int64
		g = &v
		m.gauges[name] = g
	}
	return g
}

// SetGauge sets a named gauge's value.
func (m *Metrics) SetGauge(name string, v int64) {
	atomic.StoreInt64(m.Gauge(name), v)
}

// WriteTo renders every counter/gauge as Prometheus text exposition format,
// in a stable (sorted-by-name) order.
func (m *Metrics) WriteTo(w http.ResponseWriter) {
	m.mu.Lock()
	names := make([]string, 0, len(m.counters)+len(m.gauges))
	for n := range m.counters {
		names = append(names, "counter:"+n)
	}
	for n := range m.gauges {
		names = append(names, "gauge:"+n)
	}
	sort.Strings(names)
	w.Header().Set("content-type", "text/plain; version=0.0.4")
	for _, key := range names {
		kind, name, _ := cutPrefix(key)
		if kind == "counter" {
			fmt.Fprintf(w, "%s %d\n", name, atomic.LoadUint64(m.counters[name]))
		} else {
			fmt.Fprintf(w, "%s %d\n", name, atomic.LoadInt64(m.gauges[name]))
		}
	}
	m.mu.Unlock()
}

// cutPrefix splits a "kind:name" registry key into (kind, name, ok).
func cutPrefix(key string) (kind, name string, ok bool) {
	for i := 0; i < len(key); i++ {
		if key[i] == ':' {
			return key[:i], key[i+1:], true
		}
	}
	return "", key, false
}

// Server bundles /healthz and /metrics into one http.Server a daemon can
// start in a background goroutine.
type Server struct {
	Addr    string
	Metrics *Metrics
	Health  HealthCheck
}

// NewServer creates a Server. health may be nil (always healthy).
func NewServer(addr string, metrics *Metrics, health HealthCheck) *Server {
	if health == nil {
		health = func() error { return nil }
	}
	return &Server{Addr: addr, Metrics: metrics, Health: health}
}

// ListenAndServe starts the HTTP server (blocking) — call in a goroutine.
func (s *Server) ListenAndServe() error {
	mux := http.NewServeMux()
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		if err := s.Health(); err != nil {
			w.WriteHeader(http.StatusServiceUnavailable)
			_ = json.NewEncoder(w).Encode(HealthStatus{Status: "degraded", Details: map[string]string{"error": err.Error()}})
			return
		}
		w.WriteHeader(http.StatusOK)
		_ = json.NewEncoder(w).Encode(HealthStatus{Status: "ok"})
	})
	mux.HandleFunc("/metrics", func(w http.ResponseWriter, r *http.Request) {
		if s.Metrics != nil {
			s.Metrics.WriteTo(w)
		}
	})
	srv := &http.Server{Addr: s.Addr, Handler: mux, ReadHeaderTimeout: 5 * time.Second}
	return srv.ListenAndServe()
}
