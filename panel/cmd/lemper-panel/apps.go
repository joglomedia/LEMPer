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
		if !slices.Contains(grant.Actions, "site.app.deploy") {
			resource.Deployment = nil
		}
		visible.Resources = append(visible.Resources, resource)
	}
	return visible
}

func (b appsBackend) Switch(ctx context.Context, input appjobs.Submission) (appjobs.Result, error) {
	return runAppAction(input.Subject, func(snapshot *inventory.Snapshot) error {
		return checkAppGrant(snapshot, input.Subject, input.App, input.Generation, "app", "app.runtime.switch")
	}, func() (appjobs.Result, error) { return b.gateway.Switch(ctx, input) })
}

func (b appsBackend) Deploy(ctx context.Context, input appjobs.DeployRequest) (appjobs.DeployResult, error) {
	return runAppAction(input.Subject, func(snapshot *inventory.Snapshot) error {
		return checkAppGrant(snapshot, input.Subject, input.Site, input.Generation, "site", "site.app.deploy")
	}, func() (appjobs.DeployResult, error) {
		return b.gateway.Deploy(ctx, input)
	})
}

func runAppAction[T any](subject string, check func(*inventory.Snapshot) error, run func() (T, error)) (T, error) {
	var zero T
	authorize := func() error {
		err := withCurrentSnapshot(server.Tenant, subject, check)
		if err == errDenied {
			return appjobs.ErrDenied
		}
		return err
	}
	if err := authorize(); err != nil {
		return zero, err
	}
	result, err := run()
	if current := authorize(); current != nil {
		return zero, current
	}
	return result, err
}

func checkAppGrant(snapshot *inventory.Snapshot, subject, id string, generation int32, kind, action string) error {
	_, grants, ok := snapshot.List(subject, "hosting")
	if ok {
		for _, grant := range grants {
			if grant.ID != id {
				continue
			}
			if grant.Kind != kind || !slices.Contains(grant.Actions, kind+".read") || !slices.Contains(grant.Actions, action) {
				return appjobs.ErrDenied
			}
			if grant.Generation != generation {
				return appjobs.ErrConflict
			}
			return nil
		}
	}
	return appjobs.ErrDenied
}
