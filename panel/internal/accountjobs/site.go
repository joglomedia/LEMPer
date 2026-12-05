package accountjobs

import "context"

const SitePath = "/v1/site"

type SiteRequest struct {
	Actor     string `json:"actor"`
	Operation string `json:"operation"`
	Subject   string `json:"subject"`
	Revision  string `json:"revision"`
	RequestID string `json:"request_id"`
}

func (r SiteRequest) Valid() bool {
	if !subjectID.MatchString(r.Actor) || !subjectID.MatchString(r.Subject) {
		return false
	}
	switch r.Operation {
	case "read":
		return r.Revision == "" && r.RequestID == ""
	case "pause", "resume":
		return planRevision.MatchString(r.Revision) && requestID.MatchString(r.RequestID)
	}
	return false
}

type SiteStatus struct {
	Subject  string       `json:"subject"`
	Domain   string       `json:"domain"`
	State    string       `json:"state"`
	Revision string       `json:"revision"`
	Retry    *SiteRequest `json:"retry,omitempty"`
}

func (s SiteStatus) ValidFor(r SiteRequest) bool {
	if s.Subject != r.Subject || !validDomain(s.Domain) || !planRevision.MatchString(s.Revision) {
		return false
	}
	switch s.State {
	case "pending":
		if s.Retry == nil {
			return r.Operation == "read"
		}
		return s.Retry.Valid() && s.Retry.Operation != "read" && s.Retry.Subject == s.Subject &&
			s.Retry.Actor == r.Actor && (r.Operation == "read" || *s.Retry == r)
	case "live":
		return s.Retry == nil && (r.Operation == "read" || r.Operation == "resume")
	case "paused":
		return s.Retry == nil && (r.Operation == "read" || r.Operation == "pause")
	}
	return false
}

type SiteBackend interface {
	Site(context.Context, SiteRequest) (SiteStatus, error)
}

func (c *client) Site(ctx context.Context, input SiteRequest) (SiteStatus, error) {
	if !input.Valid() {
		return SiteStatus{}, ErrConflict
	}
	var result SiteStatus
	if err := c.call(ctx, SitePath, input, &result); err != nil {
		return SiteStatus{}, err
	}
	if !result.ValidFor(input) {
		return SiteStatus{}, ErrUnavailable
	}
	return result, nil
}
