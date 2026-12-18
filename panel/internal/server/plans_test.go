package server

import (
	"context"
	"net/http"
	"net/url"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/joglomedia/LEMPer/panel/internal/accountjobs"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
)

type providerPlanFixture struct {
	testAccountBackend
	plan func(accountjobs.PlanRequest) (accountjobs.PlanResponse, error)
}

func (p providerPlanFixture) Plan(_ context.Context, input accountjobs.PlanRequest) (accountjobs.PlanResponse, error) {
	return p.plan(input)
}

func TestProviderPlanReviewBindsAssignment(t *testing.T) {
	store := openStore(t, filepath.Join(t.TempDir(), "admin.db"), Admin)
	session := stackSession(t, store, Admin)
	target := accountjobs.ManagedPlan{Name: "larger", Revision: strings.Repeat("b", 64),
		Limits: accountjobs.QuotaLimits{DiskSoft: 1024, DiskHard: 4096, InodeHard: 200, MaxSites: 2, MaxApps: 3,
			MaxDatabases: 1, MaxDBUsers: 4, MaxMailboxes: 1, MaxAliases: 5}}
	applies := 0
	reserved := uint64(1)
	appsReserved := uint64(1)
	dbUsersReserved := uint64(1)
	aliases := uint64(4)
	backend := providerPlanFixture{
		testAccountBackend: testAccountBackend{catalog: func(string) (accountjobs.Catalog, error) {
			return accountCatalog(), nil
		}},
		plan: func(input accountjobs.PlanRequest) (accountjobs.PlanResponse, error) {
			if input.Actor != operatorID {
				t.Fatalf("unexpected actor %q", input.Actor)
			}
			switch input.Action {
			case "catalog":
				return accountjobs.PlanResponse{Plans: []accountjobs.ManagedPlan{target}}, nil
			case "review":
				return accountjobs.PlanResponse{Review: &accountjobs.PlanReview{Subject: customerID, Current: "basic",
					Revision: strings.Repeat("a", 64), Destination: target, DiskUsed: 512, InodesUsed: 12,
					SitesRegistered: 1, SitesReserved: reserved, AppsRegistered: 2, AppsReserved: appsReserved,
					DatabasesRegistered: 1, DBUsersRegistered: 2, DBUsersReserved: dbUsersReserved, Mailboxes: 1, Aliases: aliases}}, nil
			case "assign":
				applies++
				return accountjobs.PlanResponse{Result: &accountjobs.Result{State: "complete", Stage: "complete",
					Subject: input.Subject}}, nil
			}
			t.Fatalf("unexpected action %s", input.Action)
			return accountjobs.PlanResponse{}, nil
		},
	}
	h, err := NewAdminAccountsHandler(store, func(actor string) bool { return actor == operatorID }, func(string) (*inventory.AdminDashboard, error) {
		return nil, nil
	}, nil, backend)
	if err != nil {
		t.Fatal(err)
	}
	page := getAccess(h, "/plans", session)
	requireResponse(t, page, 200, "Create a plan", "Retire plan", "larger", "Managed app limit", "Managed database user limit")
	nonce := responseCookie(t, page, Admin, "csrf")
	requireResponse(t, getAccess(h, "/accounts?q=customer.test", session), 200, customerID, "/plans/review")
	requireResponse(t, getAccess(h, "/accounts?q=unmatched", session), 200, "No account matches this search.")
	requireResponse(t, getAccess(h, "/accounts?q=x&q=y", session), http.StatusBadRequest)
	review := postAccess(h, "/plans/review", url.Values{"subject": {customerID}, "plan": {"larger"}}, nonce, session)
	requireResponse(t, review, 200, "Review plan assignment", "512 KiB", "4096",
		"1 registered, 1 reserved, 2 allowed", "2 registered, 1 reserved, 3 allowed",
		"1 registered, 0 reserved, 1 allowed", "2 registered, 1 reserved, 4 allowed", "4 used, 5 allowed")
	form := url.Values{}
	for _, key := range []string{"csrf", "action", "name", "subject", "revision", "request_id", "disk_soft", "disk_hard",
		"inode_soft", "inode_hard", "max_sites", "max_apps", "max_databases", "max_db_users", "max_mailboxes", "max_aliases"} {
		pattern := regexp.MustCompile(`name="` + key + `" value="([^"]+)"`)
		match := pattern.FindStringSubmatch(review.Body.String())
		if len(match) != 2 {
			t.Fatalf("review form is missing %s", key)
		}
		form.Set(key, match[1])
	}
	form.Set("name", "other")
	requireResponse(t, sendAccess(h, formRequest("/plans/apply", form.Encode()), session, nonce), 403)
	form.Set("name", "larger")
	requireResponse(t, sendAccess(h, formRequest("/plans/apply", form.Encode()), session, nonce), 200, "Plan assigned")
	if applies != 1 {
		t.Fatalf("got %d assignment calls", applies)
	}
	reserved = 2
	over := postAccess(h, "/plans/review", url.Values{"subject": {customerID}, "plan": {"larger"}}, nonce, session)
	requireResponse(t, over, 200, "1 registered, 2 reserved, 2 allowed", "Current usage exceeds")
	if strings.Contains(over.Body.String(), ">Assign plan</button>") {
		t.Fatal("over-capacity site assignment was offered")
	}
	reserved = 1
	appsReserved = 2
	over = postAccess(h, "/plans/review", url.Values{"subject": {customerID}, "plan": {"larger"}}, nonce, session)
	requireResponse(t, over, 200, "2 registered, 2 reserved, 3 allowed", "Current usage exceeds")
	if strings.Contains(over.Body.String(), ">Assign plan</button>") {
		t.Fatal("over-capacity app assignment was offered")
	}
	appsReserved = 1
	dbUsersReserved = 3
	over = postAccess(h, "/plans/review", url.Values{"subject": {customerID}, "plan": {"larger"}}, nonce, session)
	requireResponse(t, over, 200, "2 registered, 3 reserved, 4 allowed", "Current usage exceeds")
	if strings.Contains(over.Body.String(), ">Assign plan</button>") {
		t.Fatal("over-capacity database user assignment was offered")
	}
	dbUsersReserved = 1
	aliases = 6
	over = postAccess(h, "/plans/review", url.Values{"subject": {customerID}, "plan": {"larger"}}, nonce, session)
	requireResponse(t, over, 200, "6 used, 5 allowed", "Current usage exceeds")
	if strings.Contains(over.Body.String(), ">Assign plan</button>") {
		t.Fatal("over-capacity alias assignment was offered")
	}
}
