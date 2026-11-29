package main

import (
	"strings"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/server"
)

func TestInventoryListRequiresExactSubjectRoleAndBoundedDocument(t *testing.T) {
	const doc = `{"version":1,"subject":"customer","role":"hosting","quota":"available","grants":[]}`
	for _, test := range []struct {
		name, document, subject string
		role                    server.Role
		want                    bool
	}{
		{"enrolled", doc, "customer", server.Tenant, true},
		{"other subject", doc, "other", server.Tenant, false},
		{"other role", doc, "customer", server.Admin, false},
		{"truncated", doc[:len(doc)-1], "customer", server.Tenant, false},
		{"oversized", doc + strings.Repeat(" ", maxInventoryBytes), "customer", server.Tenant, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			if _, got := subjectSnapshot(strings.NewReader(test.document), test.role, test.subject); got != test.want {
				t.Fatalf("subjectSnapshot() = %v; want %v", got, test.want)
			}
		})
	}
}
