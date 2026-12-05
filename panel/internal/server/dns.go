package server

import (
	"crypto/hmac"
	_ "embed"
	"errors"
	"net/http"
	"strconv"

	"github.com/joglomedia/LEMPer/panel/internal/dnsjobs"
)

//go:embed assets/dns.html
var dnsHTML string

type dnsCheckForm struct {
	Zone        string
	Generation  int32
	Incarnation string
	CSRF        string
}

func (f dnsCheckForm) token(session, nonce string) string {
	return sessionActionCSRF(session, "dns-check:"+f.Zone+":"+strconv.FormatInt(int64(f.Generation), 10)+":"+f.Incarnation, nonce)
}

type dnsRow struct {
	dnsjobs.Zone
	Check *dnsCheckForm
	Edit  *dnsEditForm
}

type dnsPage struct {
	List   bool
	Rows   []dnsRow
	Error  string
	Result *dnsjobs.Result
	Retry  *dnsCheckForm
	Editor *dnsEditorPage
}

func (h *accessHandler) serveDNS(w http.ResponseWriter, r *http.Request, post bool) {
	session, subject, ok := h.tenantActionSession(w, r, post)
	if !ok {
		return
	}
	if !h.enrolled(subject) {
		requestError(w, http.StatusForbidden)
		return
	}
	if post {
		h.checkDNS(w, r, session, subject)
		return
	}
	if r.ContentLength != 0 || len(r.TransferEncoding) != 0 {
		requestError(w, http.StatusBadRequest)
		return
	}
	catalog, err := h.dns.Catalog(r.Context(), subject)
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && !catalog.Valid() {
		err = dnsjobs.ErrUnavailable
	}
	if err != nil {
		status, message := dnsError(err)
		h.renderPage(w, status, "dns", dnsPage{Error: message})
		return
	}
	view := dnsPage{List: true}
	var nonce string
	for _, z := range catalog.Zones {
		row := dnsRow{Zone: z}
		editable := h.dnsEditor != nil && z.Editable && z.Committed != "" && z.Pending == ""
		if nonce == "" && (z.Provider == "external" || editable) {
			nonce = h.actionCSRF(w, r)
		}
		if z.Provider == "external" {
			row.Check = &dnsCheckForm{Zone: z.ID, Generation: z.Generation, Incarnation: z.Incarnation}
			row.Check.CSRF = row.Check.token(session, nonce)
		} else if editable {
			q := dnsjobs.RecordsRequest{Subject: subject, ZoneBase: dnsjobs.ZoneBase{Zone: z.ID, Generation: z.Generation, Incarnation: z.Incarnation, Base: z.Committed}}
			row.Edit = &dnsEditForm{ZoneBase: q.ZoneBase, CSRF: h.dnsToken(session, nonce, "/dns/records", q, 0)}
		}
		view.Rows = append(view.Rows, row)
	}
	h.renderPage(w, http.StatusOK, "dns", view)
}

func (h *accessHandler) checkDNS(w http.ResponseWriter, r *http.Request, session, subject string) {
	values, status := parseBoundedForm(w, r, []string{"csrf", "zone", "generation", "incarnation"}, false, true, dnsjobs.MaxRequest)
	if status != 0 {
		requestError(w, status)
		return
	}
	raw := values.Get("generation")
	gen, err := strconv.ParseInt(raw, 10, 32)
	q := dnsjobs.CheckRequest{Subject: subject, Zone: values.Get("zone"), Generation: int32(gen), Incarnation: values.Get("incarnation")}
	if err != nil || raw != strconv.FormatInt(gen, 10) || !q.Valid() {
		requestError(w, http.StatusBadRequest)
		return
	}
	form := dnsCheckForm{Zone: q.Zone, Generation: q.Generation, Incarnation: q.Incarnation, CSRF: values.Get("csrf")}
	nonce := h.csrfToken(r)
	if nonce == "" || !hmac.Equal([]byte(form.CSRF), []byte(form.token(session, nonce))) {
		requestError(w, http.StatusForbidden)
		return
	}
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	result, err := h.dns.Check(r.Context(), q)
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err == nil && !result.ValidFor(q) {
		err = dnsjobs.ErrUnavailable
	}
	var view dnsPage
	status = http.StatusOK
	if err != nil {
		status, view.Error = dnsError(err)
	} else {
		view.Result = &result
	}
	if status == http.StatusServiceUnavailable || (err == nil && !result.Match) {
		view.Retry = &form
	}
	h.renderPage(w, status, "dns", view)
}

func dnsError(err error) (int, string) {
	switch {
	case errors.Is(err, dnsjobs.ErrDenied):
		return http.StatusForbidden, "Access to this zone is unavailable."
	case errors.Is(err, dnsjobs.ErrConflict):
		return http.StatusConflict, "The zone enrollment has changed. Review your DNS zones before checking again."
	case errors.Is(err, dnsjobs.ErrBusy):
		return http.StatusServiceUnavailable, "Another DNS operation is in progress. Try again in a moment."
	default:
		return http.StatusServiceUnavailable, "DNS information is temporarily unavailable."
	}
}
