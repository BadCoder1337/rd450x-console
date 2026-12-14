package webui

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"net/http"
	"strings"
	"sync"
	"time"
)

type consoleSession struct {
	parent  string
	expires time.Time
}

// Session exchanges a one-time Launch ticket for a profile-scoped cookie.
// The parent LuCI session is checked on each request and while a WS is open.
type Session struct {
	redeem     func(context.Context, string) string
	validate   func(context.Context, string) bool
	cookieName string
	ttl        time.Duration

	mu     sync.Mutex
	tokens map[string]consoleSession
}

func NewSession(redeem func(context.Context, string) string, validate func(context.Context, string) bool, cookieName string, ttl time.Duration) *Session {
	return &Session{
		redeem:     redeem,
		validate:   validate,
		cookieName: cookieName,
		ttl:        ttl,
		tokens:     make(map[string]consoleSession),
	}
}

func (s *Session) Wrap(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Referrer-Policy", "no-referrer")
		if r.Method == http.MethodGet && r.URL.Path == "/vnc.html" {
			query := r.URL.Query()
			if ticket := query.Get("auth"); ticket != "" {
				parent := s.redeem(r.Context(), ticket)
				if parent == "" || !s.validate(r.Context(), parent) {
					http.Error(w, "unauthorized", http.StatusUnauthorized)
					return
				}
				http.SetCookie(w, &http.Cookie{
					Name:     s.cookieName,
					Value:    s.issue(parent),
					Path:     "/",
					HttpOnly: true,
					Secure:   true,
					MaxAge:   int(s.ttl.Seconds()),
					SameSite: http.SameSiteStrictMode,
				})
				query.Del("auth")
				target := "/vnc.html"
				if len(query) != 0 {
					target += "?" + query.Encode()
				}
				http.Redirect(w, r, target, http.StatusSeeOther)
				return
			}
		}

		cookie, err := r.Cookie(s.cookieName)
		if err != nil {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		parent := s.parent(cookie.Value)
		if parent == "" || !s.validate(r.Context(), parent) {
			http.Error(w, "unauthorized", http.StatusUnauthorized)
			return
		}
		if strings.EqualFold(r.Header.Get("Upgrade"), "websocket") {
			ctx, cancel := context.WithCancel(r.Context())
			defer cancel()
			go s.watch(ctx, cancel, parent)
			r = r.WithContext(ctx)
		}
		next.ServeHTTP(w, r)
	})
}

func (s *Session) issue(parent string) string {
	var b [16]byte
	_, _ = rand.Read(b[:])
	key := hex.EncodeToString(b[:])
	now := time.Now()
	s.mu.Lock()
	defer s.mu.Unlock()
	for tok, session := range s.tokens {
		if !now.Before(session.expires) {
			delete(s.tokens, tok)
		}
	}
	s.tokens[key] = consoleSession{parent: parent, expires: now.Add(s.ttl)}
	return key
}

func (s *Session) parent(key string) string {
	s.mu.Lock()
	session, ok := s.tokens[key]
	s.mu.Unlock()
	if !ok || !time.Now().Before(session.expires) {
		return ""
	}
	return session.parent
}

func (s *Session) watch(ctx context.Context, cancel context.CancelFunc, parent string) {
	t := time.NewTicker(30 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
			if !s.validate(ctx, parent) {
				cancel()
				return
			}
		}
	}
}
