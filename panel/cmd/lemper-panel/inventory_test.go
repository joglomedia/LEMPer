package main

import (
	"strings"
	"testing"
)

func TestInventoryListRequiresExactSubjectRoleAndBoundedDocument(t *testing.T) {
	const doc = `{"version":1,"subject":"customer","role":"hosting","quota":"available","grants":[]}`
	for _, test := range []struct {
		name, document, subject, role string
		want                          bool
	}{
		{"enrolled", doc, "customer", "hosting", true},
		{"other subject", doc, "other", "hosting", false},
		{"other role", doc, "customer", "operator", false},
		{"truncated", doc[:len(doc)-1], "customer", "hosting", false},
		{"oversized", doc + strings.Repeat(" ", maxInventoryBytes), "customer", "hosting", false},
	} {
		t.Run(test.name, func(t *testing.T) {
			if got := inventoryLists(strings.NewReader(test.document), test.subject, test.role); got != test.want {
				t.Fatalf("inventoryLists() = %v; want %v", got, test.want)
			}
		})
	}
}
