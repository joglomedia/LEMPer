package server

import (
	"context"
	"encoding/json/v2"
	"errors"
	"net/http"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
)

func writeJSON(w http.ResponseWriter, value any) {
	data, err := json.Marshal(value)
	if err != nil {
		requestError(w, 503)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Write(data)
}

// Keep accounts, sites, raw grants and security observations out of the
// frequent refresh path. Only the Manage link is exposed here.
func writeCatalog(w http.ResponseWriter, catalog []stackComponent, checked, observed string) {
	type instance struct {
		Name  string `json:"name"`
		State string `json:"state"`
	}
	type link struct {
		Label string `json:"label"`
		URL   string `json:"url"`
	}
	type row struct {
		Name         string     `json:"name"`
		Installation string     `json:"installation"`
		Ownership    string     `json:"ownership"`
		Units        []instance `json:"units"`
		Actions      []link     `json:"actions"`
	}
	rows := make([]row, 0, len(catalog))
	for _, c := range catalog {
		item := row{Name: c.Name, Installation: c.Installation, Ownership: c.Ownership}
		for _, unit := range c.Instances {
			item.Units = append(item.Units, instance{unit.Name, unit.State})
		}
		item.Actions = []link{{c.Manage.Label, c.Manage.URL}}
		rows = append(rows, item)
	}
	writeJSON(w, map[string]any{"checked": checked, "observed": observed, "rows": rows})
}

type serviceEvent struct {
	Phase   string              `json:"phase,omitempty"`
	Result  *servicejobs.Result `json:"result,omitempty"`
	Receipt string              `json:"receipt,omitempty"`
	Error   string              `json:"error,omitempty"`
}

// Enter only after the ordinary reviewed form has passed CSRF, generation,
// grant and fresh TOTP checks. Streaming never retries a mutation.
func (h *accessHandler) streamService(w http.ResponseWriter, r *http.Request, session, service string, input servicejobs.Submission,
	submit func(context.Context, servicejobs.Submission) (servicejobs.Result, error), view nginxPage) {
	w.Header().Set("Content-Type", "application/x-ndjson")
	w.Header().Set("X-Accel-Buffering", "no")
	send := func(event serviceEvent) {
		data, err := json.Marshal(event)
		if err == nil {
			w.Write(append(data, '\n'))
			http.NewResponseController(w).Flush()
		}
	}
	send(serviceEvent{Phase: "accepted"})
	phases := make(chan string, 8)
	done := make(chan struct{})
	var result servicejobs.Result
	var err error
	go func() {
		defer close(done)
		result, err = submit(gateway.TraceProgress(r.Context(), phases), input)
	}()
	for {
		select {
		case phase := <-phases:
			send(serviceEvent{Phase: phase})
		case <-done:
			for len(phases) > 0 {
				send(serviceEvent{Phase: <-phases})
			}
			event := serviceEvent{}
			switch {
			case errors.Is(err, servicejobs.ErrConflict):
				event.Error = "The review changed. Review the current state again."
			case errors.Is(err, servicejobs.ErrBusy):
				event.Error = "Another operation is running. Review again when it finishes."
			case errors.Is(err, servicejobs.ErrDenied):
				event.Error = "The service action was denied."
			case err != nil || result.Service != service || result.Action != view.WireAction || !result.ValidFor(input):
				event.Error = "Outcome unavailable. Check the host before submitting another request."
			default:
				subject, _, sessionErr := h.store.AdminSession(session)
				dashboard, grantErr := h.serviceGrant(input.Subject, view.Grant)
				if sessionErr != nil || subject != input.Subject || grantErr != nil || dashboard.Generation != input.Generation ||
					(input.Site != "" && !dashboardSite(dashboard, input.Site)) {
					event.Error = "Access changed. Sign in and check the service before retrying."
				} else {
					event.Result = &result
					if view.PackageOperation {
						event.Receipt = view.PostURL + "/jobs/" + result.RequestID
					}
				}
			}
			send(event)
			return
		}
	}
}
