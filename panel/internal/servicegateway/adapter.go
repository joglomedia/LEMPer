package servicegateway

import (
	"context"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
)

const (
	adapterName   = "panel_service_job.sh"
	reviewTimeout = 30 * time.Second
	reloadTimeout = 50 * time.Second
)

type commandAdapter struct{ installation string }

var _ servicejobs.FirewallBackend = commandAdapter{}
var _ servicejobs.FirewallPolicyBackend = commandAdapter{}
var _ servicejobs.FirewallPolicyApplyBackend = commandAdapter{}

func (a commandAdapter) Review(ctx context.Context, subject string) (servicejobs.Review, error) {
	var result servicejobs.Review
	err := a.run(ctx, reviewTimeout, "review", servicejobs.ReviewRequest{Subject: subject}, &result)
	return result, err
}

func (a commandAdapter) Reload(ctx context.Context, input servicejobs.Submission) (servicejobs.Result, error) {
	var result servicejobs.Result
	err := a.run(ctx, reloadTimeout, "reload", input, &result)
	return result, err
}

func (a commandAdapter) PHPReview(ctx context.Context, service servicejobs.PHPService, action servicejobs.PHPAction, subject string) (servicejobs.Review, error) {
	if !service.Valid() || !action.Valid() {
		return servicejobs.Review{}, servicejobs.ErrDenied
	}
	var result servicejobs.Review
	err := a.run(ctx, reviewTimeout, service.AdapterVerb(action, true), servicejobs.ReviewRequest{Subject: subject}, &result)
	return result, err
}

func (a commandAdapter) PHPSubmit(ctx context.Context, service servicejobs.PHPService, action servicejobs.PHPAction, input servicejobs.Submission) (servicejobs.Result, error) {
	if !service.Valid() || !action.Valid() {
		return servicejobs.Result{}, servicejobs.ErrDenied
	}
	var result servicejobs.Result
	err := a.run(ctx, reloadTimeout, service.AdapterVerb(action, false), input, &result)
	return result, err
}

func (a commandAdapter) ComponentReview(ctx context.Context, o servicejobs.ComponentOperation, subject string) (servicejobs.Review, error) {
	if !o.Valid() || o.IsSiteBound() {
		return servicejobs.Review{}, servicejobs.ErrDenied
	}
	var result servicejobs.Review
	err := a.run(ctx, reviewTimeout, o.AdapterVerb(true), servicejobs.ReviewRequest{Subject: subject}, &result)
	return result, err
}

func (a commandAdapter) ComponentSubmit(ctx context.Context, o servicejobs.ComponentOperation, input servicejobs.Submission) (servicejobs.Result, error) {
	if !o.Valid() || o.IsSiteBound() || !input.ValidFor(o) {
		return servicejobs.Result{}, servicejobs.ErrDenied
	}
	var result servicejobs.Result
	err := a.run(ctx, reloadTimeout, o.AdapterVerb(false), input, &result)
	return result, err
}

func (a commandAdapter) ComponentSiteReview(ctx context.Context, o servicejobs.ComponentOperation, site, subject string) (servicejobs.Review, error) {
	input := servicejobs.ReviewRequest{Subject: subject, Site: site}
	if !o.IsSiteBound() || !input.ValidFor(o) {
		return servicejobs.Review{}, servicejobs.ErrDenied
	}
	var result servicejobs.Review
	err := a.run(ctx, reviewTimeout, o.AdapterVerb(true), input, &result)
	return result, err
}

func (a commandAdapter) ComponentSiteSubmit(ctx context.Context, o servicejobs.ComponentOperation, site string, input servicejobs.Submission) (servicejobs.Result, error) {
	if !o.IsSiteBound() || input.Site != site || !input.ValidFor(o) {
		return servicejobs.Result{}, servicejobs.ErrDenied
	}
	var result servicejobs.Result
	err := a.run(ctx, reloadTimeout, o.AdapterVerb(false), input, &result)
	return result, err
}

func (a commandAdapter) PackageStatus(ctx context.Context, o servicejobs.ComponentOperation, input servicejobs.PackageStatusRequest) (servicejobs.Result, error) {
	if !o.IsPackage() || !input.Valid() {
		return servicejobs.Result{}, servicejobs.ErrDenied
	}
	var result servicejobs.Result
	err := a.run(ctx, reviewTimeout, o.AdapterVerb(false)+"-status", input, &result)
	return result, err
}

func (a commandAdapter) FirewallReview(ctx context.Context, input servicejobs.FirewallReviewRequest) (servicejobs.FirewallReview, error) {
	if !input.Valid() {
		return servicejobs.FirewallReview{}, servicejobs.ErrDenied
	}
	var result servicejobs.FirewallReview
	err := a.run(ctx, reviewTimeout, "firewall-review", input, &result)
	return result, err
}

func (a commandAdapter) FirewallPolicyReview(ctx context.Context, input servicejobs.FirewallPolicyReviewRequest) (servicejobs.FirewallPolicyReview, error) {
	if !input.Valid() {
		return servicejobs.FirewallPolicyReview{}, servicejobs.ErrDenied
	}
	var result servicejobs.FirewallPolicyReview
	err := a.runLimit(ctx, reviewTimeout, "firewall-policy-review", input, &result, servicejobs.MaxPolicyRequest)
	return result, err
}

func (a commandAdapter) FirewallPolicyApply(ctx context.Context, input servicejobs.FirewallPolicyApplyRequest) (servicejobs.FirewallPolicyApplyResult, error) {
	if !input.Valid() {
		return servicejobs.FirewallPolicyApplyResult{}, servicejobs.ErrDenied
	}
	var result servicejobs.FirewallPolicyApplyResult
	err := a.runLimit(ctx, reloadTimeout, "firewall-policy-apply", input, &result, servicejobs.MaxPolicyApplyRequest)
	return result, err
}

func (a commandAdapter) run(ctx context.Context, timeout time.Duration, action string, input, result any) error {
	return a.runLimit(ctx, timeout, action, input, result, servicejobs.MaxRequest)
}

func (a commandAdapter) runLimit(ctx context.Context, timeout time.Duration, action string, input, result any, maxRequest int) error {
	if a.installation == "" || gateway.ReadInstallation(gateway.InstallationPath) != a.installation {
		return servicejobs.ErrDenied
	}
	path := gateway.TrustedAdapter(adapterName)
	if path == "" {
		return servicejobs.ErrUnavailable
	}
	return a.runCommandLimit(ctx, timeout, path, action, input, result, maxRequest)
}

func (a commandAdapter) runCommand(ctx context.Context, timeout time.Duration, path, action string, input, result any) error {
	return a.runCommandLimit(ctx, timeout, path, action, input, result, servicejobs.MaxRequest)
}

func (a commandAdapter) runCommandLimit(ctx context.Context, timeout time.Duration, path, action string, input, result any, maxRequest int) error {
	switch gateway.RunAdapter(ctx, timeout, path, action, "LEMPER_PANEL_INSTALLATION="+a.installation, input, result, maxRequest, servicejobs.MaxResponse) {
	case 0:
		return nil
	case 3:
		return servicejobs.ErrDenied
	case 4:
		return servicejobs.ErrConflict
	case 5:
		return servicejobs.ErrBusy
	case 6:
		return servicejobs.ErrNoPackageJob
	default:
		return servicejobs.ErrUnavailable
	}
}
