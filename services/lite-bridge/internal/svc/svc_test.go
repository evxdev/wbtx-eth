package svc

import (
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestMetrics_CounterAndGauge(t *testing.T) {
	m := NewMetrics()
	m.IncCounter("deposits_emitted_total")
	m.AddCounter("deposits_emitted_total", 4)
	m.SetGauge("outbox_size", 7)

	rec := httptest.NewRecorder()
	m.WriteTo(rec)
	body := rec.Body.String()
	if !strings.Contains(body, "deposits_emitted_total 5") {
		t.Fatalf("metrics body missing counter line: %q", body)
	}
	if !strings.Contains(body, "outbox_size 7") {
		t.Fatalf("metrics body missing gauge line: %q", body)
	}
}

func TestServer_HealthzOK(t *testing.T) {
	mux := http.NewServeMux()
	s := NewServer("", NewMetrics(), nil)
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		if err := s.Health(); err != nil {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.WriteHeader(http.StatusOK)
	})
	req := httptest.NewRequest(http.MethodGet, "/healthz", nil)
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("healthz status = %d, want 200", rec.Code)
	}
}

func TestServer_HealthzDegraded(t *testing.T) {
	mux := http.NewServeMux()
	s := NewServer("", NewMetrics(), func() error { return errors.New("btxd unreachable") })
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, r *http.Request) {
		if err := s.Health(); err != nil {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.WriteHeader(http.StatusOK)
	})
	req := httptest.NewRequest(http.MethodGet, "/healthz", nil)
	rec := httptest.NewRecorder()
	mux.ServeHTTP(rec, req)
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("healthz status = %d, want 503", rec.Code)
	}
}

func TestNewLogger(t *testing.T) {
	if l := NewLogger("json"); l == nil {
		t.Fatal("NewLogger(json) returned nil")
	}
	if l := NewLogger("text"); l == nil {
		t.Fatal("NewLogger(text) returned nil")
	}
	if l := NewLogger("bogus"); l == nil {
		t.Fatal("NewLogger(bogus) returned nil")
	}
}
