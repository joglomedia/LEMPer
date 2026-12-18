package server

import (
	"crypto/hmac"
	_ "embed"
	"errors"
	"net/http"
	"net/url"
	"strconv"

	"github.com/joglomedia/LEMPer/panel/internal/accountjobs"
)

//go:embed assets/plans.html
var plansHTML string

type plansPage struct {
	CSRF    string
	Message string
	Fresh   bool
	Plans   []accountjobs.ManagedPlan
	Review  *accountjobs.PlanReview
	Request *accountjobs.PlanRequest
	Result  *accountjobs.Result
}

func planAssignmentToken(session, nonce string, p accountjobs.PlanRequest) string {
	return sessionActionCSRF(session, "plan:"+p.Subject+":"+p.Name+":"+p.Revision+":"+p.RequestID, nonce)
}

func (h *accessHandler) servePlans(w http.ResponseWriter, r *http.Request, backend accountjobs.PlansBackend, route string) {
	post := route != "/plans"
	if !validAdminActionRequest(w, r, post) {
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
	actor, fresh, err := h.store.AdminSession(session)
	if err != nil {
		adminActionSignIn(w, r, post)
		return
	}
	attempt.succeeded()
	if !h.enrolled(actor) {
		requestError(w, http.StatusForbidden)
		return
	}
	view := plansPage{Fresh: fresh}
	if post && !fresh {
		view.Message = "Sign in again with your authenticator to manage hosting plans."
		h.renderPage(w, http.StatusForbidden, "plans", view)
		return
	}
	input := accountjobs.PlanRequest{Actor: actor, Action: "catalog"}
	if post {
		var form url.Values
		var status int
		if route == "/plans/review" {
			form, status = parseBoundedForm(w, r, []string{"csrf", "subject", "plan"}, false, true, accountjobs.MaxRequest)
		} else {
			form, status = parseBoundedForm(w, r, []string{"csrf", "action", "name", "subject", "revision", "request_id",
				"disk_soft", "disk_hard", "inode_soft", "inode_hard", "max_sites", "max_apps", "max_databases", "max_db_users",
				"max_mailboxes", "max_aliases"}, false, true, accountjobs.MaxRequest)
		}
		if status != 0 {
			requestError(w, status)
			return
		}
		input.Subject = form.Get("subject")
		if route == "/plans/review" {
			input.Action, input.Name = "review", form.Get("plan")
		} else {
			input.Action, input.Name = form.Get("action"), form.Get("name")
			input.Revision, input.RequestID = form.Get("revision"), form.Get("request_id")
			for _, limit := range []struct {
				name string
				dest *uint64
			}{
				{"disk_soft", &input.Limits.DiskSoft}, {"disk_hard", &input.Limits.DiskHard},
				{"inode_soft", &input.Limits.InodeSoft}, {"inode_hard", &input.Limits.InodeHard},
				{"max_sites", &input.Limits.MaxSites},
				{"max_apps", &input.Limits.MaxApps},
				{"max_databases", &input.Limits.MaxDatabases}, {"max_db_users", &input.Limits.MaxDBUsers},
				{"max_mailboxes", &input.Limits.MaxMailboxes}, {"max_aliases", &input.Limits.MaxAliases},
			} {
				raw := form.Get(limit.name)
				n, err := strconv.ParseUint(raw, 10, 64)
				if err != nil || strconv.FormatUint(n, 10) != raw {
					requestError(w, http.StatusBadRequest)
					return
				}
				*limit.dest = n
			}
			switch input.Action {
			case "save", "retire", "delete", "assign":
			default:
				requestError(w, http.StatusBadRequest)
				return
			}
		}
		allowed := h.validCSRF(r, form.Get("csrf"))
		if input.Action == "assign" {
			nonce := h.csrfToken(r)
			allowed = nonce != "" && hmac.Equal([]byte(planAssignmentToken(session, nonce, input)), []byte(form.Get("csrf")))
		}
		if !allowed {
			requestError(w, http.StatusForbidden)
			return
		}
	}
	if !input.Valid() {
		requestError(w, http.StatusBadRequest)
		return
	}
	if !setAdminWriteDeadline(w, accountjobs.ClientTimeout) {
		return
	}
	result, err := backend.Plan(r.Context(), input)
	if current, _, sessionErr := h.store.AdminSession(session); sessionErr != nil || current != actor || !h.enrolled(actor) {
		requestError(w, http.StatusForbidden)
		return
	}
	if err == nil && !result.ValidFor(input) {
		err = accountjobs.ErrUnavailable
	}
	if err != nil {
		status, message := accountsError(err)
		view.Message = message
		if input.Action == "assign" && errors.Is(err, accountjobs.ErrUnavailable) {
			view.Request = &input
			view.CSRF = planAssignmentToken(session, h.csrfToken(r), input)
		}
		h.renderPage(w, status, "plans", view)
		return
	}
	switch input.Action {
	case "catalog":
		view.Plans, view.CSRF = result.Plans, h.actionCSRF(w, r)
	case "review":
		view.Review = result.Review
		if result.Review.Fits() {
			input.Action, input.Revision, input.RequestID = "assign", result.Review.Revision, newAccountRequestID()
			view.Request, view.CSRF = &input, planAssignmentToken(session, h.actionCSRF(w, r), input)
		}
	case "assign":
		view.Result = result.Result
		if result.Result.State == "pending" {
			view.Request, view.CSRF = &input, planAssignmentToken(session, h.csrfToken(r), input)
			h.renderPage(w, http.StatusAccepted, "plans", view)
			return
		}
	default:
		http.Redirect(w, r, "/plans", http.StatusSeeOther)
		return
	}
	h.renderPage(w, http.StatusOK, "plans", view)
}
