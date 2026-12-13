// Package servicejobs defines reviewed administrator controls for local services.
package servicejobs

import (
	"context"
	"encoding/json/v2"
	"errors"
	"net"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode"
)

var postgresClusterComponent = regexp.MustCompile(`^postgres-([1-9][0-9]{0,2})-([a-z0-9][a-z0-9_]{0,31})$`)
var postgresWorkload = regexp.MustCompile(`^(unit:[A-Za-z0-9_][A-Za-z0-9_.@:-]{0,119}[.](service|timer|socket|target|mount|path)|external:[a-z0-9][a-z0-9._-]{0,63})$`)

const (
	GatewaySocket      = "/run/lemper-panel-services/admin.sock"
	ReviewPath         = "/v1/nginx/review"
	ReloadPath         = "/v1/nginx/reload"
	PHPReviewPath      = "/v1/php83/review"
	PHPStartPath       = "/v1/php83/start"
	FirewallReviewPath = "/v1/firewall/ssh/review"
	MaxRequest         = 2048
	MaxResponse        = 128 << 10
	MaxSites           = 256
)

var (
	ErrDenied      = errors.New("service operation denied")
	ErrConflict    = errors.New("service review or request has changed")
	ErrBusy        = errors.New("another operation is running")
	ErrUnavailable = errors.New("service controls unavailable")

	identifier     = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
	token          = regexp.MustCompile(`^[0-9a-f]{64}$`)
	domain         = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$`)
	packageVersion = regexp.MustCompile(`^[a-zA-Z0-9.+:~_-]{1,96}$`)
	packageSource  = regexp.MustCompile(`^[a-z0-9.+-]{1,48}$`)
)

type ReviewRequest struct {
	Subject string `json:"subject"`
	Site    string `json:"site,omitempty"`
}

type Action string

type PHPAction = Action

const (
	PHPStart   PHPAction = "start"
	PHPRestart PHPAction = "restart"
	PHPEnable  PHPAction = "enable"
	PHPDisable PHPAction = "disable"
)

func (a PHPAction) Valid() bool {
	return a == PHPStart || a == PHPRestart || a == PHPEnable || a == PHPDisable
}

// Start predates the action field and retains its original JSON shape and routes.
func (a PHPAction) WireAction() PHPAction {
	if a == PHPStart {
		return ""
	}
	return a
}

// PHPService limits requests to the LEMPer-supported PHP-FPM branches.
type PHPService string

func PHPServices() []PHPService { return []PHPService{"php82", "php83", "php84", "php85"} }

func (s PHPService) Valid() bool {
	return s == "php82" || s == "php83" || s == "php84" || s == "php85"
}

func (s PHPService) Branch() string {
	if !s.Valid() {
		return ""
	}
	return "8." + string(s[4:])
}

func (s PHPService) Grant(a PHPAction) string { return "service." + string(s) + "." + string(a) }

func (s PHPService) GatewayPath(a PHPAction, review bool) string {
	if !s.Valid() || !a.Valid() {
		return ""
	}
	prefix := "/v1/" + string(s) + "/"
	if review {
		if a == PHPStart && s == "php83" {
			return PHPReviewPath
		}
		return prefix + string(a) + "/review"
	}
	return prefix + string(a)
}

func PHPGatewayAction(path string, review bool) (PHPService, PHPAction) {
	for _, service := range PHPServices() {
		for _, action := range [...]PHPAction{PHPStart, PHPRestart, PHPEnable, PHPDisable} {
			if path == service.GatewayPath(action, review) {
				return service, action
			}
		}
	}
	return "", ""
}

func (s PHPService) AdapterVerb(a PHPAction, review bool) string {
	if !s.Valid() || !a.Valid() {
		return ""
	}
	prefix := string(s) + "-"
	if s == "php83" {
		prefix = "php-"
		if review && a == PHPStart {
			return "php-review"
		}
	}
	if review {
		prefix += "review-"
	}
	return prefix + string(a)
}

// ComponentOperation identifies a reviewed operation registered by the panel.
type ComponentOperation struct {
	Component string
	Action    Action
}

func ComponentOperations() []ComponentOperation {
	return []ComponentOperation{
		{"dns", "reload"}, {"dns", "start"}, {"dns", "restart"}, {"dns", "stop"}, {"dns", "enable"}, {"dns", "disable"},
		{"redis", "start"}, {"redis", "restart"}, {"valkey", "start"}, {"valkey", "restart"},
		{"memcached-memcache", "start"}, {"memcached-memcache", "restart"},
		{"memcached-www-data", "start"}, {"memcached-www-data", "restart"},
		{"mariadb", "start"}, {"mariadb", "restart"},
		{"postgres", "start"}, {"postgres", "restart"},
		{"mongodb", "start"}, {"mongodb", "restart"},
		{"pureftpd", "start"}, {"pureftpd", "restart"}, {"vsftpd", "start"}, {"vsftpd", "restart"},
		{"postfix", "start"}, {"postfix", "restart"}, {"dovecot", "start"}, {"dovecot", "restart"},
		{"opendkim", "start"}, {"opendkim", "restart"},
		{"lemper-mail-author", "start"}, {"lemper-mail-author", "restart"},
		{"fail2ban", "start"}, {"fail2ban", "reload"},
		{"crowdsec", "start"}, {"crowdsec", "restart"}, {"monit", "start"}, {"monit", "restart"},
		{"restic", "install"}, {"restic", "update"}, {"restic", "remove"},
		{"quota", "install"}, {"quota", "update"}, {"quota", "remove"},
		{"imagemagick", "install"}, {"imagemagick", "update"}, {"imagemagick", "remove"},
		{"bun", "install"}, {"bun", "update"}, {"bun", "remove"},
		{"modsec", "detect"}, {"modsec", "enforce"}, {"modsec", "install"}, {"modsec", "update"}, {"modsec", "update-crs"}, {"modsec", "remove"},
		{"modsec", "enroll"}, {"modsec", "unenroll"},
	}
}

func (o ComponentOperation) Valid() bool {
	if postgresClusterComponent.MatchString(o.Component) {
		return o.Action == "start" || o.Action == "restart" || o.Action == "stop" || o.Action == "disable"
	}
	for _, registered := range ComponentOperations() {
		if o == registered {
			return true
		}
	}
	return false
}

func (o ComponentOperation) PostgresCluster() string {
	match := postgresClusterComponent.FindStringSubmatch(o.Component)
	if match == nil {
		return ""
	}
	return match[1] + "/" + match[2]
}

// IsSiteBound reports operations that change one registered virtual host.
func (o ComponentOperation) IsSiteBound() bool {
	return o.Component == "modsec" && (o.Action == "enroll" || o.Action == "unenroll")
}

var siteServicePath = regexp.MustCompile(`^/services/modsec/(enroll|unenroll)/(([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63})$`)

const ComponentSiteChooserPath = "/services/modsec/enrollment"

// ComponentSiteServiceOperation parses the panel route for one managed site.
func ComponentSiteServiceOperation(path string) (ComponentOperation, string) {
	match := siteServicePath.FindStringSubmatch(path)
	if match == nil || len(match[2]) > 253 {
		return ComponentOperation{}, ""
	}
	o := ComponentOperation{"modsec", Action(match[1])}
	if !o.Valid() {
		return ComponentOperation{}, ""
	}
	return o, match[2]
}

func (o ComponentOperation) reviewsWorkloads() bool {
	return (o.Action == "stop" || o.Action == "disable") && o.PostgresCluster() != ""
}

func (o ComponentOperation) MemcachedInstance() string {
	switch o.Component {
	case "memcached-memcache":
		return "memcache"
	case "memcached-www-data":
		return "www-data"
	}
	return ""
}

func (o ComponentOperation) TargetWAFMode() string {
	if o.Component == "modsec" {
		switch o.Action {
		case "detect":
			return "DetectionOnly"
		case "enforce":
			return "On"
		}
	}
	return ""
}

func (o ComponentOperation) Grant() string { return "service." + o.Component + "." + string(o.Action) }

func (o ComponentOperation) GatewayPath(review bool) string {
	path := "/v1/components/" + o.Component + "/" + string(o.Action)
	if review {
		return path + "/review"
	}
	return path
}

func componentOperation(value, separator string) ComponentOperation {
	component, action, ok := strings.Cut(value, separator)
	o := ComponentOperation{Component: component, Action: Action(action)}
	if ok && o.Valid() {
		return o
	}
	return ComponentOperation{}
}

func ComponentGrantOperation(grant string) ComponentOperation {
	value, ok := strings.CutPrefix(grant, "service.")
	if !ok {
		return ComponentOperation{}
	}
	return componentOperation(value, ".")
}

func ComponentServiceOperation(path string) ComponentOperation {
	value, ok := strings.CutPrefix(path, "/services/")
	if !ok {
		return ComponentOperation{}
	}
	return componentOperation(value, "/")
}

func ComponentGatewayOperation(path string, review bool) ComponentOperation {
	value, ok := strings.CutPrefix(path, "/v1/components/")
	if !ok {
		return ComponentOperation{}
	}
	if review {
		value, ok = strings.CutSuffix(value, "/review")
		if !ok {
			return ComponentOperation{}
		}
	}
	return componentOperation(value, "/")
}

func (o ComponentOperation) AdapterVerb(review bool) string {
	prefix := o.Component + "-"
	if review {
		prefix += "review-"
	}
	return prefix + string(o.Action)
}

func (o ComponentOperation) eligible(health, boot string, zones int) bool {
	switch o.Action {
	case "start":
		return health == "stopped"
	case "stop":
		return health == "active" && zones == 0
	case "reload", "restart", "detect", "enforce":
		return health == "active"
	case "enable":
		return boot == "disabled" && (health == "active" || health == "stopped")
	case "disable":
		return zones == 0 && boot == "enabled" && (health == "active" || health == "stopped")
	}
	return false
}

type ComponentBackend interface {
	ComponentReview(context.Context, ComponentOperation, string) (Review, error)
	ComponentSubmit(context.Context, ComponentOperation, Submission) (Result, error)
}

func (r ReviewRequest) Valid() bool { return identifier.MatchString(r.Subject) }

func (r ReviewRequest) ValidFor(o ComponentOperation) bool {
	if !r.Valid() || (r.Site != "" && (len(r.Site) > 253 || !domain.MatchString(r.Site))) {
		return false
	}
	if o.IsSiteBound() {
		return r.Site != ""
	}
	return r.Site == ""
}

type PostgresImpact struct {
	Inventory string   `json:"inventory"`
	Bindings  []string `json:"bindings"`
	Links     string   `json:"links"`
	Clients   string   `json:"clients"`
}

func (p PostgresImpact) valid() bool {
	if !slices.Contains([]string{"absent", "invalid", "incomplete", "complete"}, p.Inventory) ||
		p.Bindings == nil || len(p.Bindings) > 32 ||
		((p.Inventory == "absent" || p.Inventory == "invalid") && len(p.Bindings) != 0) {
		return false
	}
	for i, binding := range p.Bindings {
		if i > 0 && p.Bindings[i-1] >= binding {
			return false
		}
		if name, isSite := strings.CutPrefix(binding, "site:"); isSite {
			if len(name) > 253 || !domain.MatchString(name) {
				return false
			}
		} else if !postgresWorkload.MatchString(binding) {
			return false
		}
	}
	if p.Inventory != "complete" || len(p.Bindings) != 0 {
		return p.Links == "unchecked" && p.Clients == "unchecked"
	}
	switch p.Links {
	case "unchecked", "blocked", "unknown":
		return p.Clients == "unchecked"
	case "clear":
		return p.Clients == "idle" || p.Clients == "busy" || p.Clients == "unknown"
	}
	return false
}

func (p PostgresImpact) ready() bool {
	return p.Inventory == "complete" && len(p.Bindings) == 0 && p.Links == "clear" && p.Clients == "idle"
}

type Review struct {
	Service    string          `json:"service"`
	Generation int32           `json:"generation"`
	Revision   string          `json:"revision"`
	Validation string          `json:"validation"`
	Health     string          `json:"health"`
	Sites      []string        `json:"sites"`
	Version    string          `json:"version,omitempty"`
	Source     string          `json:"source,omitempty"`
	Boot       string          `json:"boot,omitempty"`
	Ownership  string          `json:"ownership,omitempty"`
	Pending    bool            `json:"pending,omitempty"`
	ObservedAt string          `json:"observed_at,omitempty"`
	Action     Action          `json:"action,omitempty"`
	Impact     *PostgresImpact `json:"impact,omitempty"`
	Package    *PackagePlan    `json:"package,omitempty"`
	WAFMode    string          `json:"waf_mode,omitempty"`
	Enrollment string          `json:"enrollment,omitempty"`
}

// An invalid configuration has an explicit empty revision. A missing or null
// revision is a malformed reply even when the adapter reports validation failure.
func (r *Review) UnmarshalJSON(data []byte) error {
	type review Review
	var wire struct {
		review   `json:",inline"`
		Revision *string `json:"revision"`
	}
	if err := json.Unmarshal(data, &wire, json.RejectUnknownMembers(true)); err != nil || wire.Revision == nil {
		return ErrUnavailable
	}
	*r = Review(wire.review)
	r.Revision = *wire.Revision
	return nil
}

func (r Review) Valid() bool {
	if r.Generation < 1 || !validHealth(r.Health) || r.Sites == nil || len(r.Sites) > MaxSites {
		return false
	}
	operation := ComponentOperation{r.Service, r.Action}
	if operation.IsSiteBound() {
		if r.Package != nil || r.Impact != nil || r.Boot != "" || r.WAFMode != "" ||
			len(r.Sites) != 1 || len(r.Sites[0]) > 253 || !domain.MatchString(r.Sites[0]) ||
			(r.Enrollment != "" && r.Enrollment != "enrolled" && r.Enrollment != "absent" && r.Enrollment != "unknown") {
			return false
		}
		if _, err := time.Parse(time.RFC3339, r.ObservedAt); err != nil {
			return false
		}
		switch r.Ownership {
		case "absent":
			if r.Health != "absent" || r.Version != "" || r.Source != "" || r.Enrollment != "" ||
				r.Validation != "unchecked" || r.Revision != "" {
				return false
			}
			return true
		case "verified", "managed", "external":
			if r.Health == "absent" || !packageVersion.MatchString(r.Version) ||
				!packageSource.MatchString(r.Source) || r.Enrollment == "" {
				return false
			}
		default:
			return false
		}
		if r.Pending {
			return r.Validation == "unchecked" && r.Revision == ""
		}
		if r.Validation == "invalid" {
			return r.Revision == ""
		}
		if r.Validation == "unchecked" {
			return r.Revision == ""
		}
		eligible := r.Ownership == "verified" && r.Health == "active" &&
			((r.Action == "enroll" && r.Enrollment == "absent") ||
				(r.Action == "unenroll" && r.Enrollment == "enrolled"))
		return eligible && r.Validation == "valid" && token.MatchString(r.Revision)
	}
	if target := operation.TargetWAFMode(); target != "" {
		if r.Boot != "" || (r.Ownership != "absent" && r.Source != "libnginx-mod-http-modsecurity") {
			return false
		}
		switch r.Ownership {
		case "managed", "verified":
			if (r.WAFMode != "Off" && r.WAFMode != "On" && r.WAFMode != "DetectionOnly") ||
				(r.WAFMode == target && (r.Revision != "" || r.Validation != "unchecked")) {
				return false
			}
		default:
			if r.WAFMode != "" {
				return false
			}
		}
	} else if r.WAFMode != "" {
		return false
	}
	if (r.Impact != nil) != operation.reviewsWorkloads() || (r.Impact != nil && !r.Impact.valid()) {
		return false
	}
	if operation.IsPackage() {
		return r.validPackageReview()
	}
	if r.Package != nil {
		return false
	}
	for i, site := range r.Sites {
		if len(site) > 253 || !domain.MatchString(site) || (i > 0 && r.Sites[i-1] >= site) {
			return false
		}
	}
	if PHPService(r.Service).Valid() {
		if _, err := time.Parse(time.RFC3339, r.ObservedAt); err != nil || !validPHPWireAction(r.Action) || !validBoot(r.Boot) {
			return false
		}
		switch r.Ownership {
		case "absent":
			return r.Version == "" && r.Source == "" && r.Health == "absent" && r.Validation == "unchecked" && r.Revision == ""
		case "managed", "external", "verified":
			if !packageVersion.MatchString(r.Version) || !packageSource.MatchString(r.Source) || r.Health == "absent" {
				return false
			}
		default:
			return false
		}
		stable := r.Health == "active" || r.Health == "stopped"
		eligible := (r.Action == "" && r.Health == "stopped") ||
			(r.Action == PHPRestart && r.Health == "active") ||
			(r.Action == PHPEnable && stable && r.Boot == "disabled") ||
			(r.Action == PHPDisable && stable && r.Boot == "enabled")
		if eligible && r.Ownership == "verified" && !r.Pending {
			if r.Action == PHPDisable {
				return r.Validation == "unchecked" && (r.Revision == "" || (len(r.Sites) == 0 && token.MatchString(r.Revision)))
			}
			return (r.Validation == "valid" && token.MatchString(r.Revision)) ||
				((r.Validation == "invalid" || r.Validation == "unchecked") && r.Revision == "")
		}
		return r.Validation == "unchecked" && r.Revision == ""
	}
	if operation.Valid() {
		if operation.Component != "dns" && len(r.Sites) != 0 {
			return false
		}
		if _, err := time.Parse(time.RFC3339, r.ObservedAt); err != nil {
			return false
		}
		if (r.Boot != "" || operation.Action == "enable" || operation.Action == "disable") && !validBoot(r.Boot) {
			return false
		}
		switch r.Ownership {
		case "absent":
			return r.Health == "absent" && r.Version == "" && r.Source == "" && r.Validation == "unchecked" && r.Revision == ""
		case "verified", "managed", "external":
			if r.Health == "absent" || !packageVersion.MatchString(r.Version) || !packageSource.MatchString(r.Source) {
				return false
			}
		default:
			return false
		}
		if !r.Pending && r.Ownership == "verified" && operation.eligible(r.Health, r.Boot, len(r.Sites)) {
			return (r.Validation == "valid" && token.MatchString(r.Revision) && (r.Impact == nil || r.Impact.ready())) ||
				((r.Validation == "invalid" || r.Validation == "unchecked") && r.Revision == "")
		}
		return r.Validation == "unchecked" && r.Revision == ""
	}
	if r.Service != "nginx" || r.Action != "" || r.Health == "absent" || r.Version != "" || r.Source != "" || r.Boot != "" || r.Ownership != "" || r.Pending || r.ObservedAt != "" {
		return false
	}
	if r.Health != "active" {
		return r.Validation == "unchecked" && r.Revision == ""
	}
	return (r.Validation == "valid" && token.MatchString(r.Revision)) ||
		(r.Validation == "invalid" && r.Revision == "")
}

type Submission struct {
	Subject    string `json:"subject"`
	Generation int32  `json:"generation"`
	Revision   string `json:"revision"`
	RequestID  string `json:"request_id"`
	Site       string `json:"site,omitempty"`
}

func (s Submission) Valid() bool {
	return identifier.MatchString(s.Subject) && s.Generation > 0 && token.MatchString(s.Revision) && token.MatchString(s.RequestID) &&
		(s.Site == "" || (len(s.Site) <= 253 && domain.MatchString(s.Site)))
}

func (s Submission) ValidFor(o ComponentOperation) bool {
	if !s.Valid() {
		return false
	}
	if o.IsSiteBound() {
		return s.Site != ""
	}
	return s.Site == ""
}

type Result struct {
	Service   string    `json:"service"`
	RequestID string    `json:"request_id"`
	State     string    `json:"state"`
	Health    string    `json:"health"`
	Action    PHPAction `json:"action,omitempty"`
	Boot      string    `json:"boot,omitempty"`
	Site      string    `json:"site,omitempty"`
}

func validPHPWireAction(action PHPAction) bool {
	return action == "" || action == PHPRestart || action == PHPEnable || action == PHPDisable
}

func validBoot(boot string) bool {
	switch boot {
	case "enabled", "enabled-runtime", "disabled", "static", "masked", "unknown":
		return true
	}
	return false
}

func validHealth(health string) bool {
	return health == "active" || health == "stopped" || health == "failed" || health == "unknown" || health == "absent"
}

func (r Result) validBootResult() bool {
	wanted := string(r.Action) + "d"
	return (r.State == "unconfirmed" && (r.Boot == "" || validBoot(r.Boot))) ||
		(r.State == wanted && r.Boot == wanted && (r.Health == "active" || r.Health == "stopped"))
}

func (r Result) Valid() bool {
	if !token.MatchString(r.RequestID) || !validHealth(r.Health) {
		return false
	}
	if o := (ComponentOperation{r.Service, r.Action}); o.Valid() {
		if o.IsSiteBound() {
			return r.Boot == "" && len(r.Site) <= 253 && domain.MatchString(r.Site) &&
				(r.State == "unconfirmed" || r.State == "reverted" || (r.State == "reloaded" && r.Health == "active"))
		}
		if r.Site != "" {
			return false
		}
		if o.IsPackage() {
			return r.validPackageResult()
		}
		if o.TargetWAFMode() != "" {
			return r.Boot == "" && r.Health != "absent" &&
				(r.State == "unconfirmed" || r.State == "reverted" || (r.State == "reloaded" && r.Health == "active"))
		}
		state := string(o.Action) + "ed"
		health := "active"
		switch o.Action {
		case "enable", "disable":
			return r.validBootResult()
		case "stop":
			state, health = "stopped", "stopped"
		}
		return r.Boot == "" && (r.State == "unconfirmed" || (r.State == state && r.Health == health))
	}
	switch r.Service {
	case "nginx":
		return r.Action == "" && r.Boot == "" && r.Health != "absent" &&
			(r.State == "unconfirmed" || (r.State == "reloaded" && r.Health == "active"))
	case "php82", "php83", "php84", "php85":
		if !validPHPWireAction(r.Action) {
			return false
		}
		if r.Action == PHPEnable || r.Action == PHPDisable {
			return r.validBootResult()
		}
		wanted := "started"
		if r.Action == PHPRestart {
			wanted = "restarted"
		}
		return r.Boot == "" && (r.State == "unconfirmed" || (r.State == wanted && r.Health == "active"))
	}
	return false
}

func (r Result) ValidFor(s Submission) bool {
	return s.Valid() && r.Valid() && r.RequestID == s.RequestID && r.Site == s.Site
}

type Backend interface {
	Review(context.Context, string) (Review, error)
	Reload(context.Context, Submission) (Result, error)
}

type FirewallBackend interface {
	FirewallReview(context.Context, FirewallReviewRequest) (FirewallReview, error)
}

// FirewallReviewRequest proposes TCP management ports without changing policy.
type FirewallReviewRequest struct {
	Subject string   `json:"subject"`
	Ports   []uint16 `json:"ports"`
}

func (r FirewallReviewRequest) Valid() bool {
	if !identifier.MatchString(r.Subject) || len(r.Ports) < 1 || len(r.Ports) > 20 {
		return false
	}
	seen := make(map[uint16]bool, len(r.Ports))
	for _, port := range r.Ports {
		if port == 0 || seen[port] {
			return false
		}
		seen[port] = true
	}
	return true
}

type FirewallListener struct {
	Address string `json:"address"`
	Port    uint16 `json:"port"`
}

// FirewallReview is read-only evidence for the proposed management path.
type FirewallReview struct {
	Service           string             `json:"service"`
	Action            Action             `json:"action"`
	Generation        int32              `json:"generation"`
	Revision          string             `json:"revision"`
	Validation        string             `json:"validation"`
	ProposedPorts     []uint16           `json:"proposed_ports"`
	CurrentPorts      []uint16           `json:"current_ports"`
	CurrentPortsState string             `json:"current_ports_state"`
	ListenerState     string             `json:"listener_state"`
	Listeners         []FirewallListener `json:"listeners"`
	Warnings          []string           `json:"warnings"`
	ObservedAt        string             `json:"observed_at"`
}

func (r *FirewallReview) UnmarshalJSON(data []byte) error {
	type review FirewallReview
	var wire struct {
		review   `json:",inline"`
		Proposed *[]uint16           `json:"proposed_ports"`
		Current  *[]uint16           `json:"current_ports"`
		Open     *[]FirewallListener `json:"listeners"`
		Warnings *[]string           `json:"warnings"`
	}
	if err := json.Unmarshal(data, &wire, json.RejectUnknownMembers(true)); err != nil ||
		wire.Proposed == nil || wire.Current == nil || wire.Open == nil || wire.Warnings == nil {
		return ErrUnavailable
	}
	*r = FirewallReview(wire.review)
	r.ProposedPorts = *wire.Proposed
	r.CurrentPorts = *wire.Current
	r.Listeners = *wire.Open
	r.Warnings = *wire.Warnings
	return nil
}

func sortedUniquePorts(ports []uint16, maximum int) bool {
	if len(ports) < 1 || len(ports) > maximum {
		return false
	}
	for i, port := range ports {
		if port == 0 || (i > 0 && ports[i-1] >= port) {
			return false
		}
	}
	return true
}

func (r FirewallReview) ValidFor(request FirewallReviewRequest) bool {
	if !request.Valid() || r.Service != "firewall" || r.Action != "ssh-review" || r.Generation < 1 ||
		!token.MatchString(r.Revision) {
		return false
	}
	proposed := slices.Clone(request.Ports)
	slices.Sort(proposed)
	if !slices.Equal(r.ProposedPorts, proposed) {
		return false
	}
	switch r.CurrentPortsState {
	case "available":
		if !sortedUniquePorts(r.CurrentPorts, 20) {
			return false
		}
	case "unavailable":
		if len(r.CurrentPorts) != 0 {
			return false
		}
	default:
		return false
	}
	switch r.ListenerState {
	case "complete":
	case "unavailable":
		if len(r.Listeners) != 0 {
			return false
		}
	default:
		return false
	}
	switch r.Validation {
	case "valid":
		if r.CurrentPortsState != "available" || r.ListenerState != "complete" {
			return false
		}
	case "unchecked":
		if r.CurrentPortsState == "available" && r.ListenerState == "complete" {
			return false
		}
	default:
		return false
	}
	if len(r.Listeners) > 128 {
		return false
	}
	for i, listener := range r.Listeners {
		if listener.Port == 0 || (listener.Address != "*" && net.ParseIP(listener.Address) == nil) {
			return false
		}
		if i > 0 {
			previous := r.Listeners[i-1]
			if previous.Address > listener.Address ||
				(previous.Address == listener.Address && previous.Port >= listener.Port) {
				return false
			}
		}
	}
	if len(r.Warnings) < 1 || len(r.Warnings) > 16 {
		return false
	}
	for _, warning := range r.Warnings {
		if len(warning) == 0 || len(warning) > 240 || strings.IndexFunc(warning, unicode.IsControl) >= 0 {
			return false
		}
	}
	observed, err := time.Parse(time.RFC3339, r.ObservedAt)
	return err == nil && observed.UTC().Format(time.RFC3339) == r.ObservedAt
}

type PHPBackend interface {
	PHPReview(context.Context, PHPService, PHPAction, string) (Review, error)
	PHPSubmit(context.Context, PHPService, PHPAction, Submission) (Result, error)
}

type ComponentSiteBackend interface {
	ComponentSiteReview(context.Context, ComponentOperation, string, string) (Review, error)
	ComponentSiteSubmit(context.Context, ComponentOperation, string, Submission) (Result, error)
}
