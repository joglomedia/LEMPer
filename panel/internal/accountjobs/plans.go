package accountjobs

import (
	"context"
	"regexp"
)

const PlansPath = "/v1/plans"

const maxPlanLimit = 999999999999

var planRevision = regexp.MustCompile(`^[a-f0-9]{64}$`)

type QuotaLimits struct {
	DiskSoft  uint64 `json:"disk_soft"`
	DiskHard  uint64 `json:"disk_hard"`
	InodeSoft uint64 `json:"inode_soft"`
	InodeHard uint64 `json:"inode_hard"`
	MaxSites  uint64 `json:"max_sites,omitzero"`
	MaxApps   uint64 `json:"max_apps,omitzero"`
}

func (q QuotaLimits) valid() bool {
	return q.DiskHard > 0 && q.DiskHard <= maxPlanLimit && q.DiskSoft <= q.DiskHard &&
		q.InodeHard > 0 && q.InodeHard <= maxPlanLimit && q.InodeSoft <= q.InodeHard &&
		q.MaxSites <= 999999 && q.MaxApps <= 999999
}

type PlanRequest struct {
	Actor     string      `json:"actor"`
	Action    string      `json:"action"`
	Name      string      `json:"name"`
	Subject   string      `json:"subject"`
	Revision  string      `json:"revision"`
	RequestID string      `json:"request_id"`
	Limits    QuotaLimits `json:"limits"`
}

func (p PlanRequest) Valid() bool {
	if !subjectID.MatchString(p.Actor) {
		return false
	}
	empty := p.Limits == (QuotaLimits{})
	switch p.Action {
	case "catalog":
		return p.Name == "" && p.Subject == "" && p.Revision == "" && p.RequestID == "" && empty
	case "save":
		return planName.MatchString(p.Name) && p.Subject == "" && p.RequestID == "" &&
			(p.Revision == "" || planRevision.MatchString(p.Revision)) && p.Limits.valid()
	case "retire", "delete":
		return planName.MatchString(p.Name) && p.Subject == "" && p.RequestID == "" &&
			planRevision.MatchString(p.Revision) && empty
	case "review":
		return planName.MatchString(p.Name) && subjectID.MatchString(p.Subject) &&
			p.Revision == "" && p.RequestID == "" && empty
	case "assign":
		return planName.MatchString(p.Name) && subjectID.MatchString(p.Subject) &&
			planRevision.MatchString(p.Revision) && requestID.MatchString(p.RequestID) && empty
	}
	return false
}

type ManagedPlan struct {
	Name       string      `json:"name"`
	Revision   string      `json:"revision"`
	Limits     QuotaLimits `json:"limits"`
	Retired    bool        `json:"retired"`
	Referenced bool        `json:"referenced"`
}

func (p ManagedPlan) valid() bool {
	return planName.MatchString(p.Name) && planRevision.MatchString(p.Revision) && p.Limits.valid()
}

type PlanReview struct {
	Subject         string      `json:"subject"`
	Current         string      `json:"current"`
	Revision        string      `json:"revision"`
	Destination     ManagedPlan `json:"destination"`
	DiskUsed        uint64      `json:"disk_used"`
	InodesUsed      uint64      `json:"inodes_used"`
	SitesRegistered uint64      `json:"sites_registered"`
	SitesReserved   uint64      `json:"sites_reserved"`
	AppsRegistered  uint64      `json:"apps_registered"`
	AppsReserved    uint64      `json:"apps_reserved"`
}

func (r PlanReview) Fits() bool {
	maxSites := r.Destination.Limits.MaxSites
	maxApps := r.Destination.Limits.MaxApps
	return r.DiskUsed <= r.Destination.Limits.DiskHard && r.InodesUsed <= r.Destination.Limits.InodeHard &&
		(maxSites == 0 || (r.SitesRegistered <= maxSites && r.SitesReserved <= maxSites-r.SitesRegistered)) &&
		(maxApps == 0 || (r.AppsRegistered <= maxApps && r.AppsReserved <= maxApps-r.AppsRegistered))
}

type PlanResponse struct {
	Plans  []ManagedPlan `json:"plans,omitzero"`
	Review *PlanReview   `json:"review,omitempty"`
	Result *Result       `json:"result,omitempty"`
	Saved  string        `json:"saved,omitempty"`
}

func (r PlanResponse) ValidFor(p PlanRequest) bool {
	switch p.Action {
	case "catalog":
		if r.Plans == nil || len(r.Plans) > 512 || r.Review != nil || r.Result != nil || r.Saved != "" {
			return false
		}
		seen := make(map[string]bool, len(r.Plans))
		for _, plan := range r.Plans {
			if !plan.valid() || seen[plan.Name] {
				return false
			}
			seen[plan.Name] = true
		}
		return true
	case "review":
		return r.Plans == nil && r.Saved == "" && r.Result == nil && r.Review != nil &&
			r.Review.Subject == p.Subject && planName.MatchString(r.Review.Current) &&
			planRevision.MatchString(r.Review.Revision) && r.Review.Destination.Name == p.Name &&
			r.Review.Destination.valid() && !r.Review.Destination.Retired
	case "assign":
		return r.Plans == nil && r.Saved == "" && r.Review == nil && r.Result != nil &&
			r.Result.ValidFor(Submission{Operation: "plan", Subject: p.Subject})
	default:
		return r.Plans == nil && r.Review == nil && r.Result == nil && r.Saved == p.Name
	}
}

type PlansBackend interface {
	Plan(context.Context, PlanRequest) (PlanResponse, error)
}

func (c *client) Plan(ctx context.Context, input PlanRequest) (PlanResponse, error) {
	if !input.Valid() {
		return PlanResponse{}, ErrConflict
	}
	var result PlanResponse
	if err := c.call(ctx, PlansPath, input, &result); err != nil {
		return result, err
	}
	if !result.ValidFor(input) {
		return PlanResponse{}, ErrUnavailable
	}
	return result, nil
}
