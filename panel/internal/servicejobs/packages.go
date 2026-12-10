package servicejobs

import (
	"context"
	"errors"
	"regexp"
	"strings"
	"time"
)

var ErrNoPackageJob = errors.New("no package job has been submitted")

var distributionRelease = regexp.MustCompile(`^[0-9]{1,4}([.][0-9]{1,4})?$`)

type PackagePlan struct {
	Distro    string `json:"distro"`
	Release   string `json:"release"`
	Arch      string `json:"arch"`
	Installed string `json:"installed"`
	Candidate string `json:"candidate"`
	Reason    string `json:"reason"`
}

func (o ComponentOperation) IsPackage() bool {
	return (o.Component == "restic" || o.Component == "quota") && (o.Action == "install" || o.Action == "update" || o.Action == "remove")
}

func (o ComponentOperation) PackageStatusPath() string {
	return o.GatewayPath(false) + "/status"
}

func PackageStatusOperation(path string) ComponentOperation {
	base, ok := strings.CutSuffix(path, "/status")
	if o := ComponentGatewayOperation(base, false); ok && o.IsPackage() {
		return o
	}
	return ComponentOperation{}
}

func PackageReceiptOperation(path string) (ComponentOperation, string) {
	base, id, ok := strings.Cut(path, "/jobs/")
	if !ok {
		base, ok = strings.CutSuffix(path, "/jobs")
	} else if !token.MatchString(id) {
		return ComponentOperation{}, ""
	}
	if o := ComponentServiceOperation(base); ok && o.IsPackage() {
		return o, id
	}
	return ComponentOperation{}, ""
}

type PackageStatusRequest struct {
	Subject   string `json:"subject"`
	RequestID string `json:"request_id"`
}

func (r PackageStatusRequest) Valid() bool {
	return identifier.MatchString(r.Subject) && (r.RequestID == "" || token.MatchString(r.RequestID))
}

func (r PackageStatusRequest) Matches(result Result, operation ComponentOperation) bool {
	return r.Valid() && operation.IsPackage() && result.Valid() && result.Service == operation.Component &&
		result.Action == operation.Action && (r.RequestID == "" || result.RequestID == r.RequestID)
}

type PackageStatusBackend interface {
	PackageStatus(context.Context, ComponentOperation, PackageStatusRequest) (Result, error)
}

func (r Review) validPackageReview() bool {
	p := r.Package
	if p == nil || len(r.Sites) != 0 || r.Health != "unknown" || r.Ownership != "" || r.Boot != "" ||
		r.Source != "" || r.Version != "" {
		return false
	}
	if _, err := time.Parse(time.RFC3339, r.ObservedAt); err != nil {
		return false
	}
	if p.Reason == "unsupported" {
		return p.Distro == "" && p.Release == "" && p.Arch == "" && p.Installed == "" &&
			p.Candidate == "" && r.Validation == "unchecked" && r.Revision == ""
	}
	if (p.Distro != "debian" && p.Distro != "ubuntu") || !distributionRelease.MatchString(p.Release) ||
		(p.Arch != "amd64" && p.Arch != "arm64") ||
		(p.Installed != "" && !packageVersion.MatchString(p.Installed)) ||
		(p.Candidate != "" && !packageVersion.MatchString(p.Candidate)) ||
		(r.Action == "remove" && p.Candidate != "") {
		return false
	}
	switch p.Reason {
	case "ready":
		if (p.Installed == "") != (r.Action == "install") || (r.Action != "remove" && p.Candidate == "") {
			return false
		}
		if !r.Pending {
			return r.Validation == "valid" && token.MatchString(r.Revision)
		}
	case "absent", "installed", "unmanaged", "in-use", "no-candidate", "current", "blocked":
	default:
		return false
	}
	return r.Validation == "unchecked" && r.Revision == ""
}

func (r Result) validPackageResult() bool {
	if r.Boot != "" {
		return false
	}
	switch r.State {
	case "queued", "running", "rejected", "unconfirmed", "interrupted":
		return r.Health == "unknown"
	case "succeeded":
		return (r.Action == "remove" && r.Health == "absent") || (r.Action != "remove" && r.Health == "active")
	}
	return false
}
