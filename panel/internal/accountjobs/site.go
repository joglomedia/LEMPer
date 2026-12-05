package accountjobs

import (
	"context"
	"strings"
	"unicode"
)

const SitePath = "/v1/site"
const LifecyclePath = "/v1/lifecycle"
const RetentionPath = "/v1/retention"

type SiteRequest struct {
	Actor     string `json:"actor"`
	Operation string `json:"operation"`
	Subject   string `json:"subject"`
	Revision  string `json:"revision"`
	RequestID string `json:"request_id"`
}

func (r SiteRequest) Valid() bool {
	return r.ValidForPath(SitePath)
}

func (r SiteRequest) ValidLifecycle() bool {
	return r.ValidForPath(LifecyclePath)
}

func (r SiteRequest) ValidForPath(path string) bool {
	if !subjectID.MatchString(r.Actor) || !subjectID.MatchString(r.Subject) {
		return false
	}
	read := r.Revision == "" && r.RequestID == ""
	write := planRevision.MatchString(r.Revision) && requestID.MatchString(r.RequestID)
	switch r.Operation {
	case "read":
		return path == SitePath && read
	case "review":
		return path == LifecyclePath && read
	case "retention_review":
		return path == RetentionPath && read
	case "pause", "resume":
		return path == SitePath && write
	case "suspend", "reinstate":
		return path == LifecyclePath && write
	case "terminate", "recover":
		return path == RetentionPath && write
	}
	return false
}

type SiteStatus struct {
	Subject   string            `json:"subject"`
	Domain    string            `json:"domain"`
	State     string            `json:"state"`
	Revision  string            `json:"revision"`
	Impact    string            `json:"impact,omitempty"`
	Retry     *SiteRequest      `json:"retry,omitempty"`
	Retention *RetentionSummary `json:"retention,omitempty"`
}

type RetainedResource struct {
	ID   string `json:"id"`
	Kind string `json:"kind"`
	Name string `json:"name"`
}

type RetainedTLSApproval struct {
	Actor string `json:"actor"`
	Site  string `json:"site"`
}

type RetentionSummary struct {
	Until        int64                 `json:"until"`
	Site         string                `json:"site"`
	Resources    []RetainedResource    `json:"resources"`
	TLSApprovals []RetainedTLSApproval `json:"tls_approvals"`
}

func (s RetentionSummary) valid() bool {
	if (s.Site != "paused" && s.Site != "disabled") || s.Until < 0 || s.Until > 7258118400 ||
		len(s.Resources) == 0 || len(s.Resources) > 128 || len(s.TLSApprovals) > 256 {
		return false
	}
	seen := make(map[string]bool, len(s.Resources))
	for _, r := range s.Resources {
		if seen[r.ID] || !subjectID.MatchString(r.ID) || r.Kind == "" || len(r.Kind) > 64 ||
			r.Name == "" || len(r.Name) > 1024 || strings.ContainsFunc(r.Kind+r.Name, unicode.IsControl) {
			return false
		}
		seen[r.ID] = true
	}
	approvals := make(map[RetainedTLSApproval]bool, len(s.TLSApprovals))
	for _, approval := range s.TLSApprovals {
		if approvals[approval] || !subjectID.MatchString(approval.Actor) || !subjectID.MatchString(approval.Site) {
			return false
		}
		approvals[approval] = true
	}
	return true
}

func (s SiteStatus) ValidFor(r SiteRequest) bool {
	path := SitePath
	if r.ValidLifecycle() {
		path = LifecyclePath
	} else if r.ValidForPath(RetentionPath) {
		path = RetentionPath
	}
	if !r.ValidForPath(path) || s.Subject != r.Subject || !validDomain(s.Domain) || !planRevision.MatchString(s.Revision) {
		return false
	}
	if path == RetentionPath {
		if s.Retention == nil || !s.Retention.valid() || s.Impact != "" ||
			((s.State == "retained" || r.RequestID != "") && s.Retention.Until == 0) {
			return false
		}
	} else if s.Retention != nil {
		return false
	} else if path == LifecyclePath {
		if s.Impact != "retain" && s.Impact != "pause" && s.Impact != "restore" {
			return false
		}
	} else if s.Impact != "" {
		return false
	}
	switch s.State {
	case "pending":
		if s.Retry == nil {
			return r.RequestID == ""
		}
		return s.Retry.ValidForPath(path) && s.Retry.RequestID != "" && s.Retry.Subject == s.Subject &&
			s.Retry.Actor == r.Actor && (r.RequestID == "" || *s.Retry == r)
	case "live":
		return s.Retry == nil && (r.Operation == "read" || r.Operation == "resume")
	case "paused":
		return s.Retry == nil && (r.Operation == "read" || r.Operation == "pause")
	case "active":
		return s.Retry == nil && (r.Operation == "review" || r.Operation == "reinstate")
	case "suspended":
		return s.Retry == nil && (r.Operation == "review" || r.Operation == "suspend" ||
			r.Operation == "retention_review" || r.Operation == "recover")
	case "retained":
		return s.Retry == nil && (r.Operation == "retention_review" || r.Operation == "terminate")
	}
	return false
}

type SiteBackend interface {
	Site(context.Context, SiteRequest) (SiteStatus, error)
}

type LifecycleBackend interface {
	Lifecycle(context.Context, SiteRequest) (SiteStatus, error)
}

type RetentionBackend interface {
	Retention(context.Context, SiteRequest) (SiteStatus, error)
}

func (c *client) Site(ctx context.Context, input SiteRequest) (SiteStatus, error) {
	return c.siteChange(ctx, input, SitePath)
}

func (c *client) Lifecycle(ctx context.Context, input SiteRequest) (SiteStatus, error) {
	return c.siteChange(ctx, input, LifecyclePath)
}

func (c *client) Retention(ctx context.Context, input SiteRequest) (SiteStatus, error) {
	return c.siteChange(ctx, input, RetentionPath)
}

func (c *client) siteChange(ctx context.Context, input SiteRequest, path string) (SiteStatus, error) {
	if !input.ValidForPath(path) {
		return SiteStatus{}, ErrConflict
	}
	var result SiteStatus
	if err := c.call(ctx, path, input, &result); err != nil {
		return SiteStatus{}, err
	}
	if !result.ValidFor(input) {
		return SiteStatus{}, ErrUnavailable
	}
	return result, nil
}
