package cacheworker

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"regexp"
	"strings"

	"github.com/joglomedia/LEMPer/panel/internal/cachecontract"
)

const jobsPath = "/v1/jobs"

var jobID = regexp.MustCompile(`^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$`)
var operatorPath = regexp.MustCompile(`^/[A-Za-z0-9._~/%-]*$`)

type handler struct {
	worker    *worker
	lifetime  context.Context
	wordpress bool
}

func (h handler) binding() string {
	if h.wordpress {
		return h.worker.wordpress
	}
	return h.worker.binding
}

func (h handler) authorized(w http.ResponseWriter, ctx context.Context) bool {
	if !h.worker.target.current() {
		reply(w, http.StatusForbidden, nil)
		return false
	}
	if h.wordpress {
		switch err := h.worker.target.authorizeWordPress(ctx); {
		case errors.Is(err, errRevoked):
			reply(w, http.StatusForbidden, nil)
			return false
		case err != nil:
			reply(w, http.StatusServiceUnavailable, nil)
			return false
		}
	}
	return true
}

func (h handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	path := r.URL.EscapedPath()
	if r.Host != "localhost" || r.URL.IsAbs() || r.URL.RawQuery != "" || r.URL.ForceQuery || r.Proto != "HTTP/1.1" {
		reply(w, http.StatusBadRequest, nil)
		return
	}
	if !h.worker.target.current() {
		reply(w, http.StatusForbidden, nil)
		return
	}
	switch {
	case path == jobsPath && r.Method == http.MethodPost:
		h.submit(w, r)
	case r.Method == http.MethodGet && strings.HasPrefix(path, jobsPath+"/"):
		id := strings.TrimPrefix(path, jobsPath+"/")
		if !jobID.MatchString(id) || r.ContentLength != 0 || len(r.TransferEncoding) != 0 {
			reply(w, http.StatusBadRequest, nil)
			return
		}
		h.status(w, r, id)
	default:
		reply(w, http.StatusNotFound, nil)
	}
}

func (h handler) submit(w http.ResponseWriter, r *http.Request) {
	types := r.Header.Values("Content-Type")
	if len(types) != 1 || types[0] != "application/json" || r.ContentLength <= 0 || r.ContentLength > 4096 ||
		len(r.TransferEncoding) != 0 || len(r.Header.Values("Content-Encoding")) != 0 {
		reply(w, http.StatusBadRequest, nil)
		return
	}
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 4096))
	if err != nil || int64(len(data)) != r.ContentLength {
		reply(w, http.StatusBadRequest, nil)
		return
	}
	input, err := cachecontract.ParseSubmission(data)
	if err != nil || (input.Operation == "purge_url" && !operatorPath.MatchString(input.Path)) {
		reply(w, http.StatusBadRequest, nil)
		return
	}
	if !h.authorized(w, r.Context()) {
		return
	}
	id, err := h.worker.journal.submit(h.lifetime, h.binding(), input)
	switch {
	case errors.Is(err, errConflict):
		reply(w, http.StatusConflict, nil)
	case errors.Is(err, errFull):
		reply(w, http.StatusTooManyRequests, nil)
	case err != nil:
		reply(w, http.StatusServiceUnavailable, nil)
	default:
		h.worker.notify()
		// A withdrawn binding must not reveal either a new or an existing ID.
		if !h.authorized(w, r.Context()) {
			return
		}
		reply(w, http.StatusAccepted, cachecontract.Accepted{JobID: id})
	}
}

func (h handler) status(w http.ResponseWriter, r *http.Request, id string) {
	j, err := h.worker.journal.status(r.Context(), h.binding(), id)
	if !h.wordpress && errors.Is(err, sql.ErrNoRows) {
		j, err = h.worker.journal.panelStatus(r.Context(), h.binding(), id)
	}
	if !h.authorized(w, r.Context()) {
		return
	}
	switch {
	case errors.Is(err, sql.ErrNoRows):
		reply(w, http.StatusNotFound, nil)
	case err != nil:
		reply(w, http.StatusServiceUnavailable, nil)
	default:
		status := cachecontract.Status{JobID: j.id, RequestID: j.input.RequestID, SiteID: h.worker.site,
			Generation: h.worker.gen, State: j.state}
		if j.reason != "" {
			status.Reason = &j.reason
		}
		reply(w, http.StatusOK, status)
	}
}

func reply(w http.ResponseWriter, status int, data any) {
	if data == nil {
		codes := map[int]string{400: "invalid_request", 403: "denied", 404: "not_found", 409: "conflict",
			429: "queue_full", 503: "unavailable"}
		data = struct {
			Error string `json:"error"`
		}{codes[status]}
	}
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(data)
}
