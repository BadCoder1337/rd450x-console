package webui

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

func TestSessionQueryExchangeAndCookie(t *testing.T) {
	s := testSession(time.Minute)
	inner := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(204) })
	h := s.Wrap(inner)

	// First contact with ?auth=good → allowed and a session cookie is issued.
	w := httptest.NewRecorder()
	h.ServeHTTP(w, httptest.NewRequest("GET", "/vnc.html?auth=good", nil))
	if w.Code != http.StatusSeeOther {
		t.Fatalf("valid ?auth= must redirect, got %d", w.Code)
	}
	cookies := w.Result().Cookies()
	if len(cookies) == 0 || cookies[0].Value == "" {
		t.Fatal("expected a session cookie to be set")
	}
	tok := cookies[0].Value

	// Subsequent requests carry the cookie (no ?auth=) and are allowed.
	w2 := httptest.NewRecorder()
	r2 := httptest.NewRequest("GET", "/app/ui.js", nil)
	r2.AddCookie(&http.Cookie{Name: "rd450x_session", Value: tok})
	h.ServeHTTP(w2, r2)
	if w2.Code != 204 {
		t.Fatalf("session cookie must be accepted, got %d", w2.Code)
	}

	// Invalid token → 401, no cookie.
	w3 := httptest.NewRecorder()
	h.ServeHTTP(w3, httptest.NewRequest("GET", "/vnc.html?auth=bad", nil))
	if w3.Code != http.StatusUnauthorized {
		t.Fatalf("invalid token must be rejected, got %d", w3.Code)
	}

	// No cookie and no token → 401.
	w4 := httptest.NewRecorder()
	h.ServeHTTP(w4, httptest.NewRequest("GET", "/app/ui.js", nil))
	if w4.Code != http.StatusUnauthorized {
		t.Fatalf("missing credentials must be rejected, got %d", w4.Code)
	}

	// A forged cookie → 401.
	w5 := httptest.NewRecorder()
	r5 := httptest.NewRequest("GET", "/", nil)
	r5.AddCookie(&http.Cookie{Name: "rd450x_session", Value: "forged"})
	h.ServeHTTP(w5, r5)
	if w5.Code != http.StatusUnauthorized {
		t.Fatalf("forged cookie must be rejected, got %d", w5.Code)
	}
}

func TestSessionExpiry(t *testing.T) {
	s := testSession(-time.Second)
	h := s.Wrap(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { w.WriteHeader(204) }))

	w := httptest.NewRecorder()
	h.ServeHTTP(w, httptest.NewRequest("GET", "/vnc.html?auth=good", nil))
	tok := w.Result().Cookies()[0].Value

	w2 := httptest.NewRecorder()
	r2 := httptest.NewRequest("GET", "/", nil)
	r2.AddCookie(&http.Cookie{Name: "rd450x_session", Value: tok})
	h.ServeHTTP(w2, r2)
	if w2.Code != http.StatusUnauthorized {
		t.Fatalf("expired cookie must be rejected, got %d", w2.Code)
	}
}

func testSession(ttl time.Duration) *Session {
	return NewSession(func(_ context.Context, ticket string) string {
		if ticket == "good" {
			return "parent"
		}
		return ""
	}, func(_ context.Context, session string) bool {
		return session == "parent"
	}, "rd450x_session", ttl)
}
