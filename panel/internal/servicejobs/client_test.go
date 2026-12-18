package servicejobs

import (
	"encoding/json/v2"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

type roundTrip func(*http.Request) (*http.Response, error)

func (f roundTrip) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestClientOnlyReturnsValidatedReplies(t *testing.T) {
	req := Submission{Subject: "provider", Generation: 8, Revision: strings.Repeat("a", 64), RequestID: strings.Repeat("b", 64)}
	const review = `{"service":"nginx","generation":8,"revision":"","validation":"unchecked","health":"failed","sites":[]}`
	result := `{"service":"nginx","request_id":"` + req.RequestID + `","state":"unconfirmed","health":"failed"}`
	for _, tc := range []struct {
		path, body string
		status     int
		want       error
	}{
		{ReviewPath, review, 200, nil},
		{ReviewPath, strings.Replace(review, `"sites":[]`, `"sites":["/private/path"]`, 1), 200, ErrUnavailable},
		{ReviewPath, review + strings.Repeat(" ", MaxResponse), 200, ErrUnavailable},
		{ReloadPath, result, 200, nil},
		{ReloadPath, strings.Replace(result, req.RequestID, req.Revision, 1), 200, ErrUnavailable},
		{ReloadPath, strings.Replace(result, `"state":`, `"diagnostics":"private","state":`, 1), 200, ErrUnavailable},
		{ReloadPath, "private", 403, ErrDenied}, {ReloadPath, "private", 409, ErrConflict},
		{ReloadPath, "private", 429, ErrBusy}, {ReloadPath, "private", 500, ErrUnavailable},
	} {
		c := &client{http: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
			if r.Method != http.MethodPost || r.URL.String() != "http://gateway"+tc.path || r.Header.Get("Content-Type") != "application/json" {
				t.Error("unexpected gateway request")
			}
			body, err := io.ReadAll(r.Body)
			if err != nil || !strings.Contains(string(body), `"subject":"provider"`) ||
				(tc.path == ReloadPath && !strings.Contains(string(body), req.RequestID)) {
				t.Error("lost subject or reload request")
			}
			w := httptest.NewRecorder()
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(tc.status)
			io.WriteString(w, tc.body)
			return w.Result(), nil
		})}}
		if tc.path == ReviewPath {
			got, err := c.Review(t.Context(), req.Subject)
			if err != tc.want || (err == nil && (got.Validation != "unchecked" || got.Sites == nil)) || (err != nil && got.Service != "") {
				t.Fatalf("unexpected review or error for %s, status %d", tc.path, tc.status)
			}
		} else {
			got, err := c.Reload(t.Context(), req)
			if err != tc.want || (err == nil && !got.ValidFor(req)) || (err != nil && got != (Result{})) {
				t.Fatalf("unexpected reload or error for %s, status %d", tc.path, tc.status)
			}
		}
	}
	// No transport is necessary to reject an invalid request.
	if _, err := (&client{}).Review(t.Context(), ""); err != ErrDenied {
		t.Fatal("invalid review request accepted")
	}
	if _, err := (&client{}).Reload(t.Context(), Submission{}); err != ErrConflict {
		t.Fatal("invalid reload request accepted")
	}
}

func TestFirewallReviewClientValidatesReplies(t *testing.T) {
	request := FirewallReviewRequest{Subject: "provider", Ports: []uint16{2222, 22}}
	review := FirewallReview{
		Service: "firewall", Action: "ssh-review", Generation: 7, Revision: strings.Repeat("a", 64),
		Validation: "valid", ProposedPorts: []uint16{22, 2222},
		CurrentPorts: []uint16{22}, CurrentPortsState: "available",
		ListenerState: "complete", Listeners: []FirewallListener{{Address: "0.0.0.0", Port: 22}},
		Warnings: []string{"review-only"}, ObservedAt: "2026-12-13T00:00:00Z",
	}
	body, err := json.Marshal(review)
	if err != nil || !review.ValidFor(request) {
		t.Fatal("the firewall review fixture is invalid")
	}
	for _, tc := range []struct {
		name, body string
		status     int
		want       error
	}{
		{"accepted", string(body), 200, nil},
		{"mismatched ports", strings.Replace(string(body), `"proposed_ports":[22,2222]`, `"proposed_ports":[22]`, 1), 200, ErrUnavailable},
		{"unknown field", strings.Replace(string(body), `"observed_at":`, `"private":"value","observed_at":`, 1), 200, ErrUnavailable},
		{"denied", "private", 403, ErrDenied},
		{"conflict", "private", 409, ErrConflict},
		{"busy", "private", 429, ErrBusy},
		{"unavailable", "private", 500, ErrUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := &client{http: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
				if r.Method != http.MethodPost || r.URL.String() != "http://gateway"+FirewallReviewPath ||
					!strings.Contains(r.Header.Get("Content-Type"), "application/json") {
					t.Error("unexpected firewall review request")
				}
				requestBody, err := io.ReadAll(r.Body)
				if err != nil || !strings.Contains(string(requestBody), `"subject":"provider"`) ||
					!strings.Contains(string(requestBody), `"ports":[2222,22]`) {
					t.Error("lost the firewall review request")
				}
				w := httptest.NewRecorder()
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(tc.status)
				io.WriteString(w, tc.body)
				return w.Result(), nil
			})}}
			got, err := c.FirewallReview(t.Context(), request)
			if err != tc.want || (err == nil && !got.ValidFor(request)) ||
				(err != nil && (got.Service != "" || len(got.ProposedPorts) != 0)) {
				t.Fatalf("unexpected firewall review result or error for status %d", tc.status)
			}
		})
	}
	if _, err := (&client{}).FirewallReview(t.Context(), FirewallReviewRequest{Subject: "provider"}); err != ErrDenied {
		t.Fatal("invalid firewall review request accepted")
	}
}

func TestFirewallPolicyClientValidatesReplies(t *testing.T) {
	request := FirewallPolicyReviewRequest{Subject: "provider", Rules: []FirewallPolicyRule{
		{Protocol: "tcp", Port: 22, Sources: []string{"0.0.0.0/0", "::/0"}},
	}}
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
	review := FirewallPolicyReview{
		Service: "firewall", Action: "policy-review", Generation: 7, Revision: strings.Repeat("a", 64),
		CandidateRevision: strings.Repeat("b", 64),
		Validation:        "valid", RulesetState: "valid", Ruleset: ruleset,
		Rules: []FirewallPolicyRuleReview{{
			Protocol: "tcp", Port: 22, Sources: []string{"0.0.0.0/0", "::/0"},
			Reachability: FirewallReachability{IPv4: "any", IPv6: "any"},
			Listeners:    []FirewallPolicyListener{{Address: "0.0.0.0", Port: 22, Service: "sshd"}},
		}},
		CurrentPorts: []uint16{22}, CurrentPortsState: "available", ListenerState: "complete",
		ManagementCovered: true, Warnings: []string{"review-only"}, ObservedAt: "2026-12-13T00:00:00Z",
	}
	body, err := json.Marshal(review)
	if err != nil || !review.ValidFor(request) {
		t.Fatal("the firewall policy fixture is invalid")
	}
	for _, tc := range []struct {
		name, body string
		status     int
		want       error
	}{
		{"accepted", string(body), 200, nil},
		{"mismatched port", strings.Replace(string(body), `"port":22`, `"port":2222`, 1), 200, ErrUnavailable},
		{"unknown field", strings.Replace(string(body), `"observed_at":`, `"private":"value","observed_at":`, 1), 200, ErrUnavailable},
		{"denied", "private", 403, ErrDenied},
		{"conflict", "private", 409, ErrConflict},
		{"busy", "private", 429, ErrBusy},
		{"unavailable", "private", 500, ErrUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := &client{http: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
				if r.Method != http.MethodPost || r.URL.String() != "http://gateway"+FirewallPolicyPath ||
					!strings.Contains(r.Header.Get("Content-Type"), "application/json") {
					t.Error("unexpected firewall policy request")
				}
				requestBody, err := io.ReadAll(r.Body)
				if err != nil || !strings.Contains(string(requestBody), `"subject":"provider"`) ||
					!strings.Contains(string(requestBody), `"protocol":"tcp"`) {
					t.Error("lost the firewall policy request")
				}
				w := httptest.NewRecorder()
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(tc.status)
				io.WriteString(w, tc.body)
				return w.Result(), nil
			})}}
			got, err := c.FirewallPolicyReview(t.Context(), request)
			if err != tc.want || (err == nil && !got.ValidFor(request)) ||
				(err != nil && (got.Service != "" || len(got.Rules) != 0)) {
				t.Fatalf("unexpected firewall policy result or error for status %d", tc.status)
			}
		})
	}
	if _, err := (&client{}).FirewallPolicyReview(t.Context(), FirewallPolicyReviewRequest{Subject: "provider"}); err != ErrDenied {
		t.Fatal("invalid firewall policy request accepted")
	}
}

func TestFirewallPolicyApplyClientValidatesReplies(t *testing.T) {
	request := FirewallPolicyApplyRequest{
		Subject: "provider", Generation: 7, RequestID: strings.Repeat("a", 64),
		CandidateRevision: strings.Repeat("b", 64),
		Rules: []FirewallPolicyRule{
			{Protocol: "tcp", Port: 22, Sources: []string{"0.0.0.0/0"}},
		},
	}
	result := FirewallPolicyApplyResult{
		Service: "firewall", Action: "policy-apply", RequestID: request.RequestID,
		Generation: request.Generation, State: "pending", Revision: request.CandidateRevision,
	}
	body, err := json.Marshal(result)
	if err != nil || !result.ValidFor(request) {
		t.Fatal("the firewall policy apply fixture is invalid")
	}
	for _, tc := range []struct {
		name, body string
		status     int
		want       error
	}{
		{"accepted", string(body), 200, nil},
		{"mismatched request", strings.Replace(string(body), `"request_id":"`+request.RequestID, `"request_id":"`+strings.Repeat("c", 64), 1), 200, ErrUnavailable},
		{"mismatched generation", strings.Replace(string(body), `"generation":7`, `"generation":8`, 1), 200, ErrUnavailable},
		{"mismatched revision", strings.Replace(string(body), `"revision":"`+request.CandidateRevision, `"revision":"`+strings.Repeat("d", 64), 1), 200, ErrUnavailable},
		{"unknown state", strings.Replace(string(body), `"state":"pending"`, `"state":"rolled_back"`, 1), 200, ErrUnavailable},
		{"unknown field", strings.Replace(string(body), `"state":`, `"private":"value","state":`, 1), 200, ErrUnavailable},
		{"denied", "private", 403, ErrDenied},
		{"conflict", "private", 409, ErrConflict},
		{"busy", "private", 429, ErrBusy},
		{"unavailable", "private", 500, ErrUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			c := &client{http: &http.Client{Transport: roundTrip(func(r *http.Request) (*http.Response, error) {
				if r.Method != http.MethodPost || r.URL.String() != "http://gateway"+FirewallPolicyApplyPath ||
					!strings.Contains(r.Header.Get("Content-Type"), "application/json") {
					t.Error("unexpected firewall policy apply request")
				}
				requestBody, err := io.ReadAll(r.Body)
				if err != nil || !strings.Contains(string(requestBody), `"subject":"provider"`) ||
					!strings.Contains(string(requestBody), `"candidate_revision":"`+request.CandidateRevision+`"`) ||
					!strings.Contains(string(requestBody), `"protocol":"tcp"`) {
					t.Error("lost the firewall policy apply request")
				}
				w := httptest.NewRecorder()
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(tc.status)
				io.WriteString(w, tc.body)
				return w.Result(), nil
			})}}
			got, err := c.FirewallPolicyApply(t.Context(), request)
			if err != tc.want || (err == nil && !got.ValidFor(request)) || (err != nil && got != (FirewallPolicyApplyResult{})) {
				t.Fatalf("unexpected firewall policy apply result or error for status %d", tc.status)
			}
		})
	}
	if _, err := (&client{}).FirewallPolicyApply(t.Context(), FirewallPolicyApplyRequest{Subject: "provider"}); err != ErrDenied {
		t.Fatal("invalid firewall policy apply request accepted")
	}
}
