package accountjobs

import "context"

const SitePath = "/v1/site"
const LifecyclePath = "/v1/lifecycle"

type SiteRequest struct {
	Actor     string `json:"actor"`
	Operation string `json:"operation"`
	Subject   string `json:"subject"`
	Revision  string `json:"revision"`
	RequestID string `json:"request_id"`
}

func (r SiteRequest) Valid() bool {
	return r.valid(false)
}

func (r SiteRequest) ValidLifecycle() bool {
	return r.valid(true)
}

func (r SiteRequest) valid(lifecycle bool) bool {
	if !subjectID.MatchString(r.Actor) || !subjectID.MatchString(r.Subject) {
		return false
	}
	switch r.Operation {
	case "read":
		return !lifecycle && r.Revision == "" && r.RequestID == ""
	case "review":
		return lifecycle && r.Revision == "" && r.RequestID == ""
	case "pause", "resume":
		return !lifecycle && planRevision.MatchString(r.Revision) && requestID.MatchString(r.RequestID)
	case "suspend", "reinstate":
		return lifecycle && planRevision.MatchString(r.Revision) && requestID.MatchString(r.RequestID)
	}
	return false
}

type SiteStatus struct {
	Subject  string       `json:"subject"`
	Domain   string       `json:"domain"`
	State    string       `json:"state"`
	Revision string       `json:"revision"`
	Impact   string       `json:"impact,omitempty"`
	Retry    *SiteRequest `json:"retry,omitempty"`
}

func (s SiteStatus) ValidFor(r SiteRequest) bool {
	lifecycle := r.ValidLifecycle()
	if (!lifecycle && !r.Valid()) || s.Subject != r.Subject || !validDomain(s.Domain) || !planRevision.MatchString(s.Revision) {
		return false
	}
	if lifecycle {
		if s.Impact != "retain" && s.Impact != "pause" && s.Impact != "restore" {
			return false
		}
	} else if s.Impact != "" {
		return false
	}
	switch s.State {
	case "pending":
		if s.Retry == nil {
			return r.Operation == "read" || r.Operation == "review"
		}
		return s.Retry.valid(lifecycle) && s.Retry.RequestID != "" && s.Retry.Subject == s.Subject &&
			s.Retry.Actor == r.Actor && (r.RequestID == "" || *s.Retry == r)
	case "live":
		return s.Retry == nil && (r.Operation == "read" || r.Operation == "resume")
	case "paused":
		return s.Retry == nil && (r.Operation == "read" || r.Operation == "pause")
	case "active":
		return s.Retry == nil && (r.Operation == "review" || r.Operation == "reinstate")
	case "suspended":
		return s.Retry == nil && (r.Operation == "review" || r.Operation == "suspend")
	}
	return false
}

type SiteBackend interface {
	Site(context.Context, SiteRequest) (SiteStatus, error)
}

type LifecycleBackend interface {
	Lifecycle(context.Context, SiteRequest) (SiteStatus, error)
}

func (c *client) Site(ctx context.Context, input SiteRequest) (SiteStatus, error) {
	return c.siteChange(ctx, input, SitePath)
}

func (c *client) Lifecycle(ctx context.Context, input SiteRequest) (SiteStatus, error) {
	return c.siteChange(ctx, input, LifecyclePath)
}

func (c *client) siteChange(ctx context.Context, input SiteRequest, path string) (SiteStatus, error) {
	if !input.valid(path == LifecyclePath) {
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
