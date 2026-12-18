package backupjobs

import (
	"strings"
	"testing"
)

func restoreRequest() RestoreRequest {
	return RestoreRequest{Subject: "customer-01", Site: "site-one", Generation: 3,
		RequestID: strings.Repeat("a", 32), Snapshot: strings.Repeat("b", 64)}
}

func TestRestoreRequestValidation(t *testing.T) {
	for _, tc := range []struct {
		name   string
		mutate func(*RestoreRequest)
		valid  bool
	}{
		{"current", func(*RestoreRequest) {}, true},
		{"subject", func(r *RestoreRequest) { r.Subject = "Customer-01" }, false},
		{"site", func(r *RestoreRequest) { r.Site = "../site" }, false},
		{"generation zero", func(r *RestoreRequest) { r.Generation = 0 }, false},
		{"generation negative", func(r *RestoreRequest) { r.Generation = -1 }, false},
		{"request id", func(r *RestoreRequest) { r.RequestID = strings.Repeat("A", 32) }, false},
		{"request id length", func(r *RestoreRequest) { r.RequestID = "abc" }, false},
		{"snapshot", func(r *RestoreRequest) { r.Snapshot = strings.Repeat("B", 64) }, false},
		{"snapshot length", func(r *RestoreRequest) { r.Snapshot = strings.Repeat("b", 63) }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			request := restoreRequest()
			tc.mutate(&request)
			if got := request.Valid(); got != tc.valid {
				t.Fatalf("Valid() = %t, want %t", got, tc.valid)
			}
		})
	}
}

func TestRestoreResultRequiresMatchingAppliedReceipt(t *testing.T) {
	request := restoreRequest()
	result := RestoreResult{Site: request.Site, Domain: "shared.test", RequestID: request.RequestID,
		State: "applied", Snapshot: request.Snapshot, BackedUpAt: 1700000000, VerifiedAt: 1700000010,
		Files: 4, Bytes: 8192, Staging: strings.Repeat("c", 64) + "/" + request.RequestID}
	for _, tc := range []struct {
		name   string
		mutate func(*RestoreResult)
		valid  bool
	}{
		{"applied", func(*RestoreResult) {}, true},
		{"pending", func(r *RestoreResult) { r.State = "pending" }, false},
		{"site", func(r *RestoreResult) { r.Site = "other" }, false},
		{"domain", func(r *RestoreResult) { r.Domain = "Shared.Test" }, false},
		{"request id", func(r *RestoreResult) { r.RequestID = strings.Repeat("d", 32) }, false},
		{"snapshot", func(r *RestoreResult) { r.Snapshot = strings.Repeat("b", 63) }, false},
		{"different snapshot", func(r *RestoreResult) { r.Snapshot = strings.Repeat("c", 64) }, false},
		{"backed up at", func(r *RestoreResult) { r.BackedUpAt = 0 }, false},
		{"verification order", func(r *RestoreResult) { r.VerifiedAt = r.BackedUpAt - 1 }, false},
		{"negative files", func(r *RestoreResult) { r.Files = -1 }, false},
		{"negative bytes", func(r *RestoreResult) { r.Bytes = -1 }, false},
		{"staging", func(r *RestoreResult) { r.Staging = "../" + request.RequestID }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			receipt := result
			tc.mutate(&receipt)
			if got := receipt.ValidFor(request); got != tc.valid {
				t.Fatalf("ValidFor() = %t, want %t", got, tc.valid)
			}
		})
	}
}
