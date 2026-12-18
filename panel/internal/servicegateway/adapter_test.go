package servicegateway

import (
	"encoding/json/v2"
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

func TestAdapterAllowsBoundedPolicyRequests(t *testing.T) {
	a := commandAdapter{installation: strings.Repeat("a", 64)}
	path := filepath.Join(t.TempDir(), adapterName)
	script := "#!/bin/bash\ncat >/dev/null\nprintf '%s' '{\"rules\":[],\"current_ports\":[],\"warnings\":[]}'\n"
	if err := os.WriteFile(path, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	rules := make([]servicejobs.FirewallPolicyRule, servicejobs.MaxPolicyRules)
	for i := range rules {
		sources := make([]string, servicejobs.MaxPolicySources)
		for j := range sources {
			sources[j] = fmt.Sprintf("198.51.100.%d/32", i*servicejobs.MaxPolicySources+j)
		}
		rules[i] = servicejobs.FirewallPolicyRule{Protocol: "tcp", Port: uint16(i + 1), Sources: sources}
	}
	input := servicejobs.FirewallPolicyReviewRequest{Subject: "provider", Rules: rules}
	wire, err := json.Marshal(input)
	if err != nil || len(wire) <= servicejobs.MaxRequest || len(wire) > servicejobs.MaxPolicyRequest {
		t.Fatal("the policy fixture does not exercise the wider bound")
	}
	var result servicejobs.FirewallPolicyReview
	if err := a.runCommandLimit(t.Context(), time.Second, path, "firewall-policy-review", input, &result, servicejobs.MaxPolicyRequest); err != nil {
		t.Fatal("the policy request was rejected by its own bound")
	}
	if err := a.runCommandLimit(t.Context(), time.Second, path, "firewall-policy-review", input, &result, servicejobs.MaxRequest); err != servicejobs.ErrUnavailable {
		t.Fatal("the policy request was not fenced by the smaller bound")
	}
}

func TestAdapterAllowsBoundedPolicyApplyRequests(t *testing.T) {
	a := commandAdapter{installation: strings.Repeat("a", 64)}
	path := filepath.Join(t.TempDir(), adapterName)
	script := "#!/bin/bash\n[[ $1 == firewall-policy-apply ]] || exit 1\ncat >/dev/null\nprintf '%s' '{}'\n"
	if err := os.WriteFile(path, []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	rules := make([]servicejobs.FirewallPolicyRule, servicejobs.MaxPolicyRules)
	for i := range rules {
		sources := make([]string, servicejobs.MaxPolicySources)
		for j := range sources {
			sources[j] = fmt.Sprintf("198.51.100.%d/32", i*servicejobs.MaxPolicySources+j)
		}
		rules[i] = servicejobs.FirewallPolicyRule{Protocol: "tcp", Port: uint16(i + 1), Sources: sources}
	}
	input := servicejobs.FirewallPolicyApplyRequest{
		Subject: "provider", Generation: 7, RequestID: strings.Repeat("a", 64),
		CandidateRevision: strings.Repeat("b", 64), Rules: rules,
	}
	wire, err := json.Marshal(input)
	if err != nil || len(wire) <= servicejobs.MaxRequest || len(wire) >= servicejobs.MaxPolicyApplyRequest {
		t.Fatal("the policy apply fixture does not exercise the wider bound")
	}
	var result servicejobs.FirewallPolicyApplyResult
	if err := a.runCommandLimit(t.Context(), time.Second, path, "firewall-policy-apply", input, &result, servicejobs.MaxPolicyApplyRequest); err != nil {
		t.Fatal("the policy apply request was rejected by its own bound")
	}
	if err := a.runCommandLimit(t.Context(), time.Second, path, "firewall-policy-apply", input, &result, len(wire)-1); err != servicejobs.ErrUnavailable {
		t.Fatal("the policy apply request was not fenced at its wire size")
	}
}
