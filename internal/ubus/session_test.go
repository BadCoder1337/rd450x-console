package ubus

import "testing"

func TestConsoleSessionLoggedIn(t *testing.T) {
	out := []byte(`{
		"data": {
			"token": "c3aedf73bdfaa6de44873bf25595ed13",
			"username": "root"
		},
		"acls": {"access-group": {"luci-app-rd450x": ["read", "write"]}}
	}`)
	if !canUseConsole(out) {
		t.Fatal("LuCI session with app write access must be accepted")
	}
}

func TestConsoleSessionAnonymous(t *testing.T) {
	out := []byte(`{
		"data": {
			"rollback": {}
		}
	}`)
	if canUseConsole(out) {
		t.Fatal("anonymous session must be rejected")
	}
}

func TestConsoleSessionError(t *testing.T) {
	if canUseConsole([]byte("Command failed: Permission denied")) {
		t.Fatal("non-JSON error output must be rejected")
	}
}
