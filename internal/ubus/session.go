// Package ubus validates OpenWrt LuCI sessions through the local ubus CLI.
package ubus

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os/exec"
	"strings"
	"time"
)

type Session struct{ Socket string }

var errInvalidID = errors.New("invalid ubus session ID")

// New returns a session client. An empty socket uses the ubus CLI's default.
func New(socket string) *Session {
	return &Session{Socket: socket}
}

// Redeem consumes a short-lived rpcd session created by LuCI for this port
// and returns the parent LuCI session ID. rpcd only destroys a session once,
// so concurrent requests cannot redeem the same ticket twice.
func (s *Session) Redeem(ctx context.Context, ticket, port string) string {
	out, err := s.call(ctx, "get", ticket)
	if err != nil {
		return ""
	}
	var result struct {
		Values struct {
			Launch struct {
				Parent string `json:"parent"`
				Port   string `json:"port"`
			} `json:"rd450x_launch"`
		} `json:"values"`
	}
	if json.Unmarshal(out, &result) != nil {
		return ""
	}
	launch := result.Values.Launch
	if launch.Port != port || !validID(launch.Parent) {
		return ""
	}
	if _, err := s.call(ctx, "destroy", ticket); err != nil {
		return ""
	}
	return launch.Parent
}

// Valid checks the original LuCI login and write access to this app, which
// includes access to KVM input, power and virtual media.
func (s *Session) Valid(ctx context.Context, sid string) bool {
	out, err := s.call(ctx, "list", sid)
	return err == nil && canUseConsole(out)
}

func canUseConsole(out []byte) bool {
	var session struct {
		Data struct {
			Username string   `json:"username"`
			Token    string   `json:"token"`
			Pending  []string `json:"pending_auth_plugins"`
		} `json:"data"`
		ACLs struct {
			AccessGroups map[string][]string `json:"access-group"`
		} `json:"acls"`
	}
	if json.Unmarshal(out, &session) != nil || session.Data.Username == "" ||
		session.Data.Token == "" || len(session.Data.Pending) != 0 {
		return false
	}
	for _, permission := range session.ACLs.AccessGroups["luci-app-rd450x"] {
		if permission == "write" {
			return true
		}
	}
	return false
}

func validID(sid string) bool {
	if len(sid) != 32 || sid == strings.Repeat("0", 32) {
		return false
	}
	_, err := hex.DecodeString(sid)
	return err == nil
}

func (s *Session) call(ctx context.Context, method, sid string) ([]byte, error) {
	if !validID(sid) {
		return nil, errInvalidID
	}
	msg, err := json.Marshal(map[string]string{"ubus_rpc_session": sid})
	if err != nil {
		return nil, err
	}
	var args []string
	if s.Socket != "" {
		args = append(args, "-s", s.Socket)
	}
	args = append(args, "call", "session", method, string(msg))
	ctx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	return exec.CommandContext(ctx, "ubus", args...).Output()
}
