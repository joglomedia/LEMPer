package servicejobs

import (
	"encoding/json/v2"
	"fmt"
	"strings"
	"testing"
)

func TestReviewContract(t *testing.T) {
	// Include the full supported scope with maximum-length DNS names.
	suffix := strings.Repeat("a", 63) + "." + strings.Repeat("b", 63) + "." + strings.Repeat("c", 63) + "." + strings.Repeat("d", 57)
	review := Review{Service: "nginx", Generation: 1, Validation: "valid", Revision: strings.Repeat("a", 64), Health: "active"}
	for i := range MaxSites {
		review.Sites = append(review.Sites, fmt.Sprintf("%03d.%s", i, suffix))
	}
	wire, err := json.Marshal(review)
	if err != nil || !review.Valid() || len(review.Sites[0]) != 253 || len(wire) > MaxResponse {
		t.Fatal("maximum review does not fit the wire contract")
	}
	if strings.Contains(string(wire), `"pending"`) {
		t.Fatal("nginx review unexpectedly serialized pending")
	}
	for _, sites := range [][]string{
		nil, append(review.Sites, "z.example"), {"a.test", "a.test"}, {"b.test", "a.test"},
		{"A.test"}, {"a.test."}, {"test"}, {"bad-."}, {"/etc/nginx"}, {"*.example"}, {"a." + review.Sites[0]},
		{strings.Repeat("a", 64) + ".test"},
	} {
		bad := review
		bad.Sites = sites
		if bad.Valid() {
			t.Fatal("accepted invalid site scope")
		}
	}
	review.Sites = []string{}
	review.Validation = "invalid"
	if review.Valid() {
		t.Fatal("invalid configuration carried an actionable revision")
	}
	review.Revision = ""
	if !review.Valid() {
		t.Fatal("empty scope or explicitly invalid configuration rejected")
	}
	wire, err = json.Marshal(review)
	if err != nil {
		t.Fatal(err)
	}
	for _, change := range [][2]string{
		{`"revision":"",`, ""}, {`"revision":""`, `"revision":null`},
		{`"sites":[]`, `"sites":null`}, {`,"sites":[]`, ""},
		{"invalid", "valid"}, {"invalid", "unknown"}, {"active", "healthy"}, {"nginx", "other"},
		{`"generation":1`, `"generation":0`}, {`"service":`, `"log":"private","service":`},
	} {
		var got Review
		if err := json.Unmarshal([]byte(strings.Replace(string(wire), change[0], change[1], 1)), &got); err == nil && got.Valid() {
			t.Errorf("accepted malformed review with replacement %q", change[1])
		}
	}
}

func TestFirewallReviewContract(t *testing.T) {
	request := FirewallReviewRequest{Subject: "oncall", Ports: []uint16{2222, 22}}
	if !request.Valid() {
		t.Fatal("valid firewall review request rejected")
	}
	review := FirewallReview{
		Service: "firewall", Action: "ssh-review", Generation: 4, Revision: strings.Repeat("a", 64),
		Validation: "valid", ProposedPorts: []uint16{22, 2222},
		CurrentPorts: []uint16{22, 2222}, CurrentPortsState: "available",
		ListenerState: "complete",
		Listeners:     []FirewallListener{{Address: "0.0.0.0", Port: 22}, {Address: "::", Port: 2222}},
		Warnings:      []string{"This review covers TCP management ports only."},
		ObservedAt:    "2026-12-13T00:00:00Z",
	}
	if !review.ValidFor(request) || !review.ValidFor(FirewallReviewRequest{Subject: "oncall", Ports: []uint16{22, 2222}}) {
		t.Fatal("valid firewall review rejected")
	}
	wire, err := json.Marshal(review)
	if err != nil {
		t.Fatal(err)
	}
	var decoded FirewallReview
	if err := json.Unmarshal(wire, &decoded); err != nil || !decoded.ValidFor(request) {
		t.Fatal("valid firewall review did not round trip")
	}

	twentyOne := make([]uint16, 21)
	for i := range twentyOne {
		twentyOne[i] = uint16(i + 1)
	}
	for _, ports := range [][]uint16{nil, {}, {0}, {22, 22}, twentyOne} {
		if (FirewallReviewRequest{Subject: "oncall", Ports: ports}).Valid() {
			t.Errorf("accepted invalid proposed ports %v", ports)
		}
	}
	if (FirewallReviewRequest{Subject: "bad/user", Ports: []uint16{22}}).Valid() {
		t.Fatal("accepted an invalid review subject")
	}

	unavailable := review
	unavailable.CurrentPorts = []uint16{}
	unavailable.CurrentPortsState = "unavailable"
	unavailable.ListenerState = "unavailable"
	unavailable.Listeners = []FirewallListener{}
	unavailable.Validation = "unchecked"
	if !unavailable.ValidFor(request) {
		t.Fatal("unavailable probes should still produce review evidence")
	}
	oneUnavailable := unavailable
	oneUnavailable.CurrentPortsState, oneUnavailable.Validation = "available", "unchecked"
	oneUnavailable.CurrentPorts = []uint16{22}
	if !oneUnavailable.ValidFor(request) {
		t.Fatal("a complete current-port probe with unavailable listeners was rejected")
	}

	for name, mutate := range map[string]func(*FirewallReview){
		"service":           func(r *FirewallReview) { r.Service = "nginx" },
		"action":            func(r *FirewallReview) { r.Action = "review" },
		"generation":        func(r *FirewallReview) { r.Generation = 0 },
		"revision":          func(r *FirewallReview) { r.Revision = strings.Repeat("A", 64) },
		"proposed order":    func(r *FirewallReview) { r.ProposedPorts = []uint16{2222, 22} },
		"proposed extra":    func(r *FirewallReview) { r.ProposedPorts = []uint16{22} },
		"current empty":     func(r *FirewallReview) { r.CurrentPorts = []uint16{} },
		"current order":     func(r *FirewallReview) { r.CurrentPorts = []uint16{2222, 22} },
		"current duplicate": func(r *FirewallReview) { r.CurrentPorts = []uint16{22, 22} },
		"current state":     func(r *FirewallReview) { r.CurrentPortsState = "unknown" },
		"current mismatch": func(r *FirewallReview) {
			r.CurrentPortsState = "unavailable"
		},
		"listener state": func(r *FirewallReview) { r.ListenerState = "unknown" },
		"listener address": func(r *FirewallReview) {
			r.Listeners = []FirewallListener{{Address: "private", Port: 22}}
		},
		"listener port": func(r *FirewallReview) {
			r.Listeners = []FirewallListener{{Address: "0.0.0.0", Port: 0}}
		},
		"listener order": func(r *FirewallReview) {
			r.Listeners = []FirewallListener{{Address: "::", Port: 2222}, {Address: "0.0.0.0", Port: 22}}
		},
		"listener duplicate": func(r *FirewallReview) {
			r.Listeners = []FirewallListener{{Address: "0.0.0.0", Port: 22}, {Address: "0.0.0.0", Port: 22}}
		},
		"listener unavailable": func(r *FirewallReview) {
			r.ListenerState = "unavailable"
		},
		"warnings empty": func(r *FirewallReview) { r.Warnings = nil },
		"warnings oversized": func(r *FirewallReview) {
			r.Warnings = make([]string, 17)
			for i := range r.Warnings {
				r.Warnings[i] = "warning"
			}
		},
		"warning length":  func(r *FirewallReview) { r.Warnings = []string{strings.Repeat("a", 241)} },
		"warning control": func(r *FirewallReview) { r.Warnings = []string{"private\nvalue"} },
		"validation valid": func(r *FirewallReview) {
			r.CurrentPortsState, r.CurrentPorts, r.ListenerState, r.Listeners, r.Validation = "unavailable", []uint16{}, "unavailable", []FirewallListener{}, "valid"
		},
		"validation unchecked": func(r *FirewallReview) { r.Validation = "unchecked" },
		"validation unknown":   func(r *FirewallReview) { r.Validation = "unknown" },
		"observed offset":      func(r *FirewallReview) { r.ObservedAt = "2026-12-13T00:00:00+07:00" },
		"observed format":      func(r *FirewallReview) { r.ObservedAt = "2026-12-13 00:00:00" },
	} {
		bad := review
		mutate(&bad)
		if bad.ValidFor(request) {
			t.Errorf("accepted invalid firewall review: %s", name)
		}
	}

	wireReview := review
	wireReview.Warnings = []string{"x"}
	wire, err = json.Marshal(wireReview)
	if err != nil {
		t.Fatal(err)
	}
	var object map[string]any
	if err := json.Unmarshal(wire, &object); err != nil {
		t.Fatal(err)
	}
	for _, field := range []string{"proposed_ports", "current_ports", "listeners", "warnings"} {
		removed := make(map[string]any, len(object))
		for key, value := range object {
			if key != field {
				removed[key] = value
			}
		}
		data, err := json.Marshal(removed)
		if err != nil || json.Unmarshal(data, &decoded) == nil {
			t.Errorf("accepted a firewall review without %s", field)
		}
		nulled := make(map[string]any, len(object))
		for key, value := range object {
			nulled[key] = value
		}
		nulled[field] = nil
		data, err = json.Marshal(nulled)
		if err != nil || json.Unmarshal(data, &decoded) == nil {
			t.Errorf("accepted a null firewall review field %s", field)
		}
	}
	object["private"] = "value"
	private, err := json.Marshal(object)
	if err != nil || json.Unmarshal(private, &decoded) == nil {
		t.Fatal("accepted an unknown firewall review field")
	}
}

func TestFirewallPolicyReviewContract(t *testing.T) {
	request := FirewallPolicyReviewRequest{Subject: "oncall", Rules: []FirewallPolicyRule{
		{Protocol: "udp", Port: 443, Sources: []string{"0.0.0.0/0", "::/0"}},
		{Protocol: "tcp", Port: 22, Sources: []string{"0.0.0.0/0", "::/0"}},
	}}
	if !request.Valid() {
		t.Fatal("valid firewall policy request rejected")
	}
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
		"  ip saddr { 0.0.0.0/0 } udp dport 443 accept\n" +
		"  ip6 saddr { ::/0 } udp dport 443 accept\n" +
		" }\n}\n"
	review := FirewallPolicyReview{
		Service: "firewall", Action: "policy-review", Generation: 4, Revision: strings.Repeat("a", 64),
		CandidateRevision: strings.Repeat("b", 64),
		Validation: "valid", RulesetState: "valid", Ruleset: ruleset,
		Rules: []FirewallPolicyRuleReview{
			{Protocol: "tcp", Port: 22, Sources: []string{"0.0.0.0/0", "::/0"},
				Reachability: FirewallReachability{IPv4: "any", IPv6: "any"},
				Listeners:    []FirewallPolicyListener{{Address: "0.0.0.0", Port: 22, Service: "sshd"}}},
			{Protocol: "udp", Port: 443, Sources: []string{"0.0.0.0/0", "::/0"},
				Reachability: FirewallReachability{IPv4: "any", IPv6: "any"},
				Listeners:    []FirewallPolicyListener{}},
		},
		CurrentPorts: []uint16{22}, CurrentPortsState: "available", ListenerState: "complete",
		ManagementCovered: true, Warnings: []string{"The preview keeps loopback accepted."},
		ObservedAt: "2026-12-13T00:00:00Z",
	}
	if !review.ValidFor(request) {
		t.Fatal("valid firewall policy review rejected")
	}
	wire, err := json.Marshal(review)
	if err != nil {
		t.Fatal(err)
	}
	var decoded FirewallPolicyReview
	if err := json.Unmarshal(wire, &decoded); err != nil || !decoded.ValidFor(request) {
		t.Fatal("valid firewall policy review did not round trip")
	}

	for name, bad := range map[string]FirewallPolicyReviewRequest{
		"no rules":       {Subject: "oncall"},
		"bad protocol":   {Subject: "oncall", Rules: []FirewallPolicyRule{{Protocol: "sctp", Port: 22, Sources: []string{"0.0.0.0/0"}}}},
		"zero port":      {Subject: "oncall", Rules: []FirewallPolicyRule{{Protocol: "tcp", Port: 0, Sources: []string{"0.0.0.0/0"}}}},
		"no source":      {Subject: "oncall", Rules: []FirewallPolicyRule{{Protocol: "tcp", Port: 22}}},
		"bad source":     {Subject: "oncall", Rules: []FirewallPolicyRule{{Protocol: "tcp", Port: 22, Sources: []string{"private"}}}},
		"host bits":      {Subject: "oncall", Rules: []FirewallPolicyRule{{Protocol: "tcp", Port: 22, Sources: []string{"192.0.2.5/24"}}}},
		"duplicate CIDR": {Subject: "oncall", Rules: []FirewallPolicyRule{{Protocol: "tcp", Port: 22, Sources: []string{"0.0.0.0/0", "0.0.0.0/0"}}}},
		"duplicate rule": {Subject: "oncall", Rules: []FirewallPolicyRule{
			{Protocol: "tcp", Port: 22, Sources: []string{"0.0.0.0/0"}},
			{Protocol: "tcp", Port: 22, Sources: []string{"::/0"}},
		}},
	} {
		if bad.Valid() {
			t.Errorf("accepted invalid firewall policy request: %s", name)
		}
	}
	many := make([]string, MaxPolicySources+1)
	for i := range many {
		many[i] = fmt.Sprintf("192.0.2.%d/32", i)
	}
	if (FirewallPolicyRule{Protocol: "tcp", Port: 22, Sources: many}).Valid() {
		t.Fatal("accepted too many policy sources")
	}

	unavailable := review
	unavailable.CurrentPorts, unavailable.CurrentPortsState = []uint16{}, "unavailable"
	unavailable.ListenerState, unavailable.RulesetState, unavailable.Validation = "unavailable", "unchecked", "unchecked"
	unavailable.ManagementCovered = false
	if !unavailable.ValidFor(request) {
		t.Fatal("unavailable probes should still produce policy evidence")
	}

	for name, mutate := range map[string]func(*FirewallPolicyReview){
		"service":       func(r *FirewallPolicyReview) { r.Service = "nginx" },
		"action":        func(r *FirewallPolicyReview) { r.Action = "review" },
		"generation":    func(r *FirewallPolicyReview) { r.Generation = 0 },
		"revision":      func(r *FirewallPolicyReview) { r.Revision = strings.Repeat("A", 64) },
		"candidate revision": func(r *FirewallPolicyReview) { r.CandidateRevision = strings.Repeat("B", 64) },
		"rules missing": func(r *FirewallPolicyReview) { r.Rules = r.Rules[:1] },
		"rule order":    func(r *FirewallPolicyReview) { r.Rules[0], r.Rules[1] = r.Rules[1], r.Rules[0] },
		"rule port":     func(r *FirewallPolicyReview) { r.Rules[0].Port = 2222 },
		"source":        func(r *FirewallPolicyReview) { r.Rules[0].Sources = []string{"198.51.100.0/24", "::/0"} },
		"reachability":  func(r *FirewallPolicyReview) { r.Rules[0].Reachability.IPv6 = "blocked" },
		"listener port": func(r *FirewallPolicyReview) { r.Rules[0].Listeners[0].Port = 2222 },
		"listener service": func(r *FirewallPolicyReview) {
			r.Rules[0].Listeners[0].Service = "bad/service"
		},
		"management":    func(r *FirewallPolicyReview) { r.ManagementCovered = false },
		"current empty": func(r *FirewallPolicyReview) { r.CurrentPorts = []uint16{} },
		"ruleset state": func(r *FirewallPolicyReview) { r.RulesetState = "unknown" },
		"ruleset table": func(r *FirewallPolicyReview) {
			r.Ruleset = strings.Replace(r.Ruleset, "table inet lemper {", "table inet other {", 1)
		},
		"ruleset flush": func(r *FirewallPolicyReview) {
			r.Ruleset += "flush ruleset\n"
		},
		"ruleset missing port": func(r *FirewallPolicyReview) {
			r.Ruleset = strings.ReplaceAll(r.Ruleset, "udp dport 443 accept", "udp dport 444 accept")
		},
		"validation valid": func(r *FirewallPolicyReview) { r.Validation = "valid"; r.RulesetState = "unchecked" },
		"warnings empty":   func(r *FirewallPolicyReview) { r.Warnings = nil },
		"observed offset":  func(r *FirewallPolicyReview) { r.ObservedAt = "2026-12-13T00:00:00+07:00" },
	} {
		bad := review
		bad.Rules = make([]FirewallPolicyRuleReview, len(review.Rules))
		for i, rule := range review.Rules {
			bad.Rules[i] = rule
			bad.Rules[i].Sources = append([]string(nil), rule.Sources...)
			bad.Rules[i].Listeners = append([]FirewallPolicyListener(nil), rule.Listeners...)
		}
		mutate(&bad)
		if bad.ValidFor(request) {
			t.Errorf("accepted invalid firewall policy review: %s", name)
		}
	}

	wireReview := review
	wireReview.Warnings = []string{"x"}
	wire, err = json.Marshal(wireReview)
	if err != nil {
		t.Fatal(err)
	}
	var object map[string]any
	if err := json.Unmarshal(wire, &object); err != nil {
		t.Fatal(err)
	}
	for _, field := range []string{"rules", "current_ports", "warnings"} {
		removed := make(map[string]any, len(object))
		for key, value := range object {
			if key != field {
				removed[key] = value
			}
		}
		data, err := json.Marshal(removed)
		if err != nil || json.Unmarshal(data, &decoded) == nil {
			t.Errorf("accepted a firewall policy review without %s", field)
		}
		nulled := make(map[string]any, len(object))
		for key, value := range object {
			nulled[key] = value
		}
		nulled[field] = nil
		data, err = json.Marshal(nulled)
		if err != nil || json.Unmarshal(data, &decoded) == nil {
			t.Errorf("accepted a null firewall policy review field %s", field)
		}
	}
	for _, field := range []string{"sources", "listeners"} {
		nested := make(map[string]any, len(object))
		for key, value := range object {
			nested[key] = value
		}
		rules := nested["rules"].([]any)
		rule := make(map[string]any, len(rules[0].(map[string]any)))
		for key, value := range rules[0].(map[string]any) {
			rule[key] = value
		}
		delete(rule, field)
		rules = append([]any(nil), rules...)
		rules[0] = rule
		nested["rules"] = rules
		data, err := json.Marshal(nested)
		if err != nil || json.Unmarshal(data, &decoded) == nil {
			t.Errorf("accepted a firewall policy rule without %s", field)
		}
	}
	object["private"] = "value"
	private, err := json.Marshal(object)
	if err != nil || json.Unmarshal(private, &decoded) == nil {
		t.Fatal("accepted an unknown firewall policy review field")
	}
}

func TestFirewallPolicyApplyContract(t *testing.T) {
	request := FirewallPolicyApplyRequest{
		Subject: "oncall", Generation: 4, RequestID: strings.Repeat("b", 64),
		CandidateRevision: strings.Repeat("c", 64),
		Rules: []FirewallPolicyRule{
			{Protocol: "tcp", Port: 22, Sources: []string{"0.0.0.0/0"}},
		},
	}
	if !request.Valid() {
		t.Fatal("valid firewall policy apply request rejected")
	}
	for _, state := range []string{"pending", "confirmed"} {
		result := FirewallPolicyApplyResult{
			Service: "firewall", Action: "policy-apply", RequestID: request.RequestID,
			Generation: request.Generation, State: state, Revision: request.CandidateRevision,
		}
		if !result.ValidFor(request) {
			t.Fatalf("valid %s firewall apply result rejected", state)
		}
	}
	for name, bad := range map[string]FirewallPolicyApplyRequest{
		"subject":           {Generation: 4, RequestID: request.RequestID, CandidateRevision: request.CandidateRevision, Rules: request.Rules},
		"generation":        {Subject: "oncall", RequestID: request.RequestID, CandidateRevision: request.CandidateRevision, Rules: request.Rules},
		"request id":        {Subject: "oncall", Generation: 4, RequestID: strings.Repeat("B", 64), CandidateRevision: request.CandidateRevision, Rules: request.Rules},
		"candidate revision": {Subject: "oncall", Generation: 4, RequestID: request.RequestID, CandidateRevision: strings.Repeat("C", 64), Rules: request.Rules},
		"rules":             {Subject: "oncall", Generation: 4, RequestID: request.RequestID, CandidateRevision: request.CandidateRevision},
	} {
		if bad.Valid() {
			t.Errorf("accepted invalid firewall policy apply request: %s", name)
		}
	}
	for name, mutate := range map[string]func(*FirewallPolicyApplyResult){
		"service":    func(r *FirewallPolicyApplyResult) { r.Service = "nginx" },
		"action":     func(r *FirewallPolicyApplyResult) { r.Action = "policy-review" },
		"request":    func(r *FirewallPolicyApplyResult) { r.RequestID = strings.Repeat("d", 64) },
		"generation": func(r *FirewallPolicyApplyResult) { r.Generation++ },
		"revision":   func(r *FirewallPolicyApplyResult) { r.Revision = strings.Repeat("d", 64) },
		"state":      func(r *FirewallPolicyApplyResult) { r.State = "rolled_back" },
	} {
		result := FirewallPolicyApplyResult{
			Service: "firewall", Action: "policy-apply", RequestID: request.RequestID,
			Generation: request.Generation, State: "pending", Revision: request.CandidateRevision,
		}
		mutate(&result)
		if result.ValidFor(request) {
			t.Errorf("accepted invalid firewall policy apply result: %s", name)
		}
	}
}

func TestSubmissionAndResult(t *testing.T) {
	request := Submission{Subject: "admin-one", Generation: 2, Revision: strings.Repeat("a", 64), RequestID: strings.Repeat("b", 64)}
	result := Result{Service: "nginx", State: "reloaded", RequestID: request.RequestID, Health: "active"}
	if !request.Valid() || !result.ValidFor(request) {
		t.Fatal("valid reload rejected")
	}
	for _, mutate := range []func(*Submission){
		func(s *Submission) { s.Subject = "" }, func(s *Submission) { s.Subject = "bad/user" },
		func(s *Submission) { s.Generation = 0 }, func(s *Submission) { s.Revision = strings.Repeat("A", 64) },
		func(s *Submission) { s.RequestID = strings.Repeat("b", 32) },
	} {
		bad := request
		mutate(&bad)
		if bad.Valid() {
			t.Fatal("accepted malformed submission")
		}
	}
	for _, health := range []string{"active", "stopped", "failed", "unknown"} {
		out := result
		out.Health = health
		if out.Valid() != (health == "active") {
			t.Errorf("unexpected confirmed reload for health %q", health)
		}
		out.State = "unconfirmed"
		if !out.ValidFor(request) {
			t.Errorf("lost unconfirmed health %q", health)
		}
	}
	for _, mutate := range []func(*Result){
		func(r *Result) { r.Service = "php" }, func(r *Result) { r.Health = "ready" }, func(r *Result) { r.State = "queued" },
		func(r *Result) { r.RequestID = strings.Repeat("c", 64) }, func(r *Result) { r.RequestID = "bad" },
	} {
		bad := result
		mutate(&bad)
		if bad.ValidFor(request) {
			t.Fatal("accepted unverified reload result")
		}
	}
}

func TestStartRestartComponentReviewAndResult(t *testing.T) {
	for _, component := range []string{"pureftpd", "vsftpd", "postfix", "dovecot", "opendkim", "lemper-mail-author", "crowdsec", "monit", "postgres-16-analytics"} {
		t.Run(component, func(t *testing.T) {
			for action, health := range map[Action]string{"start": "stopped", "restart": "active"} {
				operation := ComponentOperation{component, action}
				path := "/v1/components/" + component + "/" + string(action) + "/review"
				if ComponentGatewayOperation(path, true) != operation {
					t.Fatalf("%s review was not routed", action)
				}
				review := Review{Service: component, Action: action, Health: health, Boot: "unknown",
					Generation: 2, Validation: "valid", Revision: strings.Repeat("a", 64), Sites: []string{},
					Version: "1.0-1", Source: "fixture-source", Ownership: "verified", ObservedAt: "2026-12-08T00:00:00Z"}
				if !review.Valid() {
					t.Fatalf("valid %s review rejected", action)
				}
				review.Sites = []string{"unrelated.example"}
				if review.Valid() {
					t.Fatalf("%s review accepted an unrelated site", action)
				}
				result := Result{Service: component, Action: action, State: string(action) + "ed",
					Health: "active", RequestID: strings.Repeat("b", 64)}
				if !result.Valid() {
					t.Fatalf("valid %s result rejected", action)
				}
			}
			stop := ComponentOperation{component, "stop"}
			if !stop.Valid() || !stop.eligible("active", "enabled", 0) || stop.eligible("stopped", "enabled", 0) {
				t.Fatal("stop requires an active service")
			}
			result := Result{Service: component, Action: "stop", State: "stopped", Health: "stopped", RequestID: strings.Repeat("b", 64)}
			if !result.Valid() {
				t.Fatal("stopped result rejected")
			}
			result.Health = "active"
			if result.Valid() {
				t.Fatal("active service reported stopped")
			}
		})
	}
}

func TestNamedPostgresRouteAndGrant(t *testing.T) {
	operation := ComponentOperation{"postgres-16-analytics", "restart"}
	if operation.PostgresCluster() != "16/analytics" ||
		ComponentGrantOperation(operation.Grant()) != operation ||
		ComponentServiceOperation("/services/postgres-16-analytics/restart") != operation ||
		ComponentGatewayOperation(operation.GatewayPath(false), false) != operation {
		t.Fatal("the named cluster must use the same target throughout the service workflow")
	}
	for _, path := range []string{
		"/services/postgres-016-analytics/restart",
		"/services/postgres-16-analytics/enable",
		"/services/postgres-16-analytics/restart/extra",
		"/services/postgres-16-analytics/restart%2f",
	} {
		if ComponentServiceOperation(path).Valid() {
			t.Fatalf("unsupported route accepted: %s", path)
		}
	}
}

func TestModSecurityReviewAndResultAreBoundToMode(t *testing.T) {
	o := ComponentOperation{"modsec", "enforce"}
	if ComponentGrantOperation(o.Grant()) != o || ComponentGatewayOperation(o.GatewayPath(true), true) != o ||
		(ComponentOperation{"modsec", "off"}).Valid() || o.TargetWAFMode() != "On" {
		t.Fatal("unexpected ModSecurity operation routing")
	}
	review := Review{Service: "modsec", Action: "enforce", Health: "active", WAFMode: "DetectionOnly",
		Generation: 2, Validation: "valid", Revision: strings.Repeat("a", 64), Sites: []string{},
		Version: "1.0.3-1build3", Source: "libnginx-mod-http-modsecurity", Ownership: "verified",
		ObservedAt: "2026-12-11T00:00:00Z"}
	if !review.Valid() {
		t.Fatal("reviewed enforcement should be available from detection mode")
	}
	for _, mode := range []string{"", "On", "custom"} {
		bad := review
		bad.WAFMode = mode
		if bad.Valid() {
			t.Fatalf("accepted a confirmation with current mode %q", mode)
		}
	}
	result := Result{Service: "modsec", Action: "enforce", RequestID: strings.Repeat("b", 64), Health: "active"}
	for _, state := range []string{"reloaded", "reverted", "unconfirmed"} {
		result.State = state
		if !result.Valid() {
			t.Fatalf("ModSecurity result %q was rejected", state)
		}
	}
	result.State, result.Action = "reloaded", "off"
	if result.Valid() {
		t.Fatal("accepted a result for an unsupported mode")
	}
}

func TestResticPackageReceiptRequiresTheReviewedActionAndRequest(t *testing.T) {
	o := ComponentOperation{"restic", "remove"}
	id := strings.Repeat("a", 64)
	request := PackageStatusRequest{Subject: "oncall", RequestID: id}
	received, foundID := PackageReceiptOperation("/services/restic/remove/jobs/" + id)
	if received != o || foundID != id || PackageStatusOperation(o.PackageStatusPath()) != o {
		t.Fatal("package receipt routes did not preserve the operation")
	}
	result := Result{Service: "restic", Action: "remove", RequestID: id, State: "succeeded", Health: "absent"}
	if !request.Matches(result, o) {
		t.Fatal("the verified removal result was rejected")
	}
	result.Health = "active"
	if request.Matches(result, o) {
		t.Fatal("a removal receipt cannot confirm a present package")
	}
	result.Health, result.RequestID = "absent", strings.Repeat("b", 64)
	if request.Matches(result, o) {
		t.Fatal("the receipt was accepted for a different request")
	}
}

func TestFail2banPackageOperationsOfferInstallAndUpdateOnly(t *testing.T) {
	id := strings.Repeat("a", 64)
	for _, action := range []Action{"install", "update"} {
		o := ComponentOperation{"fail2ban", action}
		if !o.Valid() || !o.IsPackage() || ComponentGrantOperation(o.Grant()) != o ||
			PackageStatusOperation(o.PackageStatusPath()) != o {
			t.Fatalf("missing Fail2ban package route for %s", action)
		}
		received, found := PackageReceiptOperation("/services/fail2ban/" + string(action) + "/jobs/" + id)
		if received != o || found != id {
			t.Fatalf("Fail2ban receipt route lost the %s operation", action)
		}
	}
	for _, action := range []Action{"start", "reload", "remove"} {
		if (ComponentOperation{"fail2ban", action}).IsPackage() {
			t.Fatalf("Fail2ban %s must not be a package action", action)
		}
	}
}

func TestMonitPackageOperationsOfferInstallAndUpdateOnly(t *testing.T) {
	id := strings.Repeat("a", 64)
	for _, action := range []Action{"install", "update"} {
		o := ComponentOperation{"monit", action}
		if !o.Valid() || !o.IsPackage() || ComponentGrantOperation(o.Grant()) != o ||
			PackageStatusOperation(o.PackageStatusPath()) != o {
			t.Fatalf("missing Monit package route for %s", action)
		}
		received, found := PackageReceiptOperation("/services/monit/" + string(action) + "/jobs/" + id)
		if received != o || found != id {
			t.Fatalf("Monit receipt route lost the %s operation", action)
		}
	}
	for _, action := range []Action{"start", "restart", "remove"} {
		if (ComponentOperation{"monit", action}).IsPackage() {
			t.Fatalf("Monit %s must not be a package action", action)
		}
	}
}

func TestModSecurityPackageUpdateImpact(t *testing.T) {
	o := ComponentOperation{"modsec", "update"}
	if !o.IsPackage() || ComponentGrantOperation(o.Grant()) != o || PackageStatusOperation(o.PackageStatusPath()) != o {
		t.Fatal("missing ModSecurity package update route")
	}
	p := PackagePlan{Distro: "ubuntu", Release: "24.04", Arch: "arm64", Reason: "ready",
		Installed: "1.0.3-1build3", Candidate: "1.0.3-1build3",
		Changes: []PackageChange{{Name: "modsecurity-crs", Action: "update", Installed: "3.3.5-1", Candidate: "3.3.5-2", Arch: "all"}}}
	if !p.validModSecurityUpdate() || p.ModSecurityRestartsNginx() {
		t.Fatal("a CRS-only update should require a reload")
	}
	p.Changes = append(p.Changes, PackageChange{Name: "libmodsecurity3t64", Action: "update",
		Installed: "3.0.12-1", Candidate: "3.0.12-2", Arch: "arm64"})
	if !p.validModSecurityUpdate() || !p.ModSecurityRestartsNginx() {
		t.Fatal("an engine update should require a restart")
	}
	p.Changes[1].Name = "nginx"
	if p.validModSecurityUpdate() {
		t.Fatal("accepted an unrelated update")
	}
}

func TestModSecurityCRSReviewOffersOnlyTheRulesPackage(t *testing.T) {
	o := ComponentOperation{"modsec", "update-crs"}
	if !o.IsPackage() || ComponentGrantOperation(o.Grant()) != o || PackageStatusOperation(o.PackageStatusPath()) != o ||
		o.AdapterVerb(true) != "modsec-review-update-crs" || (ComponentOperation{"restic", o.Action}).Valid() {
		t.Fatal("unexpected rules update routing")
	}
	rules := PackageChange{Name: "modsecurity-crs", Action: "update", Installed: "3.3.4-1", Candidate: "3.3.5-2", Arch: "all"}
	p := PackagePlan{Distro: "debian", Release: "12", Arch: "arm64", Installed: rules.Installed, Candidate: rules.Candidate,
		Reason: "ready", Changes: []PackageChange{rules}}
	review := Review{Service: o.Component, Action: o.Action, Generation: 1, Sites: []string{}, Health: "unknown",
		Validation: "valid", Revision: strings.Repeat("b", 64), ObservedAt: "2026-12-11T00:00:00Z", Package: &p}
	if !review.Valid() || p.ModSecurityRestartsNginx() {
		t.Fatal("the rules-only update should offer a graceful reload")
	}
	for _, changes := range [][]PackageChange{
		nil,
		{rules, {Name: "libmodsecurity3", Action: "update", Installed: "3.0.12-1", Candidate: "3.0.12-2", Arch: "arm64"}},
		{{Name: rules.Name, Action: "update", Installed: rules.Installed, Candidate: "3.3.5-3", Arch: "all"}},
		{{Name: rules.Name, Action: "update", Installed: rules.Installed, Candidate: rules.Candidate, Arch: "arm64"}},
	} {
		p.Changes = changes
		if review.Valid() {
			t.Fatalf("accepted a different rules update: %#v", changes)
		}
	}
	p.Changes, p.Reason, p.Candidate = nil, "current", p.Installed
	review.Revision, review.Validation = "", "unchecked"
	if !review.Valid() {
		t.Fatal("the current rules package should have a read-only review")
	}
}

func TestModSecurityRemovalReviewOffersOnlyTheConnector(t *testing.T) {
	o := ComponentOperation{"modsec", "remove"}
	if !o.IsPackage() || ComponentGrantOperation(o.Grant()) != o || PackageStatusOperation(o.PackageStatusPath()) != o {
		t.Fatal("missing ModSecurity connector removal route")
	}
	connector := PackageChange{Name: "libnginx-mod-http-modsecurity", Action: "remove", Installed: "1.0.3-1build3", Arch: "arm64"}
	p := PackagePlan{Distro: "ubuntu", Release: "24.04", Arch: connector.Arch, Installed: connector.Installed,
		Reason: "ready", Changes: []PackageChange{connector}}
	review := Review{Service: o.Component, Action: o.Action, Generation: 1, Sites: []string{}, Health: "unknown",
		Validation: "valid", Revision: strings.Repeat("b", 64), ObservedAt: "2026-12-11T00:00:00Z", Package: &p}
	if !review.Valid() || p.ModSecurityRestartsNginx() {
		t.Fatal("connector-only removal should offer a graceful reload")
	}
	for _, operation := range [][]PackageChange{
		nil,
		{{Name: "modsecurity-crs", Action: "remove", Installed: "3.3.5-2", Arch: "all"}},
		{connector, {Name: "libmodsecurity3t64", Action: "remove", Installed: "3.0.12-1", Arch: connector.Arch}},
		{{Name: connector.Name, Action: "remove", Installed: "1.0.3-1build2", Arch: connector.Arch}},
	} {
		p.Changes = operation
		if review.Valid() {
			t.Fatalf("accepted a different removal plan: %#v", operation)
		}
	}
	p.Changes, p.Reason = nil, "in-use"
	review.Revision, review.Validation = "", "unchecked"
	if !review.Valid() {
		t.Fatal("a dependency should block a confirmation")
	}
}

func TestModSecuritySiteEnrollmentReviewIsBoundToOneVhost(t *testing.T) {
	o := ComponentOperation{"modsec", "enroll"}
	if !o.Valid() || !o.IsSiteBound() || ComponentGrantOperation(o.Grant()) != o ||
		o.AdapterVerb(true) != "modsec-review-enroll" || (ComponentOperation{"restic", o.Action}).Valid() {
		t.Fatal("unexpected site enrollment routing")
	}
	if parsed, site := ComponentSiteServiceOperation("/services/modsec/enroll/site.example"); parsed != o || site != "site.example" {
		t.Fatal("panel route did not preserve the operation and site")
	}
	for _, path := range []string{
		"/services/modsec/enroll", "/services/modsec/enroll/Site.example", "/services/modsec/enroll/site",
		"/services/restic/enroll/site.example", "/services/modsec/remove/site.example",
	} {
		if parsed, _ := ComponentSiteServiceOperation(path); parsed.Valid() {
			t.Fatalf("accepted site route %q", path)
		}
	}
	request := ReviewRequest{Subject: "oncall", Site: "site.example"}
	if !request.ValidFor(o) || (ReviewRequest{Subject: "oncall"}).ValidFor(o) ||
		request.ValidFor(ComponentOperation{"modsec", "detect"}) {
		t.Fatal("site review request was not bound to its operation")
	}
	review := Review{Service: "modsec", Action: "enroll", Generation: 1, Sites: []string{"site.example"},
		Health: "active", Validation: "valid", Revision: strings.Repeat("a", 64), ObservedAt: "2026-12-13T00:00:00Z",
		Enrollment: "absent", Ownership: "verified", Version: "1.0.3-1", Source: "libnginx-mod-http-modsecurity"}
	if !review.Valid() {
		t.Fatal("valid site enrollment review rejected")
	}
	for _, mutate := range []func(*Review){
		func(r *Review) { r.Sites = nil }, func(r *Review) { r.Sites = []string{"site.example", "other.example"} },
		func(r *Review) { r.Enrollment = "enrolled" }, func(r *Review) { r.Enrollment = "unknown" },
		func(r *Review) { r.Ownership = "external" }, func(r *Review) { r.Health = "stopped" },
		func(r *Review) { r.Revision = "" }, func(r *Review) { r.Validation = "invalid" },
		func(r *Review) { r.WAFMode = "On" }, func(r *Review) { r.Boot = "enabled" },
	} {
		bad := review
		mutate(&bad)
		if bad.Valid() {
			t.Fatal("accepted an ineligible site enrollment review")
		}
	}
	review.Pending = true
	review.Revision, review.Validation = "", "unchecked"
	if !review.Valid() {
		t.Fatal("a pending operation should have a read-only review")
	}

	submission := Submission{Subject: "oncall", Generation: 1, Revision: strings.Repeat("a", 64),
		RequestID: strings.Repeat("b", 64), Site: "site.example"}
	if !submission.ValidFor(o) {
		t.Fatal("valid site submission rejected")
	}
	for _, bad := range []Submission{
		{Subject: "oncall", Generation: 1, Revision: submission.Revision, RequestID: submission.RequestID},
		{Subject: "oncall", Generation: 1, Revision: submission.Revision, RequestID: submission.RequestID, Site: "Site.example"},
	} {
		if bad.ValidFor(o) {
			t.Fatal("accepted a site submission without a valid domain binding")
		}
	}
	result := Result{Service: "modsec", Action: "enroll", RequestID: submission.RequestID,
		State: "reloaded", Health: "active", Site: "site.example"}
	if !result.ValidFor(submission) {
		t.Fatal("valid site enrollment result rejected")
	}
	for _, state := range []string{"unconfirmed", "reverted"} {
		out := result
		out.State = state
		if !out.ValidFor(submission) {
			t.Fatalf("site result state %q rejected", state)
		}
	}
	for _, mutate := range []func(*Result){
		func(r *Result) { r.Site = "" }, func(r *Result) { r.Site = "other.example" },
		func(r *Result) { r.Health = "stopped" }, func(r *Result) { r.State = "started" },
	} {
		bad := result
		mutate(&bad)
		if bad.ValidFor(submission) {
			t.Fatal("accepted a result for a different site or state")
		}
	}
}

func TestImageMagickReviewValidatesTheWholePackageTransaction(t *testing.T) {
	pkg := PackageChange{Name: "imagemagick-6-common", Action: "update", Installed: "8:6.9.12-1",
		Candidate: "8:6.9.12-2", Arch: "all"}
	plan := &PackagePlan{Distro: "debian", Release: "12", Arch: "amd64", Installed: pkg.Installed, Candidate: pkg.Candidate,
		Reason: "ready", PHPImagick: "present", Changes: []PackageChange{pkg}}
	review := Review{Service: "imagemagick", Action: "update", Generation: 1, Sites: []string{}, Health: "unknown",
		Validation: "valid", Revision: strings.Repeat("b", 64), ObservedAt: "2026-12-10T00:00:00Z", Package: plan}
	if !review.Valid() {
		t.Fatal("verified same-architecture update rejected")
	}
	for _, changes := range [][]PackageChange{
		nil,
		{pkg, pkg},
		{{Name: "libmagickwand-6.q16-6", Action: "update", Installed: "1", Candidate: "2", Arch: "arm64"}},
		{{Name: "php-imagick", Action: "remove", Installed: "1", Arch: "amd64"}},
	} {
		plan.Changes = changes
		if review.Valid() {
			t.Fatalf("accepted inconsistent ImageMagick changes: %+v", changes)
		}
	}
	plan.Changes = []PackageChange{pkg}
	review.Service = "quota"
	if review.Valid() {
		t.Fatal("accepted ImageMagick package changes for a different component")
	}
}

func TestBunReviewPinsTheNativeReleaseArchive(t *testing.T) {
	plan := PackagePlan{Distro: "debian", Release: "12", Arch: "arm64", Installed: "1.4.4", Candidate: "1.4.5",
		Reason: "ready", Archive: "bun-linux-aarch64.zip", Checksum: strings.Repeat("a", 64)}
	review := Review{Service: "bun", Action: "update", Generation: 1, Sites: []string{}, Health: "unknown",
		Validation: "valid", Revision: strings.Repeat("b", 64), ObservedAt: "2026-12-10T00:00:00Z", Package: &plan}
	if !review.Valid() {
		t.Fatal("verified Bun archive was rejected")
	}
	for _, fixture := range []struct{ candidate, archive, checksum string }{
		{"1.4.5", "bun-linux-x64.zip", plan.Checksum},
		{"1.4.5", plan.Archive, ""},
		{"1.4.5-canary", plan.Archive, plan.Checksum},
		{plan.Installed, plan.Archive, plan.Checksum},
	} {
		invalid := plan
		invalid.Candidate, invalid.Archive, invalid.Checksum = fixture.candidate, fixture.archive, fixture.checksum
		review.Package = &invalid
		if review.Valid() {
			t.Fatalf("accepted inconsistent Bun archive: %+v", invalid)
		}
	}
	review.Package, review.Service = &plan, "quota"
	if review.Valid() {
		t.Fatal("accepted Bun release metadata for a different component")
	}
}

func TestNamedPostgresStopAndDisableRequireVerifiedImpact(t *testing.T) {
	for _, action := range []Action{"stop", "disable"} {
		cluster := ComponentOperation{"postgres-16-analytics", action}
		if ComponentGrantOperation(cluster.Grant()) != cluster ||
			ComponentGatewayOperation(cluster.GatewayPath(true), true) != cluster ||
			(ComponentOperation{"postgres", action}).Valid() {
			t.Fatalf("%s grant must identify the registered cluster", action)
		}
		safe := PostgresImpact{Inventory: "complete", Bindings: []string{}, Links: "clear", Clients: "idle"}
		review := Review{Service: cluster.Component, Action: action, Health: "active", Boot: "enabled",
			Generation: 2, Validation: "valid", Revision: strings.Repeat("a", 64), Sites: []string{},
			Version: "16.0-1", Source: "postgresql-16", Ownership: "verified", ObservedAt: "2026-12-10T00:00:00Z", Impact: &safe}
		if !review.Valid() {
			t.Fatalf("valid %s review rejected", action)
		}
		for _, blocked := range []*PostgresImpact{
			nil,
			{Inventory: "complete", Bindings: []string{"site:example.com"}, Links: "unchecked", Clients: "unchecked"},
			{Inventory: "complete", Bindings: []string{}, Links: "blocked", Clients: "unchecked"},
			{Inventory: "complete", Bindings: []string{}, Links: "clear", Clients: "busy"},
		} {
			review.Impact = blocked
			if review.Valid() {
				t.Fatalf("%s review accepted a revision with unverified impact", action)
			}
			if blocked != nil {
				unavailable := review
				unavailable.Revision, unavailable.Validation = "", "unchecked"
				if !unavailable.Valid() {
					t.Fatalf("rejected the %s review intended to show blockers", action)
				}
			}
		}
	}
}

func TestKnotBootReviewAndResult(t *testing.T) {
	review := Review{
		Service: "dns", Action: "disable", Generation: 2, Validation: "valid", Revision: strings.Repeat("a", 64),
		Health: "active", Boot: "enabled", Sites: []string{}, Version: "3.2.6-1", Source: "knot",
		Ownership: "verified", ObservedAt: "2026-11-29T00:00:00Z",
	}
	if !review.Valid() {
		t.Fatal("valid boot review rejected")
	}
	for _, change := range []func(*Review){
		func(r *Review) { r.Boot = "" },
		func(r *Review) { r.Boot = "enabled-runtime" },
		func(r *Review) { r.Sites = []string{"example.test"} },
		func(r *Review) { r.Pending = true },
	} {
		got := review
		change(&got)
		if got.Valid() {
			t.Errorf("accepted an actionable review with an ineligible state: %+v", got)
		}
	}
	review.Action, review.Boot, review.Health, review.Sites = "enable", "disabled", "stopped", []string{"example.test"}
	if !review.Valid() {
		t.Fatal("enabling a stopped Knot service with published zones must be reviewable")
	}
	result := Result{Service: "dns", Action: "enable", State: "enabled", Health: "stopped", Boot: "enabled", RequestID: strings.Repeat("b", 64)}
	if !result.Valid() {
		t.Fatal("confirmed activation preserving the stopped state rejected")
	}
	result.Boot = "disabled"
	if result.Valid() {
		t.Fatal("accepted a confirmed activation with the wrong boot state")
	}
}

func TestPackagePhaseOnlyDescribesRunningTransactions(t *testing.T) {
	result := Result{Service: "restic", Action: "install", State: "running", Health: "unknown", RequestID: strings.Repeat("a", 64), Phase: "applying"}
	if !result.Valid() {
		t.Fatal("missing package progress")
	}
	result.Phase = "arbitrary diagnostic"
	if result.Valid() {
		t.Fatal("untrusted phase accepted")
	}
	result.Phase = "preparing"
	result.State = "queued"
	if result.Valid() {
		t.Fatal("phase on a non-running job")
	}
}

func TestCrowdSecPackageOperations(t *testing.T) {
	id := strings.Repeat("c", 64)
	for _, action := range []Action{"install", "update", "remove"} {
		o := ComponentOperation{"crowdsec", action}
		got, request := PackageReceiptOperation("/services/crowdsec/" + string(action) + "/jobs/" + id)
		if !o.Valid() || !o.IsPackage() || ComponentGrantOperation(o.Grant()) != o ||
			PackageStatusOperation(o.PackageStatusPath()) != o || got != o || request != id {
			t.Fatalf("incorrect CrowdSec package route for %s", action)
		}
	}
}
