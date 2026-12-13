package servicejobs

import (
	"context"
	"net/http"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

const (
	ReviewTimeout = 35 * time.Second
	ClientTimeout = 55 * time.Second
)

type client struct{ http *http.Client }

func NewClient() Backend {
	return &client{http: gateway.RootClient(GatewaySocket, ClientTimeout, ErrUnavailable)}
}

func (c *client) Review(ctx context.Context, subject string) (Review, error) {
	return c.review(ctx, ReviewPath, "nginx", "", subject, "")
}

func (c *client) PHPReview(ctx context.Context, service PHPService, action PHPAction, subject string) (Review, error) {
	if !service.Valid() || !action.Valid() {
		return Review{}, ErrDenied
	}
	return c.review(ctx, service.GatewayPath(action, true), string(service), action.WireAction(), subject, "")
}

func (c *client) review(ctx context.Context, path, service string, action PHPAction, subject, site string) (Review, error) {
	input := ReviewRequest{Subject: subject, Site: site}
	if !input.Valid() {
		return Review{}, ErrDenied
	}
	ctx, cancel := context.WithTimeout(ctx, ReviewTimeout)
	defer cancel()
	var result Review
	if err := c.call(ctx, path, input, &result); err != nil {
		return Review{}, err
	}
	if result.Service != service || result.Action != action || !result.Valid() {
		return Review{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) Reload(ctx context.Context, input Submission) (Result, error) {
	return c.submit(ctx, ReloadPath, "nginx", "", input)
}

func (c *client) FirewallReview(ctx context.Context, input FirewallReviewRequest) (FirewallReview, error) {
	if !input.Valid() {
		return FirewallReview{}, ErrDenied
	}
	ctx, cancel := context.WithTimeout(ctx, ReviewTimeout)
	defer cancel()
	var result FirewallReview
	if err := c.call(ctx, FirewallReviewPath, input, &result); err != nil {
		return FirewallReview{}, err
	}
	if !result.ValidFor(input) {
		return FirewallReview{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) FirewallPolicyReview(ctx context.Context, input FirewallPolicyReviewRequest) (FirewallPolicyReview, error) {
	if !input.Valid() {
		return FirewallPolicyReview{}, ErrDenied
	}
	ctx, cancel := context.WithTimeout(ctx, ReviewTimeout)
	defer cancel()
	var result FirewallPolicyReview
	if err := c.call(ctx, FirewallPolicyPath, input, &result); err != nil {
		return FirewallPolicyReview{}, err
	}
	if !result.ValidFor(input) {
		return FirewallPolicyReview{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) FirewallPolicyApply(ctx context.Context, input FirewallPolicyApplyRequest) (FirewallPolicyApplyResult, error) {
	if !input.Valid() {
		return FirewallPolicyApplyResult{}, ErrDenied
	}
	ctx, cancel := context.WithTimeout(ctx, ClientTimeout)
	defer cancel()
	var result FirewallPolicyApplyResult
	if err := c.call(ctx, FirewallPolicyApplyPath, input, &result); err != nil {
		return FirewallPolicyApplyResult{}, err
	}
	if !result.ValidFor(input) {
		return FirewallPolicyApplyResult{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) PHPSubmit(ctx context.Context, service PHPService, action PHPAction, input Submission) (Result, error) {
	if !service.Valid() || !action.Valid() {
		return Result{}, ErrDenied
	}
	return c.submit(ctx, service.GatewayPath(action, false), string(service), action.WireAction(), input)
}

func (c *client) submit(ctx context.Context, path, service string, action PHPAction, input Submission) (Result, error) {
	if !input.Valid() {
		return Result{}, ErrConflict
	}
	var result Result
	if err := c.call(ctx, path, input, &result); err != nil {
		return Result{}, err
	}
	if result.Service != service || result.Action != action || !result.ValidFor(input) {
		return Result{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) call(ctx context.Context, path string, input, output any) error {
	switch gateway.PostJSON(ctx, c.http, path, input, output, MaxRequest, MaxResponse) {
	case http.StatusOK:
		return nil
	case http.StatusForbidden:
		return ErrDenied
	case http.StatusConflict:
		return ErrConflict
	case http.StatusTooManyRequests:
		return ErrBusy
	case http.StatusNotFound:
		if PackageStatusOperation(path).IsPackage() {
			return ErrNoPackageJob
		}
		return ErrUnavailable
	default:
		return ErrUnavailable
	}
}

func (c *client) ComponentReview(ctx context.Context, operation ComponentOperation, subject string) (Review, error) {
	if !operation.Valid() || operation.IsSiteBound() {
		return Review{}, ErrDenied
	}
	return c.review(ctx, operation.GatewayPath(true), operation.Component, operation.Action, subject, "")
}

func (c *client) ComponentSubmit(ctx context.Context, operation ComponentOperation, input Submission) (Result, error) {
	if !operation.Valid() || operation.IsSiteBound() {
		return Result{}, ErrDenied
	}
	return c.submit(ctx, operation.GatewayPath(false), operation.Component, operation.Action, input)
}

func (c *client) ComponentSiteReview(ctx context.Context, operation ComponentOperation, site, subject string) (Review, error) {
	input := ReviewRequest{Subject: subject, Site: site}
	if !operation.IsSiteBound() || !input.ValidFor(operation) {
		return Review{}, ErrDenied
	}
	result, err := c.review(ctx, operation.GatewayPath(true), operation.Component, operation.Action, subject, site)
	if err != nil {
		return Review{}, err
	}
	if len(result.Sites) != 1 || result.Sites[0] != site {
		return Review{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) ComponentSiteSubmit(ctx context.Context, operation ComponentOperation, site string, input Submission) (Result, error) {
	if !operation.IsSiteBound() || input.Site != site || !input.ValidFor(operation) {
		return Result{}, ErrDenied
	}
	result, err := c.submit(ctx, operation.GatewayPath(false), operation.Component, operation.Action, input)
	if err != nil {
		return Result{}, err
	}
	if result.Site != site {
		return Result{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) PackageStatus(ctx context.Context, operation ComponentOperation, input PackageStatusRequest) (Result, error) {
	if !operation.IsPackage() || !input.Valid() {
		return Result{}, ErrDenied
	}
	var result Result
	if err := c.call(ctx, operation.PackageStatusPath(), input, &result); err != nil {
		return Result{}, err
	}
	if !input.Matches(result, operation) {
		return Result{}, ErrUnavailable
	}
	return result, nil
}
