package main

import (
	"context"
	"slices"

	"github.com/joglomedia/LEMPer/panel/internal/appjobs"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/server"
)

type appsBackend struct{ gateway appjobs.Backend }

func (b appsBackend) Catalog(ctx context.Context, subject string) (appjobs.Catalog, error) {
	catalog, err := b.gateway.Catalog(ctx, subject)
	if err != nil {
		return appjobs.Catalog{}, err
	}
	var visible appjobs.Catalog
	err = withCurrentSnapshot(server.Tenant, subject, func(snapshot *inventory.Snapshot) error {
		visible = visibleApps(snapshot, subject, catalog)
		return nil
	})
	if err != nil {
		return appjobs.Catalog{}, appjobs.ErrDenied
	}
	return visible, nil
}

func visibleApps(snapshot *inventory.Snapshot, subject string, catalog appjobs.Catalog) appjobs.Catalog {
	visible := appjobs.Catalog{Resources: make([]appjobs.Resource, 0, len(catalog.Resources))}
	for _, resource := range catalog.Resources {
		grant, ok := snapshot.Resolve(subject, "hosting", resource.ID, resource.Kind+".read", resource.Generation)
		if !ok || grant.Kind != resource.Kind || grant.Name != resource.Key() {
			continue
		}
		if !slices.Contains(grant.Actions, "app.runtime.switch") {
			resource.Choices = []string{}
			resource.Revision = ""
		}
		visible.Resources = append(visible.Resources, resource)
	}
	return visible
}

func (b appsBackend) Switch(ctx context.Context, input appjobs.Submission) (appjobs.Result, error) {
	if err := authorizeAppSwitch(input); err != nil {
		return appjobs.Result{}, err
	}
	result, err := b.gateway.Switch(ctx, input)
	if check := authorizeAppSwitch(input); check != nil {
		return appjobs.Result{}, check
	}
	return result, err
}

func authorizeAppSwitch(input appjobs.Submission) error {
	err := withCurrentSnapshot(server.Tenant, input.Subject, func(snapshot *inventory.Snapshot) error {
		return checkAppSwitch(snapshot, input)
	})
	if err == errDenied {
		return appjobs.ErrDenied
	}
	return err
}

func checkAppSwitch(snapshot *inventory.Snapshot, input appjobs.Submission) error {
	_, grants, ok := snapshot.List(input.Subject, "hosting")
	if ok {
		for _, grant := range grants {
			if grant.ID != input.App {
				continue
			}
			if grant.Kind != "app" || !slices.Contains(grant.Actions, "app.read") || !slices.Contains(grant.Actions, "app.runtime.switch") {
				return appjobs.ErrDenied
			}
			if grant.Generation != input.Generation {
				return appjobs.ErrConflict
			}
			return nil
		}
	}
	return appjobs.ErrDenied
}
