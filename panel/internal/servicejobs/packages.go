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
var transactionPackage = regexp.MustCompile(`^[a-z0-9][a-z0-9.+-]{1,79}$`)
var bunVersion = regexp.MustCompile(`^(0|[1-9][0-9]{0,5})[.](0|[1-9][0-9]{0,5})[.](0|[1-9][0-9]{0,5})$`)

type PackagePlan struct {
	Distro     string          `json:"distro"`
	Release    string          `json:"release"`
	Arch       string          `json:"arch"`
	Installed  string          `json:"installed"`
	Candidate  string          `json:"candidate"`
	Reason     string          `json:"reason"`
	PHPImagick string          `json:"php_imagick,omitempty"`
	Changes    []PackageChange `json:"changes,omitempty"`
	Archive    string          `json:"archive,omitempty"`
	Checksum   string          `json:"checksum,omitempty"`
}

type PackageChange struct {
	Name      string `json:"name"`
	Action    Action `json:"action"`
	Installed string `json:"installed"`
	Candidate string `json:"candidate"`
	Arch      string `json:"arch"`
}

func (o ComponentOperation) IsPackage() bool {
	switch o.Component {
	case "crowdsec", "restic", "quota", "imagemagick", "bun", "modsec":
		return o.Action == "install" || o.Action == "update" || o.Action == "remove" ||
			(o.Component == "modsec" && o.Action == "update-crs")
	case "fail2ban", "monit":
		return o.Action == "install" || o.Action == "update"
	}
	return false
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
			p.Candidate == "" && p.PHPImagick == "" && len(p.Changes) == 0 && p.Archive == "" &&
			p.Checksum == "" && r.Validation == "unchecked" && r.Revision == ""
	}
	if (p.Distro != "debian" && p.Distro != "ubuntu") || !distributionRelease.MatchString(p.Release) ||
		(p.Arch != "amd64" && p.Arch != "arm64") ||
		(p.Installed != "" && !packageVersion.MatchString(p.Installed)) ||
		(p.Candidate != "" && !packageVersion.MatchString(p.Candidate)) ||
		(r.Action == "remove" && p.Candidate != "") {
		return false
	}
	switch r.Service {
	case "imagemagick":
		if !p.validImageMagickChanges(r.Action) {
			return false
		}
	case "modsec":
		if p.PHPImagick != "" ||
			(r.Action == "install" && !p.validModSecurityInstall()) ||
			(r.Action == "update" && !p.validModSecurityUpdate()) ||
			(r.Action == "update-crs" && !p.validModSecurityCRSUpdate()) ||
			(r.Action == "remove" && !p.validModSecurityRemoval()) {
			return false
		}
	default:
		if p.PHPImagick != "" || p.Changes != nil {
			return false
		}
	}
	if r.Service == "bun" {
		if !p.validBunRelease() || (r.Action == "update" && p.Reason == "ready" && p.Candidate == p.Installed) {
			return false
		}
	} else if p.Archive != "" || p.Checksum != "" {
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
	case "nginx-required":
		if r.Service != "modsec" {
			return false
		}
	default:
		return false
	}
	return r.Validation == "unchecked" && r.Revision == ""
}

func (p PackagePlan) validBunRelease() bool {
	if p.Installed != "" && !bunVersion.MatchString(p.Installed) {
		return false
	}
	if p.Candidate == "" {
		return p.Archive == "" && p.Checksum == ""
	}
	archive := "bun-linux-x64.zip"
	if p.Arch == "arm64" {
		archive = "bun-linux-aarch64.zip"
	}
	return bunVersion.MatchString(p.Candidate) && p.Archive == archive && token.MatchString(p.Checksum)
}

func (p PackagePlan) validImageMagickChanges(action Action) bool {
	return (p.PHPImagick == "present" || p.PHPImagick == "absent" || (p.PHPImagick == "unknown" && p.Reason != "ready")) &&
		p.validAPTChanges(action)
}

func (p PackagePlan) validModSecurityInstall() bool {
	if !p.validAPTChanges("install") {
		return false
	}
	var connector, rules bool
	for _, change := range p.Changes {
		if change.Action != "install" {
			return false
		}
		switch change.Name {
		case "libnginx-mod-http-modsecurity":
			connector = change.Candidate == p.Candidate && change.Arch == p.Arch
		case "modsecurity-crs":
			rules = change.Arch == "all"
		case "libnginx-mod-http-ndk":
		default:
			if change.Name == "nginx" || strings.HasPrefix(change.Name, "nginx-") ||
				strings.HasPrefix(change.Name, "nginx.") || strings.HasPrefix(change.Name, "libnginx") {
				return false
			}
		}
	}
	return p.Reason != "ready" || (connector && rules)
}

func (p PackagePlan) validModSecurityUpdate() bool {
	if !p.validAPTChanges("update") {
		return false
	}
	connector := false
	for _, change := range p.Changes {
		if change.Action != "update" {
			return false
		}
		switch change.Name {
		case "modsecurity-crs":
			if change.Arch != "all" {
				return false
			}
		case "libnginx-mod-http-modsecurity":
			if change.Arch != p.Arch || change.Installed != p.Installed || change.Candidate != p.Candidate {
				return false
			}
			connector = true
		case "libmodsecurity-dev", "libmodsecurity3", "libmodsecurity3t64":
			if change.Arch != p.Arch {
				return false
			}
		default:
			return false
		}
	}
	return p.Reason != "ready" || connector || p.Candidate == p.Installed
}

func (p PackagePlan) validModSecurityCRSUpdate() bool {
	if p.Reason != "ready" {
		return len(p.Changes) == 0 && (p.Reason != "current" || (p.Installed != "" && p.Installed == p.Candidate))
	}
	return p.validAPTChanges("update") && len(p.Changes) == 1 && p.Changes[0] == (PackageChange{
		Name: "modsecurity-crs", Action: "update", Installed: p.Installed, Candidate: p.Candidate, Arch: "all",
	})
}

func (p PackagePlan) ModSecurityRestartsNginx() bool {
	for _, change := range p.Changes {
		if change.Action == "update" && change.Name != "modsecurity-crs" {
			return true
		}
	}
	return false
}

func (p PackagePlan) validModSecurityRemoval() bool {
	if !p.validAPTChanges("remove") {
		return false
	}
	if p.Reason != "ready" {
		return len(p.Changes) == 0
	}
	return len(p.Changes) == 1 && p.Changes[0] == (PackageChange{
		Name: "libnginx-mod-http-modsecurity", Action: "remove", Installed: p.Installed, Arch: p.Arch,
	})
}

func (p PackagePlan) validAPTChanges(action Action) bool {
	if len(p.Changes) > 64 || (p.Reason == "ready" && len(p.Changes) == 0) {
		return false
	}
	seen := make(map[string]bool, len(p.Changes))
	for _, change := range p.Changes {
		if !transactionPackage.MatchString(change.Name) || seen[change.Name] ||
			(change.Arch != p.Arch && change.Arch != "all" &&
				!(p.Reason == "blocked" && change.Action == "remove" && change.Arch == "")) ||
			(p.Reason == "ready" && (action == "remove") != (change.Action == "remove")) {
			return false
		}
		seen[change.Name] = true
		old, next := packageVersion.MatchString(change.Installed), packageVersion.MatchString(change.Candidate)
		switch change.Action {
		case "install":
			if change.Installed != "" || !next {
				return false
			}
		case "update":
			if !old || !next || change.Installed == change.Candidate {
				return false
			}
		case "remove":
			if !old || change.Candidate != "" {
				return false
			}
		default:
			return false
		}
	}
	return true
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
