package main

import (
	"slices"

	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/server"
)

func currentAdmin(subject string) (*inventory.AdminDashboard, error) {
	var dashboard *inventory.AdminDashboard
	err := withCurrentSnapshot(server.Admin, subject, func(snapshot *inventory.Snapshot) error {
		_, grants, ok := snapshot.List(subject, "operator")
		if !ok {
			return errDenied
		}
		for _, grant := range grants {
			if grant.Kind == "stack" && grant.Name == "localhost" && slices.Contains(grant.Actions, "health.read") {
				data, err := readCompanion(server.Admin, subject)
				if err != nil {
					return server.ErrAdminUnavailable
				}
				dashboard, err = inventory.ParseAdminDashboard(data, subject)
				if err != nil || dashboard.Stack != grant.ID || dashboard.Generation != grant.Generation {
					return server.ErrAdminUnavailable
				}
				dashboard.CanReloadNginx = slices.Contains(grant.Actions, "service.nginx.reload")
				dashboard.SecurityRead = slices.Contains(grant.Actions, "security.read")
				dashboard.FirewallReview = slices.Contains(grant.Actions, "firewall.review")
				dashboard.ServiceActions = grant.Actions
				return nil
			}
		}
		return errDenied
	})
	if err != nil {
		return nil, err
	}
	return dashboard, nil
}
