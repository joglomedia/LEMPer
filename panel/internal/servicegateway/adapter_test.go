package servicegateway

import (
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
)

func TestAdapterEnvironmentExitCodesAndOutputLimits(t *testing.T) {
	t.Setenv("SERVICES_TEST_PRIVATE", "must not be inherited")
	a := commandAdapter{installation: strings.Repeat("a", 64)}
	path := filepath.Join(t.TempDir(), adapterName)
	const wire = `{"service":"nginx","generation":1,"revision":"","validation":"invalid","health":"active","sites":[]}`
	for _, tc := range []struct {
		name, script string
		want         error
	}{
		{"fixed argv and environment", `[[ $# == 1 && $1 == review && -z $SERVICES_TEST_PRIVATE && $PWD == / ]] || exit 1
[[ $LEMPER_PANEL_INSTALLATION == ` + a.installation + ` && $(cat) == '{"subject":"provider"}' ]] || exit 1
echo 'private config diagnostic' >&2
printf '%s' '` + wire + `'`, nil},
		{"denied", "echo private >&2; exit 3", servicejobs.ErrDenied},
		{"conflict", "exit 4", servicejobs.ErrConflict},
		{"busy", "exit 5", servicejobs.ErrBusy},
		{"unavailable", "exit 1", servicejobs.ErrUnavailable},
		{"diagnostic", "echo private", servicejobs.ErrUnavailable},
		{"unknown field", `printf '%s' '` + strings.Replace(wire, `"health":`, `"config":"private","health":`, 1) + `'`, servicejobs.ErrUnavailable},
		{"overflow", fmt.Sprintf("head -c %d /dev/zero", servicejobs.MaxResponse+1), servicejobs.ErrUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if err := os.WriteFile(path, []byte("#!/bin/bash\n"+tc.script+"\n"), 0700); err != nil {
				t.Fatal(err)
			}
			var result servicejobs.Review
			input := servicejobs.ReviewRequest{Subject: "provider"}
			err := a.runCommand(t.Context(), time.Second, path, "review", input, &result)
			if err != tc.want || (err == nil && !result.Valid()) {
				t.Fatal("unexpected adapter response")
			}
		})
	}
}

func TestGatewayRejectsUntrustedListenerOrInstallation(t *testing.T) {
	path := filepath.Join(t.TempDir(), "unexpected.sock")
	listener, err := net.Listen("unix", path)
	if err != nil {
		t.Fatal(err)
	}
	if err := Serve(listener); err == nil {
		t.Fatal("served via an untrusted listener")
	}
	for _, installation := range []string{"", "mismatched-installation"} {
		adapter := commandAdapter{installation: installation}
		if _, err := adapter.Review(t.Context(), "provider"); err != servicejobs.ErrDenied {
			t.Error("did not fence review against the gateway installation")
		}
		if _, err := adapter.Reload(t.Context(), servicejobs.Submission{}); err != servicejobs.ErrDenied {
			t.Error("did not fence reload against the gateway installation")
		}
	}
}
