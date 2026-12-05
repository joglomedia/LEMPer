package server

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json/v2"
	"errors"
	"net/http"
	"net/url"
	"strconv"
	"strings"

	"github.com/joglomedia/LEMPer/panel/internal/dnsjobs"
)

type dnsEditForm struct {
	dnsjobs.ZoneBase
	CSRF string
	dnsjobs.Record
	Text      string
	Candidate string
	Serial    uint32
}

type dnsEditorPage struct {
	Domain  string
	Form    dnsEditForm
	Records *dnsjobs.Records
	Preview *dnsjobs.Preview
	Applied *dnsjobs.Applied
}

// The browser knows both cookie values. A process-private key makes it
// possible to issue an apply token only after a successful, fenced preview.
func (h *accessHandler) dnsToken(session, nonce, path string, request any, serial uint32) string {
	mac := hmac.New(sha256.New, h.dnsReviewKey[:])
	if err := json.MarshalWrite(mac, []any{session, nonce, path, request, serial}); err != nil {
		return ""
	}
	return base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

func (h *accessHandler) editableDNSZone(ctx context.Context, q dnsjobs.RecordsRequest) (string, error) {
	catalog, err := h.dns.Catalog(ctx, q.Subject)
	if err != nil {
		return "", err
	}
	if !catalog.Valid() {
		return "", dnsjobs.ErrUnavailable
	}
	for _, z := range catalog.Zones {
		if z.ID != q.Zone {
			continue
		}
		if z.Provider != "knot" || !z.Editable {
			return "", dnsjobs.ErrDenied
		}
		if z.Generation != q.Generation || z.Incarnation != q.Incarnation || z.Committed != q.Base || z.Pending != "" {
			return "", dnsjobs.ErrConflict
		}
		return z.Domain, nil
	}
	return "", dnsjobs.ErrDenied
}

func dnsUint(s string, bits int) (uint32, bool) {
	n, err := strconv.ParseUint(s, 10, bits)
	return uint32(n), err == nil && s == strconv.FormatUint(n, 10)
}

func dnsRecordInput(form url.Values) (dnsjobs.Record, bool) {
	ttl, ok := dnsUint(form.Get("ttl"), 31)
	raw := strings.ReplaceAll(form.Get("values"), "\r\n", "\n")
	values := dnsjobs.Values{}
	if raw != "" {
		values = strings.Split(strings.TrimSuffix(raw, "\n"), "\n")
	}
	return dnsjobs.Record{Owner: form.Get("owner"), Type: form.Get("type"), RecordData: dnsjobs.RecordData{TTL: &ttl, Values: values}}, ok
}

func (h *accessHandler) renderDNSEditError(w http.ResponseWriter, path string, err error) {
	status, message := dnsError(err)
	switch {
	case errors.Is(err, dnsjobs.ErrConflict):
		message = "The zone changed or has a pending publication. Return to DNS zones and review its current revision."
	case errors.Is(err, dnsjobs.ErrInvalid):
		status, message = http.StatusUnprocessableEntity, "This record change is invalid or protected. Review the owner, type, TTL and values."
	case path == "/dns/apply" && errors.Is(err, dnsjobs.ErrUnavailable):
		message = "The panel could not confirm publication. Return to DNS zones to check the committed and pending revisions."
	}
	h.renderPage(w, status, "dns", dnsPage{Error: message})
}

func (h *accessHandler) serveDNSEdit(w http.ResponseWriter, r *http.Request, path string) {
	session, subject, ok := h.tenantActionSession(w, r, true)
	if !ok {
		return
	}
	fields := []string{"csrf", "zone", "generation", "incarnation", "base"}
	if path != "/dns/records" {
		fields = append(fields, "owner", "type", "ttl", "values")
	}
	if path == "/dns/apply" {
		fields = append(fields, "candidate", "serial", "confirm")
	}
	form, status := parseBoundedForm(w, r, fields, false, true, dnsjobs.MaxEditRequest)
	if status != 0 {
		requestError(w, status)
		return
	}
	generation, ok := dnsUint(form.Get("generation"), 31)
	q := dnsjobs.RecordsRequest{Subject: subject, ZoneBase: dnsjobs.ZoneBase{Zone: form.Get("zone"), Generation: int32(generation),
		Incarnation: form.Get("incarnation"), Base: form.Get("base")}}
	if !ok || !q.Valid() {
		requestError(w, http.StatusBadRequest)
		return
	}
	var preview dnsjobs.PreviewRequest
	if path != "/dns/records" {
		record, validTTL := dnsRecordInput(form)
		preview = dnsjobs.PreviewRequest{RecordsRequest: q, Record: record}
		if !validTTL || !preview.Valid() {
			h.renderDNSEditError(w, path, dnsjobs.ErrInvalid)
			return
		}
	}
	var signed any = q
	var apply dnsjobs.ApplyRequest
	var serial uint32
	if path == "/dns/apply" {
		serial, ok = dnsUint(form.Get("serial"), 32)
		apply = dnsjobs.ApplyRequest{PreviewRequest: preview, Candidate: form.Get("candidate")}
		if !ok || !apply.Valid() || form.Get("confirm") != "apply" {
			requestError(w, http.StatusBadRequest)
			return
		}
		signed = apply
	}
	nonce := h.csrfToken(r)
	token := h.dnsToken(session, nonce, path, signed, serial)
	if nonce == "" || token == "" || !hmac.Equal([]byte(form.Get("csrf")), []byte(token)) {
		requestError(w, http.StatusForbidden)
		return
	}
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	domain, err := h.editableDNSZone(r.Context(), q)
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err != nil {
		h.renderDNSEditError(w, path, err)
		return
	}
	view := dnsEditorPage{Domain: domain, Form: dnsEditForm{ZoneBase: q.ZoneBase}}
	switch path {
	case "/dns/records":
		var records dnsjobs.Records
		records, err = h.dnsEditor.Records(r.Context(), q)
		if err == nil && records.ValidFor(q) {
			view.Records = &records
			view.Form.CSRF = h.dnsToken(session, nonce, "/dns/preview", q, 0)
		} else if err == nil {
			err = dnsjobs.ErrUnavailable
		}
	case "/dns/preview":
		var reviewed dnsjobs.Preview
		reviewed, err = h.dnsEditor.Preview(r.Context(), preview)
		if err == nil && reviewed.ValidFor(preview) {
			view.Preview = &reviewed
			apply = dnsjobs.ApplyRequest{PreviewRequest: preview, Candidate: reviewed.Candidate}
			view.Form.Record, view.Form.Text = preview.Record, form.Get("values")
			view.Form.Candidate, view.Form.Serial = reviewed.Candidate, *reviewed.Serial
			view.Form.CSRF = h.dnsToken(session, nonce, "/dns/apply", apply, *reviewed.Serial)
		} else if err == nil {
			err = dnsjobs.ErrUnavailable
		}
	case "/dns/apply":
		var result dnsjobs.Applied
		result, err = h.dnsEditor.Apply(r.Context(), apply)
		if err == nil && result.ValidFor(apply) && *result.Serial == serial {
			view.Applied = &result
		} else if err == nil {
			err = dnsjobs.ErrUnavailable
		}
	}
	if !h.tenantSessionCurrent(w, r, session, subject) {
		return
	}
	if err != nil {
		h.renderDNSEditError(w, path, err)
		return
	}
	h.renderPage(w, http.StatusOK, "dns", dnsPage{Editor: &view})
}
