package servicegateway

import (
	"context"
	"encoding/json/v2"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
)

const reviewBody = `{"subject":"provider"}`

var reloadBody = `{"subject":"provider","generation":2,"revision":"` + strings.Repeat("a", 64) + `","request_id":"` + strings.Repeat("b", 64) + `"}`

type stub struct {
	review func(context.Context, string) (servicejobs.Review, error)
	reload func(context.Context, servicejobs.Submission) (servicejobs.Result, error)
}

type firewallStub struct {
	stub
	firewall func(context.Context, servicejobs.FirewallReviewRequest) (servicejobs.FirewallReview, error)
	policy   func(context.Context, servicejobs.FirewallPolicyReviewRequest) (servicejobs.FirewallPolicyReview, error)
	apply    func(context.Context, servicejobs.FirewallPolicyApplyRequest) (servicejobs.FirewallPolicyApplyResult, error)
}

func (a stub) Review(ctx context.Context, subject string) (servicejobs.Review, error) {
	return a.review(ctx, subject)
}

func (a stub) Reload(ctx context.Context, s servicejobs.Submission) (servicejobs.Result, error) {
	return a.reload(ctx, s)
}

func (a firewallStub) FirewallReview(ctx context.Context, input servicejobs.FirewallReviewRequest) (servicejobs.FirewallReview, error) {
	return a.firewall(ctx, input)
}

func (a firewallStub) FirewallPolicyReview(ctx context.Context, input servicejobs.FirewallPolicyReviewRequest) (servicejobs.FirewallPolicyReview, error) {
	return a.policy(ctx, input)
}

func (a firewallStub) FirewallPolicyApply(ctx context.Context, input servicejobs.FirewallPolicyApplyRequest) (servicejobs.FirewallPolicyApplyResult, error) {
	return a.apply(ctx, input)
}

func request(ctx context.Context, path, body string) *http.Request {
	r := httptest.NewRequestWithContext(ctx, http.MethodPost, path, strings.NewReader(body))
	r.Host = "gateway"
	r.Header.Set("Content-Type", "application/json")
	return r
}

func response(h http.Handler, r *http.Request) *httptest.ResponseRecorder {
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

func TestServiceGatewayRejectsMalformedRequestsBeforeDispatch(t *testing.T) {
	// An invocation of either backend method fails this test.
	h := &handler{backend: stub{}, lifetime: t.Context(), active: make(chan struct{}, 1)}
	for _, tc := range []struct {
		path, body string
		status     int
	}{
		{servicejobs.ReviewPath + "?", reviewBody, 400}, {"/v1/nginx/%72eview", reviewBody, 404},
		{"/v1/nginx/restart", reviewBody, 404}, {"/v1/php/reload", reloadBody, 404},
		{servicejobs.ReviewPath, `{"subject":"provider","path":"/etc/example"}`, 400},
		{servicejobs.ReviewPath, `{"subject":"provider","subject":"other"}`, 400},
		{servicejobs.ReviewPath, `{"Subject":"provider"}`, 400},
		{servicejobs.ReviewPath, `{"subject":null}`, 400},
		{servicejobs.ReviewPath, reviewBody + "{}", 400},
		{servicejobs.ReviewPath, reviewBody + strings.Repeat(" ", servicejobs.MaxRequest), 400},
		{servicejobs.ReloadPath, strings.Replace(reloadBody, `"generation":2`, `"generation":2147483648`, 1), 400},
		{servicejobs.ReloadPath, strings.Replace(reloadBody, `"generation":2`, `"generation":2e0`, 1), 400},
		{servicejobs.ReloadPath, strings.Replace(reloadBody, `"revision"`, `"extra"`, 1), 400},
		{servicejobs.ReloadPath, strings.Replace(reloadBody, strings.Repeat("b", 64), "short", 1), 400},
	} {
		if got := response(h, request(t.Context(), tc.path, tc.body)); got.Code != tc.status || got.Body.Len() != 0 {
			t.Errorf("unexpected response to %s: status %d", tc.path, got.Code)
		}
	}
	for _, mutate := range []func(*http.Request){
		func(r *http.Request) { r.Host = "admin" },
		func(r *http.Request) { r.TransferEncoding = []string{"chunked"} },
		func(r *http.Request) { r.ContentLength-- },
		func(r *http.Request) { r.Header.Set("Content-Encoding", "gzip") },
		func(r *http.Request) { r.Header.Add("Content-Type", "application/json") },
	} {
		r := request(t.Context(), servicejobs.ReloadPath, reloadBody)
		mutate(r)
		if got := response(h, r); got.Code != 400 {
			t.Errorf("malformed request returned %d", got.Code)
		}
	}
	r := request(t.Context(), servicejobs.ReloadPath, reloadBody)
	r.Method = http.MethodGet
	if got := response(h, r); got.Code != 405 || got.Header().Get("Allow") != "POST" {
		t.Fatal("accepted non-POST reload")
	}
}

func TestServiceGatewayRedactsUnexpectedRepliesAndErrors(t *testing.T) {
	h := &handler{lifetime: t.Context(), active: make(chan struct{}, 1)}
	for _, tc := range []struct {
		id, health string
		err        error
		status     int
	}{
		{strings.Repeat("b", 64), "active", nil, 200},
		{strings.Repeat("a", 64), "active", nil, 503}, {strings.Repeat("b", 64), "private", nil, 503},
		{"", "", servicejobs.ErrDenied, 403}, {"", "", servicejobs.ErrConflict, 409},
		{"", "", servicejobs.ErrBusy, 429}, {"", "", errors.New("private adapter diagnostics"), 503},
	} {
		h.backend = stub{reload: func(_ context.Context, q servicejobs.Submission) (servicejobs.Result, error) {
			if q.Subject != "provider" || q.Generation != 2 || q.Revision != strings.Repeat("a", 64) {
				t.Error("incorrect reload submission")
			}
			return servicejobs.Result{Service: "nginx", State: "reloaded", Health: tc.health, RequestID: tc.id}, tc.err
		}}
		got := response(h, request(t.Context(), servicejobs.ReloadPath, reloadBody))
		if got.Code != tc.status || (got.Code != 200 && got.Body.Len() != 0) || got.Header().Get("Cache-Control") != "no-store" {
			t.Errorf("unexpected reload response, status %d", got.Code)
		}
	}
	h.backend = stub{review: func(context.Context, string) (servicejobs.Review, error) {
		return servicejobs.Review{Service: "nginx", Generation: 2, Validation: "invalid", Health: "active", Sites: []string{"/private/config"}}, nil
	}}
	if got := response(h, request(t.Context(), servicejobs.ReviewPath, reviewBody)); got.Code != 503 || got.Body.Len() != 0 {
		t.Fatal("gateway exposed invalid review")
	}
}

func TestServiceGatewayFirewallReview(t *testing.T) {
	valid := servicejobs.FirewallReview{
		Service: "firewall", Action: "ssh-review", Generation: 7, Revision: strings.Repeat("a", 64),
		Validation: "valid", ProposedPorts: []uint16{22, 2222},
		CurrentPorts: []uint16{22}, CurrentPortsState: "available",
		ListenerState: "complete", Listeners: []servicejobs.FirewallListener{{Address: "0.0.0.0", Port: 22}},
		Warnings: []string{"review-only"}, ObservedAt: "2026-12-13T00:00:00Z",
	}
	wire, err := json.Marshal(valid)
	if err != nil {
		t.Fatal(err)
	}
	input := servicejobs.FirewallReviewRequest{Subject: "provider", Ports: []uint16{2222, 22}}
	if !valid.ValidFor(input) {
		t.Fatal("the firewall review fixture is invalid")
	}
	var received []servicejobs.FirewallReviewRequest
	h := &handler{lifetime: t.Context(), active: make(chan struct{}, 1), backend: firewallStub{
		firewall: func(_ context.Context, input servicejobs.FirewallReviewRequest) (servicejobs.FirewallReview, error) {
			received = append(received, input)
			return valid, nil
		},
	}}
	got := response(h, request(t.Context(), servicejobs.FirewallReviewPath, `{"subject":"provider","ports":[2222,22]}`))
	if got.Code != 200 || got.Header().Get("Content-Type") != "application/json" || got.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("valid firewall review returned %d", got.Code)
	}
	var result servicejobs.FirewallReview
	if err := json.Unmarshal(got.Body.Bytes(), &result, json.RejectUnknownMembers(true)); err != nil || !result.ValidFor(input) {
		t.Fatal("gateway returned an invalid firewall review")
	}
	if len(received) != 1 || received[0].Subject != "provider" || !slices.Equal(received[0].Ports, []uint16{2222, 22}) {
		t.Fatal("gateway did not forward the typed firewall review request")
	}

	oversized, err := json.Marshal(map[string]any{"subject": "provider", "ports": make([]uint16, 21)})
	if err != nil {
		t.Fatal(err)
	}
	for _, body := range []string{
		`{}`, `{"subject":"provider"}`, `{"subject":"provider","ports":[]}`,
		`{"subject":"provider","ports":[0]}`, `{"subject":"provider","ports":[22,22]}`,
		`{"subject":"provider","ports":[65536]}`, `{"subject":"provider","ports":["22"]}`,
		`{"subject":"provider","ports":[22],"private":1}`, `{"subject":"provider","subject":"provider","ports":[22]}`,
		`{"subject":"bad/user","ports":[22]}`, string(oversized),
	} {
		if got := response(h, request(t.Context(), servicejobs.FirewallReviewPath, body)); got.Code != 400 || got.Body.Len() != 0 {
			t.Errorf("malformed firewall review %q returned %d", body, got.Code)
		}
	}
	for _, tc := range []struct {
		path string
		code int
	}{
		{servicejobs.FirewallReviewPath + "?", 400},
		{"/v1/firewall/ssh/%72eview", 404},
		{"/v1/firewall/ssh/review/", 404},
	} {
		if got := response(h, request(t.Context(), tc.path, `{"subject":"provider","ports":[22]}`)); got.Code != tc.code {
			t.Errorf("path %q returned %d", tc.path, got.Code)
		}
	}
	unsigned := request(t.Context(), servicejobs.FirewallReviewPath, `{"subject":"provider","ports":[22]}`)
	unsigned.Method = http.MethodGet
	if got := response(h, unsigned); got.Code != 405 || got.Header().Get("Allow") != "POST" {
		t.Fatal("accepted a non-POST firewall review")
	}
	if got := response(&handler{lifetime: t.Context(), active: make(chan struct{}, 1), backend: stub{}}, request(t.Context(), servicejobs.FirewallReviewPath, `{"subject":"provider","ports":[22]}`)); got.Code != 404 {
		t.Fatal("served firewall review without a firewall backend")
	}

	for _, tc := range []struct {
		name string
		body string
		err  error
		code int
	}{
		{"mismatched ports", string(strings.Replace(string(wire), `"proposed_ports":[22,2222]`, `"proposed_ports":[22]`, 1)), nil, 503},
		{"unavailable", "", servicejobs.ErrUnavailable, 503},
		{"denied", "", servicejobs.ErrDenied, 403},
		{"conflict", "", servicejobs.ErrConflict, 409},
		{"busy", "", servicejobs.ErrBusy, 429},
		{"private diagnostic", "", errors.New("private adapter diagnostics"), 503},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h.backend = firewallStub{firewall: func(context.Context, servicejobs.FirewallReviewRequest) (servicejobs.FirewallReview, error) {
				if tc.err != nil {
					return servicejobs.FirewallReview{}, tc.err
				}
				var unexpected servicejobs.FirewallReview
				if err := json.Unmarshal([]byte(tc.body), &unexpected); err != nil {
					return servicejobs.FirewallReview{}, err
				}
				return unexpected, nil
			}}
			if got := response(h, request(t.Context(), servicejobs.FirewallReviewPath, `{"subject":"provider","ports":[2222,22]}`)); got.Code != tc.code || got.Body.Len() != 0 {
				t.Fatalf("firewall review returned %d", got.Code)
			}
		})
	}
}

func TestServiceGatewayFirewallPolicyReview(t *testing.T) {
	ruleset := "add table inet lemper\n" +
		"delete table inet lemper\n" +
		"table inet lemper {\n" +
		" chain input { type filter hook input priority 0; policy drop;\n" +
		"  iifname \"lo\" accept\n" +
		"  ct state established,related accept\n" +
		"  ct state invalid drop\n" +
		"  meta l4proto { icmp, ipv6-icmp } accept\n" +
		"  ip saddr { 0.0.0.0/0 } tcp dport 22 accept\n" +
		"  ip6 saddr { ::/0 } tcp dport 22 accept\n" +
		" }\n}\n"
	valid := servicejobs.FirewallPolicyReview{
		Service: "firewall", Action: "policy-review", Generation: 7, Revision: strings.Repeat("a", 64),
		CandidateRevision: strings.Repeat("b", 64),
		Validation:        "valid", RulesetState: "valid", Ruleset: ruleset,
		Rules: []servicejobs.FirewallPolicyRuleReview{{
			Protocol: "tcp", Port: 22, Sources: []string{"0.0.0.0/0", "::/0"},
			Reachability: servicejobs.FirewallReachability{IPv4: "any", IPv6: "any"},
			Listeners:    []servicejobs.FirewallPolicyListener{{Address: "0.0.0.0", Port: 22, Service: "sshd"}},
		}},
		CurrentPorts: []uint16{22}, CurrentPortsState: "available", ListenerState: "complete",
		ManagementCovered: true, Warnings: []string{"review-only"}, ObservedAt: "2026-12-13T00:00:00Z",
	}
	input := servicejobs.FirewallPolicyReviewRequest{Subject: "provider", Rules: []servicejobs.FirewallPolicyRule{{
		Protocol: "tcp", Port: 22, Sources: []string{"0.0.0.0/0", "::/0"},
	}}}
	if !valid.ValidFor(input) {
		t.Fatal("the firewall policy fixture is invalid")
	}
	wire, err := json.Marshal(valid)
	if err != nil {
		t.Fatal(err)
	}
	body := `{"subject":"provider","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0","::/0"]}]}`
	var received []servicejobs.FirewallPolicyReviewRequest
	h := &handler{lifetime: t.Context(), active: make(chan struct{}, 1), backend: firewallStub{
		policy: func(_ context.Context, input servicejobs.FirewallPolicyReviewRequest) (servicejobs.FirewallPolicyReview, error) {
			received = append(received, input)
			return valid, nil
		},
	}}
	got := response(h, request(t.Context(), servicejobs.FirewallPolicyPath, body))
	if got.Code != 200 || got.Header().Get("Content-Type") != "application/json" || got.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("valid firewall policy review returned %d", got.Code)
	}
	var result servicejobs.FirewallPolicyReview
	if err := json.Unmarshal(got.Body.Bytes(), &result, json.RejectUnknownMembers(true)); err != nil || !result.ValidFor(input) {
		t.Fatal("gateway returned an invalid firewall policy review")
	}
	if len(received) != 1 || received[0].Subject != "provider" || len(received[0].Rules) != 1 ||
		received[0].Rules[0].Port != 22 || !slices.Equal(received[0].Rules[0].Sources, []string{"0.0.0.0/0", "::/0"}) {
		t.Fatal("gateway did not forward the typed firewall policy request")
	}

	for _, body := range []string{
		`{}`, `{"subject":"provider"}`, `{"subject":"provider","rules":[]}`,
		`{"subject":"provider","rules":[{"protocol":"tcp"}]}`,
		`{"subject":"provider","rules":[{"protocol":"sctp","port":22,"sources":["0.0.0.0/0"]}]}`,
		`{"subject":"provider","rules":[{"protocol":"tcp","port":0,"sources":["0.0.0.0/0"]}]}`,
		`{"subject":"provider","rules":[{"protocol":"tcp","port":22,"sources":["private"]}]}`,
		`{"subject":"provider","rules":[{"protocol":"tcp","port":22,"sources":["192.0.2.5/24"]}]}`,
		`{"subject":"provider","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]},{"protocol":"tcp","port":22,"sources":["::/0"]}]}`,
		`{"subject":"provider","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"],"private":1}]}`,
		`{"subject":"bad/user","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}]}`,
	} {
		if got := response(h, request(t.Context(), servicejobs.FirewallPolicyPath, body)); got.Code != 400 || got.Body.Len() != 0 {
			t.Errorf("malformed firewall policy %q returned %d", body, got.Code)
		}
	}
	oversized := strings.Replace(body, `"::/0"`, `"::/0"`+strings.Repeat(" ", servicejobs.MaxPolicyRequest), 1)
	if got := response(h, request(t.Context(), servicejobs.FirewallPolicyPath, oversized)); got.Code != 400 {
		t.Error("oversized firewall policy request was accepted")
	}
	for _, tc := range []struct {
		path string
		code int
	}{
		{servicejobs.FirewallPolicyPath + "?", 400},
		{"/v1/firewall/policy/%72eview", 404},
		{"/v1/firewall/policy/review/", 404},
	} {
		if got := response(h, request(t.Context(), tc.path, body)); got.Code != tc.code {
			t.Errorf("path %q returned %d", tc.path, got.Code)
		}
	}
	unsigned := request(t.Context(), servicejobs.FirewallPolicyPath, body)
	unsigned.Method = http.MethodGet
	if got := response(h, unsigned); got.Code != 405 || got.Header().Get("Allow") != "POST" {
		t.Fatal("accepted a non-POST firewall policy review")
	}
	if got := response(&handler{lifetime: t.Context(), active: make(chan struct{}, 1), backend: stub{}}, request(t.Context(), servicejobs.FirewallPolicyPath, body)); got.Code != 404 {
		t.Fatal("served firewall policy review without a policy backend")
	}

	for _, tc := range []struct {
		name string
		body string
		err  error
		code int
	}{
		{"mismatched port", strings.Replace(string(wire), `"port":22`, `"port":2222`, 1), nil, 503},
		{"unavailable", "", servicejobs.ErrUnavailable, 503},
		{"denied", "", servicejobs.ErrDenied, 403},
		{"conflict", "", servicejobs.ErrConflict, 409},
		{"busy", "", servicejobs.ErrBusy, 429},
		{"private diagnostic", "", errors.New("private adapter diagnostics"), 503},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h.backend = firewallStub{policy: func(context.Context, servicejobs.FirewallPolicyReviewRequest) (servicejobs.FirewallPolicyReview, error) {
				if tc.err != nil {
					return servicejobs.FirewallPolicyReview{}, tc.err
				}
				var unexpected servicejobs.FirewallPolicyReview
				if err := json.Unmarshal([]byte(tc.body), &unexpected); err != nil {
					return servicejobs.FirewallPolicyReview{}, err
				}
				return unexpected, nil
			}}
			if got := response(h, request(t.Context(), servicejobs.FirewallPolicyPath, body)); got.Code != tc.code || got.Body.Len() != 0 {
				t.Fatalf("firewall policy review returned %d", got.Code)
			}
		})
	}
}

func TestServiceGatewayFirewallPolicyApply(t *testing.T) {
	input := servicejobs.FirewallPolicyApplyRequest{
		Subject: "provider", Generation: 7, RequestID: strings.Repeat("a", 64),
		CandidateRevision: strings.Repeat("b", 64),
		Rules: []servicejobs.FirewallPolicyRule{{
			Protocol: "tcp", Port: 22, Sources: []string{"0.0.0.0/0"},
		}},
	}
	valid := servicejobs.FirewallPolicyApplyResult{
		Service: "firewall", Action: "policy-apply", RequestID: input.RequestID,
		Generation: input.Generation, State: "pending", Revision: input.CandidateRevision,
	}
	if !input.Valid() || !valid.ValidFor(input) {
		t.Fatal("the firewall policy apply fixture is invalid")
	}
	bodyBytes, err := json.Marshal(input)
	if err != nil {
		t.Fatal(err)
	}
	body := string(bodyBytes)
	resultBytes, err := json.Marshal(valid)
	if err != nil {
		t.Fatal(err)
	}
	resultBody := string(resultBytes)
	var received []servicejobs.FirewallPolicyApplyRequest
	h := &handler{lifetime: t.Context(), active: make(chan struct{}, 1), backend: firewallStub{
		apply: func(_ context.Context, input servicejobs.FirewallPolicyApplyRequest) (servicejobs.FirewallPolicyApplyResult, error) {
			received = append(received, input)
			return valid, nil
		},
	}}
	got := response(h, request(t.Context(), servicejobs.FirewallPolicyApplyPath, body))
	if got.Code != 200 || got.Header().Get("Content-Type") != "application/json" || got.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("valid firewall policy apply returned %d", got.Code)
	}
	var result servicejobs.FirewallPolicyApplyResult
	if err := json.Unmarshal(got.Body.Bytes(), &result, json.RejectUnknownMembers(true)); err != nil || !result.ValidFor(input) {
		t.Fatal("gateway returned an invalid firewall policy apply result")
	}
	if len(received) != 1 || received[0].RequestID != input.RequestID || received[0].Generation != input.Generation ||
		received[0].CandidateRevision != input.CandidateRevision || len(received[0].Rules) != 1 || received[0].Rules[0].Port != 22 {
		t.Fatal("gateway did not forward the typed firewall policy apply request")
	}

	for _, malformed := range []string{
		`{}`,
		`{"subject":"provider"}`,
		`{"subject":"provider","generation":7,"request_id":"` + input.RequestID + `","candidate_revision":"` + input.CandidateRevision + `","rules":[]}`,
		`{"subject":"provider","generation":0,"request_id":"` + input.RequestID + `","candidate_revision":"` + input.CandidateRevision + `","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}]}`,
		`{"subject":"provider","generation":7,"request_id":"` + strings.Repeat("A", 64) + `","candidate_revision":"` + input.CandidateRevision + `","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}]}`,
		`{"subject":"provider","generation":7,"request_id":"` + input.RequestID + `","candidate_revision":"` + strings.Repeat("B", 64) + `","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}]}`,
		`{"subject":"provider","generation":7,"request_id":"` + input.RequestID + `","candidate_revision":"` + input.CandidateRevision + `","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]},{"protocol":"tcp","port":22,"sources":["::/0"]}]}`,
		`{"subject":"provider","generation":7,"request_id":"` + input.RequestID + `","candidate_revision":"` + input.CandidateRevision + `","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}],"private":1}`,
		`{"subject":"bad/user","generation":7,"request_id":"` + input.RequestID + `","candidate_revision":"` + input.CandidateRevision + `","rules":[{"protocol":"tcp","port":22,"sources":["0.0.0.0/0"]}]}`,
	} {
		if got := response(h, request(t.Context(), servicejobs.FirewallPolicyApplyPath, malformed)); got.Code != 400 || got.Body.Len() != 0 {
			t.Errorf("malformed firewall policy apply %q returned %d", malformed, got.Code)
		}
	}
	oversized := body + strings.Repeat(" ", servicejobs.MaxPolicyApplyRequest)
	if got := response(h, request(t.Context(), servicejobs.FirewallPolicyApplyPath, oversized)); got.Code != 400 {
		t.Error("oversized firewall policy apply request was accepted")
	}
	for _, tc := range []struct {
		path string
		code int
	}{
		{servicejobs.FirewallPolicyApplyPath + "?", 400},
		{"/v1/firewall/policy/%61pply", 404},
		{"/v1/firewall/policy/apply/", 404},
	} {
		if got := response(h, request(t.Context(), tc.path, body)); got.Code != tc.code {
			t.Errorf("path %q returned %d", tc.path, got.Code)
		}
	}
	unsigned := request(t.Context(), servicejobs.FirewallPolicyApplyPath, body)
	unsigned.Method = http.MethodGet
	if got := response(h, unsigned); got.Code != 405 || got.Header().Get("Allow") != "POST" {
		t.Fatal("accepted a non-POST firewall policy apply")
	}
	if got := response(&handler{lifetime: t.Context(), active: make(chan struct{}, 1), backend: stub{}}, request(t.Context(), servicejobs.FirewallPolicyApplyPath, body)); got.Code != 404 {
		t.Fatal("served firewall policy apply without an apply backend")
	}

	for _, tc := range []struct {
		name string
		body string
		err  error
		code int
	}{
		{"mismatched request", strings.Replace(resultBody, input.RequestID, strings.Repeat("c", 64), 1), nil, 503},
		{"mismatched generation", strings.Replace(resultBody, `"generation":7`, `"generation":8`, 1), nil, 503},
		{"unavailable", "", servicejobs.ErrUnavailable, 503},
		{"denied", "", servicejobs.ErrDenied, 403},
		{"conflict", "", servicejobs.ErrConflict, 409},
		{"busy", "", servicejobs.ErrBusy, 429},
		{"private diagnostic", "", errors.New("private adapter diagnostics"), 503},
	} {
		t.Run(tc.name, func(t *testing.T) {
			h.backend = firewallStub{apply: func(context.Context, servicejobs.FirewallPolicyApplyRequest) (servicejobs.FirewallPolicyApplyResult, error) {
				if tc.err != nil {
					return servicejobs.FirewallPolicyApplyResult{}, tc.err
				}
				var unexpected servicejobs.FirewallPolicyApplyResult
				if err := json.Unmarshal([]byte(tc.body), &unexpected); err != nil {
					return servicejobs.FirewallPolicyApplyResult{}, err
				}
				return unexpected, nil
			}}
			if got := response(h, request(t.Context(), servicejobs.FirewallPolicyApplyPath, body)); got.Code != tc.code || got.Body.Len() != 0 {
				t.Fatalf("firewall policy apply returned %d", got.Code)
			}
		})
	}
}

func TestReloadSurvivesDisconnectAndStopsWithGateway(t *testing.T) {
	lifetime, shutdown := context.WithCancel(t.Context())
	defer shutdown()
	ctx, disconnect := context.WithCancel(t.Context())
	defer disconnect()
	started := make(chan context.Context, 1)
	h := &handler{lifetime: lifetime, active: make(chan struct{}, 1), backend: stub{
		reload: func(ctx context.Context, _ servicejobs.Submission) (servicejobs.Result, error) {
			started <- ctx
			<-ctx.Done()
			return servicejobs.Result{}, ctx.Err()
		},
	}}
	done := make(chan *httptest.ResponseRecorder, 1)
	go func() { done <- response(h, request(ctx, servicejobs.ReloadPath, reloadBody)) }()
	operation := <-started
	disconnect()
	if operation.Err() != nil {
		t.Error("disconnect interrupted admitted reload")
	}
	if w := response(h, request(t.Context(), servicejobs.ReloadPath, reloadBody)); w.Code != 429 {
		t.Errorf("concurrent reload returned %d", w.Code)
	}
	shutdown()
	if w := <-done; w.Code != 503 {
		t.Errorf("shutdown returned %d", w.Code)
	}
}

func TestReviewFollowsRequestCancellation(t *testing.T) {
	ctx, disconnect := context.WithCancel(t.Context())
	defer disconnect()
	called := false
	h := &handler{lifetime: t.Context(), active: make(chan struct{}, 1), backend: stub{
		review: func(ctx context.Context, _ string) (servicejobs.Review, error) {
			called = true
			disconnect()
			if !errors.Is(ctx.Err(), context.Canceled) {
				t.Error("review survived request cancellation")
			}
			return servicejobs.Review{}, ctx.Err()
		},
	}}
	if w := response(h, request(ctx, servicejobs.ReviewPath, reviewBody)); !called || w.Code != 503 {
		t.Fatal("unexpected review cancellation result")
	}
	// Reusing the disconnected request context must not admit a reload.
	response(h, request(ctx, servicejobs.ReloadPath, reloadBody))
}

func TestGatewayAuthenticatesUnixPeer(t *testing.T) {
	for _, uid := range []uint32{uint32(os.Geteuid()), uint32(os.Geteuid()) + 1} {
		path := filepath.Join(t.TempDir(), "admin.sock")
		listener, err := net.Listen("unix", path)
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithCancel(t.Context())
		var calls atomic.Int32
		done := make(chan error, 1)
		go func() {
			done <- serve(ctx, listener, uid, stub{review: func(_ context.Context, subject string) (servicejobs.Review, error) {
				calls.Add(1)
				if subject != "provider" {
					t.Error("incorrect review subject")
				}
				return servicejobs.Review{Service: "nginx", Generation: 2, Validation: "invalid", Health: "active", Sites: []string{}}, nil
			}})
		}()
		client := &http.Client{Timeout: 3 * time.Second, Transport: &http.Transport{DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", path)
		}}}
		res, err := client.Post("http://gateway"+servicejobs.ReviewPath, "application/json", strings.NewReader(reviewBody))
		if uid == uint32(os.Geteuid()) {
			if err != nil || res.StatusCode != http.StatusOK || calls.Load() != 1 {
				t.Error("expected peer UID did not reach backend")
			}
		} else if err == nil || calls.Load() != 0 {
			t.Error("unexpected Unix peer reached backend")
		}
		if res != nil {
			res.Body.Close()
		}
		cancel()
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
}
