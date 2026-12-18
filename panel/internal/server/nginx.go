package server

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	_ "embed"
	"encoding/hex"
	"errors"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"

	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
)

//go:embed assets/nginx.html
var nginxHTML string

type nginxPage struct {
	PHP              servicejobs.PHPService
	Component        string
	Site             string
	Sites            []inventory.AdminSite
	Enrollment       bool
	EnrollAllowed    bool
	UnenrollAllowed  bool
	LocalEndpoint    string
	PostgresCluster  string
	TargetWAFMode    string
	PackageOperation bool
	Grant            string
	WireAction       servicejobs.Action
	PostURL          string
	Title            string
	Action           servicejobs.PHPAction
	Review           *servicejobs.Review
	Result           *servicejobs.Result
	CSRF             string
	RequestID        string
	Message          string
	Reauth           bool
	Denied           bool
}

func phpRoutes(service servicejobs.PHPService, action servicejobs.PHPAction) (review, submit string) {
	prefix := "/services/php-fpm/" + service.Branch()
	if service == "php83" {
		prefix = "/services/php-fpm"
		if action == servicejobs.PHPStart {
			return prefix, prefix + "/start"
		}
	}
	path := prefix + "/" + string(action)
	return path, path
}

func phpServiceLinks(d *inventory.AdminDashboard, service servicejobs.PHPService) []panelLink {
	var links []panelLink
	for _, link := range []panelLink{
		{"start", "Start", ""},
		{"restart", "Restart", ""},
		{"stop", "Stop", ""},
		{"enable", "Enable at boot", ""},
		{"disable", "Disable at boot", ""},
	} {
		action := servicejobs.PHPAction(link.ID)
		if slices.Contains(d.ServiceActions, service.Grant(action)) {
			link.URL, _ = phpRoutes(service, action)
			links = append(links, link)
		}
	}
	return links
}

func phpServiceRoute(path, method string) (servicejobs.PHPService, servicejobs.PHPAction, bool) {
	for _, service := range servicejobs.PHPServices() {
		for _, action := range [...]servicejobs.PHPAction{servicejobs.PHPStart, servicejobs.PHPRestart, servicejobs.PHPStop, servicejobs.PHPEnable, servicejobs.PHPDisable} {
			review, submit := phpRoutes(service, action)
			if path == review || path == submit {
				return service, action, path == submit && (submit != review || method == http.MethodPost)
			}
		}
	}
	return "", "", false
}

func componentServicePath(o servicejobs.ComponentOperation) string {
	return "/services/" + o.Component + "/" + string(o.Action)
}

func componentServiceLinks(d *inventory.AdminDashboard, component string) []panelLink {
	var links []panelLink
	operations := servicejobs.ComponentOperations()
	if component == "postgres" || strings.HasPrefix(component, "postgres-") {
		for _, grant := range d.ServiceActions {
			o := servicejobs.ComponentGrantOperation(grant)
			if o.PostgresCluster() != "" {
				operations = append(operations, o)
			}
		}
	}
	for _, o := range operations {
		if o.IsSiteBound() {
			continue
		}
		instance := o.MemcachedInstance()
		cluster := o.PostgresCluster()
		mailService := component == "mailer" && slices.Contains(
			[]string{"postfix", "dovecot", "opendkim", "lemper-mail-author"}, o.Component)
		if (o.Component == component || (component == "memcached" && instance != "") ||
			(component == "postgres" && cluster != "") || mailService) &&
			slices.Contains(d.ServiceActions, o.Grant()) {
			action := string(o.Action)
			label := strings.ToUpper(action[:1]) + action[1:]
			if o.Action == "enable" || o.Action == "disable" {
				label += " at boot"
			}
			if component == "memcached" {
				label += " " + instance
			}
			if mailService {
				label += " " + servicePage("", "", o, "").Title
			}
			if component == "postgres" && cluster != "" {
				label += " " + cluster
			}
			switch o.TargetWAFMode() {
			case "DetectionOnly":
				label = "Detection only"
			case "On":
				label = "Enforce rules"
			}
			if o.Component == "modsec" {
				switch o.Action {
				case "update-crs":
					label = "Update OWASP CRS"
				case "remove":
					label = "Remove connector"
				}
			}
			links = append(links, panelLink{action, label, componentServicePath(o)})
		}
	}
	if component == "modsec" && (slices.Contains(d.ServiceActions, "service.modsec.enroll") ||
		slices.Contains(d.ServiceActions, "service.modsec.unenroll")) {
		links = append(links, panelLink{"enrollment", "Site enrollment", servicejobs.ComponentSiteChooserPath})
	}
	return links
}

func servicePage(php servicejobs.PHPService, action servicejobs.PHPAction, component servicejobs.ComponentOperation, site string) nginxPage {
	view := nginxPage{PHP: php, Action: action, Title: "Nginx configuration", PostURL: "/services/nginx/reload", Grant: "service.nginx.reload"}
	view.Site = site
	if site != "" {
		view.Title = "ModSecurity - " + site
	}
	if php.Valid() {
		view.Title = "PHP " + php.Branch() + " FPM"
		view.Grant, view.WireAction = php.Grant(action), action.WireAction()
		_, view.PostURL = phpRoutes(php, action)
	}
	if component.Valid() {
		view.Component, view.Action = component.Component, component.Action
		if cluster := component.PostgresCluster(); cluster != "" {
			view.PostgresCluster = cluster
			view.Title = "PostgreSQL " + cluster
			view.LocalEndpoint = "/run/postgresql"
		}
		switch component.Component {
		case "dns":
			view.Title = "Knot DNS"
		case "redis", "valkey":
			view.Title = strings.ToUpper(component.Component[:1]) + component.Component[1:]
			view.LocalEndpoint = "127.0.0.1:6379"
		case "memcached-memcache", "memcached-www-data":
			instance := component.MemcachedInstance()
			view.Title = "Memcached (" + instance + ")"
			view.LocalEndpoint = "/run/lemper-memcached-" + instance + "/memcached.sock"
		case "mariadb":
			view.Title = "MariaDB"
			view.LocalEndpoint = "/run/mysqld/mysqld.sock"
		case "postgres":
			view.Title = "PostgreSQL"
			view.PostgresCluster = "main"
			view.LocalEndpoint = "/run/postgresql"
		case "mongodb":
			view.Title = "MongoDB"
			view.LocalEndpoint = "127.0.0.1:27017"
		case "pureftpd":
			view.Title = "Pure-FTPd"
			view.LocalEndpoint = "127.0.0.1:21"
		case "vsftpd":
			view.Title = "vsftpd"
			view.LocalEndpoint = "127.0.0.1:21"
		case "postfix":
			view.Title = "Postfix"
			view.LocalEndpoint = "127.0.0.1:25, 127.0.0.1:587"
		case "dovecot":
			view.Title = "Dovecot"
			view.LocalEndpoint = "127.0.0.1:993"
		case "opendkim":
			view.Title = "OpenDKIM"
			view.LocalEndpoint = "127.0.0.1:8891"
		case "lemper-mail-author":
			view.Title = "Submission author filter"
			view.LocalEndpoint = "/var/spool/postfix/lemper-mail-author/filter.sock"
		case "fail2ban":
			view.Title, view.PackageOperation = "Fail2ban", component.IsPackage()
			view.LocalEndpoint = "/run/fail2ban/fail2ban.sock"
		case "crowdsec":
			view.Title, view.PackageOperation = "CrowdSec", component.IsPackage()
			view.LocalEndpoint = "127.0.0.1 (configured API port)"
		case "monit":
			view.Title, view.PackageOperation = "Monit", component.IsPackage()
			view.LocalEndpoint = "127.0.0.1 (configured monitoring port)"
		case "restic":
			view.Title, view.PackageOperation = "Restic", true
		case "quota":
			view.Title, view.PackageOperation = "Quota tools", true
		case "imagemagick":
			view.Title, view.PackageOperation = "ImageMagick", true
		case "bun":
			view.Title, view.PackageOperation = "Bun", true
		case "modsec":
			view.Title, view.TargetWAFMode = "ModSecurity", component.TargetWAFMode()
			view.PackageOperation = component.IsPackage()
		}
		view.Grant, view.WireAction, view.PostURL = component.Grant(), component.Action, componentServicePath(component)
	}
	if site != "" {
		view.Title = "ModSecurity - " + site
		view.PostURL = "/services/modsec/" + string(component.Action) + "/" + site
	}
	return view
}

func (h *accessHandler) serveService(w http.ResponseWriter, r *http.Request, post bool, php servicejobs.PHPService, action servicejobs.PHPAction, operation servicejobs.ComponentOperation, site string) {
	view := servicePage(php, action, operation, site)
	service, review, submit := "nginx", h.services.Review, h.services.Reload
	if php.Valid() {
		backend, ok := h.services.(servicejobs.PHPBackend)
		if !ok {
			http.NotFound(w, r)
			return
		}
		service = string(php)
		review = func(ctx context.Context, subject string) (servicejobs.Review, error) {
			return backend.PHPReview(ctx, php, action, subject)
		}
		submit = func(ctx context.Context, input servicejobs.Submission) (servicejobs.Result, error) {
			return backend.PHPSubmit(ctx, php, action, input)
		}
	} else if operation.Valid() {
		service = operation.Component
		if operation.IsSiteBound() {
			backend, ok := h.services.(servicejobs.ComponentSiteBackend)
			if !ok {
				http.NotFound(w, r)
				return
			}
			review = func(ctx context.Context, subject string) (servicejobs.Review, error) {
				return backend.ComponentSiteReview(ctx, operation, site, subject)
			}
			submit = func(ctx context.Context, input servicejobs.Submission) (servicejobs.Result, error) {
				return backend.ComponentSiteSubmit(ctx, operation, site, input)
			}
		} else {
			backend, ok := h.services.(servicejobs.ComponentBackend)
			if !ok {
				http.NotFound(w, r)
				return
			}
			review = func(ctx context.Context, subject string) (servicejobs.Review, error) {
				return backend.ComponentReview(ctx, operation, subject)
			}
			submit = func(ctx context.Context, input servicejobs.Submission) (servicejobs.Result, error) {
				return backend.ComponentSubmit(ctx, operation, input)
			}
		}
	}
	if !validAdminActionRequest(w, r, post) {
		return
	}
	if !post && (r.ContentLength != 0 || len(r.TransferEncoding) != 0) {
		requestError(w, http.StatusBadRequest)
		return
	}
	session := cookieValue(r.CookiesNamed(h.sessionName), 256)
	if session == "" {
		adminActionSignIn(w, r, post)
		return
	}
	attempt, ok := h.reserve(w, r)
	if !ok {
		return
	}
	var form url.Values
	if post {
		fields := []string{"csrf", "generation", "revision", "request_id", "totp"}
		var status int
		form, status = parseBoundedForm(w, r, fields, false, true, servicejobs.MaxRequest)
		if status != 0 {
			requestError(w, status)
			return
		}
	}
	subject, fresh, err := h.store.AdminSession(session)
	if err != nil {
		adminActionSignIn(w, r, post)
		return
	}
	attempt.succeeded()
	dashboard, err := h.serviceGrant(subject, view.Grant)
	if err != nil {
		h.serviceError(w, err, false, view)
		return
	}
	if operation.IsSiteBound() && !dashboardSite(dashboard, site) {
		h.serviceError(w, servicejobs.ErrDenied, false, view)
		return
	}
	generation := dashboard.Generation
	if post {
		h.submitService(w, r, session, subject, service, generation, fresh, form, submit, view)
		return
	}
	if !setAdminWriteDeadline(w, servicejobs.ReviewTimeout) {
		return
	}
	observation, err := review(r.Context(), subject)
	if err == nil && (observation.Service != service || observation.Action != view.WireAction || !observation.Valid() ||
		(operation.IsSiteBound() && (len(observation.Sites) != 1 || observation.Sites[0] != site))) {
		err = servicejobs.ErrUnavailable
	}
	if err != nil {
		h.serviceError(w, err, false, view)
		return
	}
	// The validation call can outlast a session or an inventory publication.
	current, fresh, err := h.store.AdminSession(session)
	if err != nil || current != subject {
		adminActionSignIn(w, r, false)
		return
	}
	dashboard, err = h.serviceGrant(subject, view.Grant)
	if err != nil {
		h.serviceError(w, err, false, view)
		return
	}
	if observation.Generation != generation || generation != dashboard.Generation {
		h.serviceError(w, servicejobs.ErrConflict, false, view)
		return
	}
	view.Review = &observation
	if observation.Revision != "" {
		nonce := h.actionCSRF(w, r)
		if fresh {
			var raw [32]byte
			rand.Read(raw[:])
			view.RequestID = hex.EncodeToString(raw[:])
			view.CSRF = serviceReviewCSRF(session, nonce, view.Grant, generation, observation.Revision, view.RequestID, view.Site)
		} else {
			view.Reauth, view.CSRF = true, nonce
		}
	}
	if view.RequestID != "" {
		enableIslands(w)
	}
	h.renderPage(w, http.StatusOK, "nginx", view)
}

func (h *accessHandler) servePackageReceipt(w http.ResponseWriter, r *http.Request, operation servicejobs.ComponentOperation, id string) {
	if !validAdminActionRequest(w, r, false) {
		return
	}
	if r.ContentLength != 0 || len(r.TransferEncoding) != 0 {
		requestError(w, http.StatusBadRequest)
		return
	}
	backend, ok := h.services.(servicejobs.PackageStatusBackend)
	if !ok {
		http.NotFound(w, r)
		return
	}
	session := cookieValue(r.CookiesNamed(h.sessionName), 256)
	if session == "" {
		adminActionSignIn(w, r, false)
		return
	}
	attempt, ok := h.reserve(w, r)
	if !ok {
		return
	}
	subject, _, err := h.store.AdminSession(session)
	if err != nil {
		adminActionSignIn(w, r, false)
		return
	}
	attempt.succeeded()
	view := servicePage("", "", operation, "")
	if _, err := h.serviceGrant(subject, view.Grant); err != nil {
		h.serviceError(w, err, false, view)
		return
	}
	if !setAdminWriteDeadline(w, servicejobs.ReviewTimeout) {
		return
	}
	input := servicejobs.PackageStatusRequest{Subject: subject, RequestID: id}
	result, err := backend.PackageStatus(r.Context(), operation, input)
	if err == nil && !input.Matches(result, operation) {
		err = servicejobs.ErrUnavailable
	}
	if err != nil {
		h.serviceError(w, err, false, view)
		return
	}
	current, _, err := h.store.AdminSession(session)
	if err != nil || current != subject {
		adminActionSignIn(w, r, false)
		return
	}
	if _, err := h.serviceGrant(subject, view.Grant); err != nil {
		h.serviceError(w, err, false, view)
		return
	}
	if strings.HasPrefix(r.URL.Path, "/api/v1/") {
		writeJSON(w, result)
		return
	}
	enableIslands(w)
	view.Result = &result
	h.renderPage(w, http.StatusOK, "nginx", view)
}

func (h *accessHandler) serviceGrant(subject, grant string) (*inventory.AdminDashboard, error) {
	if !h.enrolled(subject) {
		return nil, servicejobs.ErrDenied
	}
	dashboard, err := h.overview(subject)
	if err != nil && !errors.Is(err, ErrAdminUnavailable) {
		return nil, servicejobs.ErrDenied
	}
	if err != nil || dashboard == nil || dashboard.Subject != subject || dashboard.Generation < 1 {
		return nil, servicejobs.ErrUnavailable
	}
	if (grant == "service.nginx.reload" && !dashboard.CanReloadNginx) ||
		(grant != "service.nginx.reload" && !slices.Contains(dashboard.ServiceActions, grant)) {
		return nil, servicejobs.ErrDenied
	}
	return dashboard, nil
}

func dashboardSite(dashboard *inventory.AdminDashboard, site string) bool {
	for _, observed := range dashboard.Sites {
		if observed.Domain == site && observed.Owner != "" {
			return true
		}
	}
	return false
}

func (h *accessHandler) serveEnrollmentChooser(w http.ResponseWriter, r *http.Request) {
	if !validAdminActionRequest(w, r, false) {
		return
	}
	if r.ContentLength != 0 || len(r.TransferEncoding) != 0 {
		requestError(w, http.StatusBadRequest)
		return
	}
	session := cookieValue(r.CookiesNamed(h.sessionName), 256)
	if session == "" {
		adminActionSignIn(w, r, false)
		return
	}
	attempt, ok := h.reserve(w, r)
	if !ok {
		return
	}
	subject, _, err := h.store.AdminSession(session)
	if err != nil {
		adminActionSignIn(w, r, false)
		return
	}
	attempt.succeeded()
	if !h.enrolled(subject) {
		requestError(w, http.StatusForbidden)
		return
	}
	dashboard, err := h.overview(subject)
	if err != nil || dashboard == nil || dashboard.Subject != subject || dashboard.Generation < 1 {
		requestError(w, http.StatusServiceUnavailable)
		return
	}
	enroll := slices.Contains(dashboard.ServiceActions, "service.modsec.enroll")
	unenroll := slices.Contains(dashboard.ServiceActions, "service.modsec.unenroll")
	if !enroll && !unenroll {
		requestError(w, http.StatusForbidden)
		return
	}
	view := nginxPage{Title: "ModSecurity site enrollment", Enrollment: true, EnrollAllowed: enroll, UnenrollAllowed: unenroll}
	for _, site := range dashboard.Sites {
		if site.Owner != "" {
			view.Sites = append(view.Sites, site)
		}
	}
	h.renderPage(w, http.StatusOK, "nginx", view)
}

// Bind the service, review and request ID to both the admin session and CSRF cookie.
func serviceReviewCSRF(session, nonce, grant string, generation int32, revision, id, site string) string {
	scope := grant + ":"
	scope += strconv.FormatInt(int64(generation), 10) + ":" + revision + ":" + id
	if site != "" {
		scope += ":" + site
	}
	return sessionActionCSRF(session, scope, nonce)
}

func (h *accessHandler) submitService(w http.ResponseWriter, r *http.Request, session, subject, service string, currentGeneration int32,
	fresh bool, form url.Values, submit func(context.Context, servicejobs.Submission) (servicejobs.Result, error), view nginxPage) {
	generation, ok := parseTLSGeneration(form.Get("generation"))
	input := servicejobs.Submission{Subject: subject, Generation: generation, Revision: form.Get("revision"), RequestID: form.Get("request_id"), Site: view.Site}
	if !ok || !input.Valid() {
		requestError(w, http.StatusBadRequest)
		return
	}
	nonce := h.csrfToken(r)
	csrf := serviceReviewCSRF(session, nonce, view.Grant, generation, input.Revision, input.RequestID, view.Site)
	if nonce == "" || !hmac.Equal([]byte(csrf), []byte(form.Get("csrf"))) {
		requestError(w, http.StatusForbidden)
		return
	}
	if currentGeneration != generation {
		h.serviceError(w, servicejobs.ErrConflict, true, view)
		return
	}
	if !fresh {
		view.Reauth, view.CSRF = true, nonce
		h.renderPage(w, http.StatusForbidden, "nginx", view)
		return
	}
	if h.store.ConfirmAdminTOTP(session, form.Get("totp")) != nil {
		view.Message = "The authenticator code could not be verified. Review the service again and enter a new code."
		h.renderPage(w, http.StatusForbidden, "nginx", view)
		return
	}
	if !setAdminWriteDeadline(w, servicejobs.ClientTimeout) {
		return
	}
	if r.Header.Get("Accept") == "application/x-ndjson" {
		h.streamService(w, r, session, service, input, submit, view)
		return
	}
	result, err := submit(r.Context(), input)
	if err == nil && (result.Service != service || result.Action != view.WireAction || !result.ValidFor(input)) {
		err = servicejobs.ErrUnavailable
	}
	if err != nil {
		h.serviceError(w, err, true, view)
		return
	}
	if view.PackageOperation {
		http.Redirect(w, r, view.PostURL+"/jobs/"+result.RequestID, http.StatusSeeOther)
		return
	}
	status := http.StatusOK
	if result.State == "unconfirmed" || result.State == "reverted" {
		status = http.StatusServiceUnavailable
	}
	view.Result = &result
	h.renderPage(w, status, "nginx", view)
}

func (h *accessHandler) serviceError(w http.ResponseWriter, err error, submitted bool, view nginxPage) {
	status := http.StatusServiceUnavailable
	if view.PHP.Valid() || view.Component != "" {
		message := "The " + view.Title + " review is temporarily unavailable."
		switch {
		case errors.Is(err, servicejobs.ErrDenied):
			status, message = http.StatusForbidden, view.Title+" controls are unavailable for this account."
		case errors.Is(err, servicejobs.ErrConflict):
			status, message = http.StatusConflict, "This review is stale. Review the current "+view.Title+" configuration and state."
		case errors.Is(err, servicejobs.ErrBusy):
			message = "Another server operation is running. Review the service again after it finishes."
		case errors.Is(err, servicejobs.ErrNoPackageJob) && view.PackageOperation:
			status, message = http.StatusNotFound, "You have no package jobs for this action yet."
		case submitted:
			message = "The panel could not confirm the operation. Check " + view.Title + " on the host."
		}
		view.Message, view.Denied = message, status == http.StatusForbidden
		h.renderPage(w, status, "nginx", view)
		return
	}
	message := "The Nginx configuration review is temporarily unavailable."
	switch {
	case errors.Is(err, servicejobs.ErrDenied):
		status, message = http.StatusForbidden, "Nginx controls are unavailable for this account or service."
	case errors.Is(err, servicejobs.ErrConflict):
		status, message = http.StatusConflict, "This review is stale. Review the current configuration and service health before reloading."
	case errors.Is(err, servicejobs.ErrBusy):
		message = "Another server operation is running. Review Nginx again after it finishes."
	case submitted:
		message = "The panel could not confirm the reload. Check Nginx health before submitting another request."
	}
	view.Message, view.Denied = message, status == http.StatusForbidden
	h.renderPage(w, status, "nginx", view)
}
