package cacheworker

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json/v2"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"os/user"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/cachecontract"
	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

const panelPath = "/v1/panel"
const panelScope = ":panel:"

var (
	subjectPattern      = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
	ErrCacheDenied      = errors.New("cache access denied")
	ErrCacheUnavailable = errors.New("cache worker unavailable")
	ErrCacheMissing     = errors.New("cache job not found")
	ErrCacheConflict    = errors.New("cache request changed")
	ErrCacheBusy        = errors.New("cache queue full")
)

type PanelTarget struct {
	Subject    string `json:"subject"`
	Site       string `json:"site"`
	Generation int32  `json:"generation"`
}

func (p PanelTarget) valid() bool {
	return subjectPattern.MatchString(p.Subject) && siteID.MatchString(p.Site) && p.Generation > 0
}

type PanelRequest struct {
	PanelTarget
	Operation string `json:"operation"`
	Revision  string `json:"revision,omitempty"`
	RequestID string `json:"request_id,omitempty"`
	Path      string `json:"path,omitempty"`
	JobID     string `json:"job_id,omitempty"`
}

func (p PanelRequest) Valid() bool {
	if !p.PanelTarget.valid() {
		return false
	}
	switch p.Operation {
	case "read":
		return p.Revision == "" && p.RequestID == "" && p.Path == "" && (p.JobID == "" || jobID.MatchString(p.JobID))
	case "purge_url", "purge_site":
		return digest.MatchString(p.Revision) && jobID.MatchString(p.RequestID) && p.JobID == "" &&
			((p.Operation == "purge_site" && p.Path == "") || (p.Operation == "purge_url" && operatorPath.MatchString(p.Path) && cachecontract.ValidPath(p.Path)))
	default:
		return false
	}
}

type PanelStatus struct {
	Backend   string `json:"backend"`
	Revision  string `json:"revision"`
	PurgeURL  bool   `json:"purge_url"`
	PurgeSite bool   `json:"purge_site"`
}

type PanelResult struct {
	Cache  *PanelStatus `json:"cache,omitempty"`
	JobID  string       `json:"job_id,omitempty"`
	State  string       `json:"state,omitempty"`
	Reason string       `json:"reason,omitempty"`
}

func panelSocket(site string) string {
	return filepath.Join("/run/lemper-cache-panel", site, "tenant.sock")
}

func panelListener(site string) (*net.UnixListener, uint32, error) {
	p := panelSocket(site)
	group, err := user.LookupGroup("lemper-panel-tenant")
	if err != nil || !gateway.TrustedDirectories(filepath.Dir(p)) {
		return nil, 0, ErrCacheUnavailable
	}
	gid, err := strconv.ParseUint(group.Gid, 10, 32)
	if err != nil || gid == 0 {
		return nil, 0, ErrCacheUnavailable
	}
	if info, err := os.Lstat(p); err == nil {
		if info.Mode()&os.ModeType != os.ModeSocket || info.Sys().(*syscall.Stat_t).Uid != 0 || os.Remove(p) != nil {
			return nil, 0, ErrCacheUnavailable
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, 0, ErrCacheUnavailable
	}
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: p, Net: "unix"})
	if err != nil {
		return nil, 0, ErrCacheUnavailable
	}
	if os.Chown(p, 0, int(gid)) == nil && os.Chmod(p, 0o660) == nil {
		if uid, ok := gateway.TenantUID(listener, p); ok {
			return listener, uid, nil
		}
	}
	listener.Close()
	return nil, 0, ErrCacheUnavailable
}

type PanelClient struct{}

func (PanelClient) Cache(ctx context.Context, input PanelRequest) (PanelResult, error) {
	var result PanelResult
	if !input.Valid() {
		return result, ErrCacheDenied
	}
	body, err := json.Marshal(input)
	if err != nil {
		return result, ErrCacheUnavailable
	}
	r, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://localhost"+panelPath, bytes.NewReader(body))
	if err != nil {
		return result, ErrCacheUnavailable
	}
	r.Header.Set("Content-Type", "application/json")
	c := gateway.RootClient(panelSocket(input.Site), 6*time.Second, ErrCacheUnavailable)
	res, err := c.Do(r)
	if err != nil {
		return result, ErrCacheUnavailable
	}
	defer res.Body.Close()
	expect := http.StatusOK
	if input.Operation != "read" {
		expect = http.StatusAccepted
	}
	switch res.StatusCode {
	case expect:
	case http.StatusForbidden:
		return result, ErrCacheDenied
	case http.StatusNotFound:
		return result, ErrCacheMissing
	case http.StatusConflict:
		return result, ErrCacheConflict
	case http.StatusTooManyRequests:
		return result, ErrCacheBusy
	default:
		return result, ErrCacheUnavailable
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, 4097))
	if types := res.Header.Values("Content-Type"); err != nil || len(data) > 4096 || len(types) != 1 ||
		types[0] != "application/json" || len(res.Header.Values("Content-Encoding")) != 0 ||
		json.Unmarshal(data, &result, json.RejectUnknownMembers(true)) != nil || !result.valid(input) {
		return PanelResult{}, ErrCacheUnavailable
	}
	return result, nil
}

func (p PanelResult) valid(input PanelRequest) bool {
	switch {
	case input.Operation != "read":
		return jobID.MatchString(p.JobID) && p.Cache == nil && p.State == "" && p.Reason == ""
	case input.JobID == "":
		return p.Cache != nil && (p.Cache.Backend == "fastcgi" || p.Cache.Backend == "proxy") &&
			digest.MatchString(p.Cache.Revision) && p.JobID == "" && p.State == "" && p.Reason == ""
	default:
		if p.JobID != input.JobID || p.Cache != nil {
			return false
		}
		switch p.State {
		case "queued", "running", "verified":
			return p.Reason == ""
		case "failed", "revoked":
			switch p.Reason {
			case "binding_changed", "configuration_changed", "authorization_check_failed", "prepare_failed", "invalidation_failed", "verification_failed":
				return true
			}
		}
		return false
	}
}

type panelClaim struct {
	Subject    string `json:"subject"`
	Generation string `json:"generation"`
	Operation  string `json:"operation"`
	Revision   string `json:"revision"`
}

func (p PanelRequest) claim() panelClaim {
	return panelClaim{p.Subject, strconv.FormatInt(int64(p.Generation), 10), p.Operation, p.Revision}
}

func (p panelClaim) scope(binding string) string {
	return binding + panelScope + p.Subject + ":" + p.Generation + ":" + p.Revision
}

func claimFromJob(j job) *panelClaim {
	_, scope, ok := strings.Cut(j.binding, panelScope)
	if !ok {
		return nil
	}
	fields := strings.Split(scope, ":")
	if len(fields) != 3 {
		return &panelClaim{} // Malformed state must fail closed at the adapter.
	}
	return &panelClaim{fields[0], fields[1], j.input.Operation, fields[2]}
}

func (h hostBackend) authorizePanel(ctx context.Context, claim panelClaim) (PanelStatus, error) {
	var status PanelStatus
	if !h.current() {
		return status, errRevoked
	}
	script := gateway.TrustedAdapter("cache_job.sh")
	if script == "" {
		return status, ErrCacheUnavailable
	}
	input := command{Site: h.Site, Binding: h.fingerprint, Domain: h.Domain, Backend: h.Backend, Panel: &claim}
	switch gateway.RunAdapter(ctx, 2*time.Second, script, "panel-authorize", "LEMPER_CACHE_OPERATOR=1", input, &status, 4096, 512) {
	case 0:
		if status.Backend == h.Backend && digest.MatchString(status.Revision) {
			return status, nil
		}
	case 3:
		return status, errRevoked
	case 4:
		return status, errConflict
	}
	return status, ErrCacheUnavailable
}

type panelHandler struct {
	worker   *worker
	lifetime context.Context
}

func (h panelHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	var input PanelRequest
	if r.Host != "localhost" || r.URL.IsAbs() || r.URL.EscapedPath() != panelPath || r.URL.RawQuery != "" ||
		r.URL.ForceQuery || r.Proto != "HTTP/1.1" || r.Method != http.MethodPost ||
		!gateway.ReadJSON(w, r, &input, 4096) || !input.Valid() {
		reply(w, http.StatusBadRequest, nil)
		return
	}
	if input.Site != h.worker.site {
		reply(w, http.StatusForbidden, nil)
		return
	}
	claim := input.claim()
	cache, err := h.worker.panel.authorizePanel(r.Context(), claim)
	if err != nil {
		panelError(w, err)
		return
	}
	claim.Revision = cache.Revision
	scope := claim.scope(h.worker.binding)
	if input.Operation == "read" && input.JobID == "" {
		reply(w, http.StatusOK, PanelResult{Cache: &cache})
		return
	}
	if input.Operation == "read" {
		j, err := h.worker.journal.status(r.Context(), scope, input.JobID)
		if err != nil {
			panelError(w, err)
			return
		}
		if _, err := h.worker.panel.authorizePanel(r.Context(), claim); err != nil {
			panelError(w, err)
			return
		}
		reply(w, http.StatusOK, PanelResult{JobID: j.id, State: j.state, Reason: j.reason})
		return
	}
	id, err := h.worker.journal.submit(h.lifetime, scope, cachecontract.Submission{
		RequestID: input.RequestID, Operation: input.Operation, Path: input.Path,
	})
	if err != nil {
		panelError(w, err)
		return
	}
	if _, err := h.worker.panel.authorizePanel(r.Context(), claim); err != nil {
		panelError(w, err)
		h.worker.notify()
		return
	}
	reply(w, http.StatusAccepted, PanelResult{JobID: id})
	h.worker.notify()
}

func panelError(w http.ResponseWriter, err error) {
	var status int
	switch {
	case errors.Is(err, errRevoked):
		status = http.StatusForbidden
	case errors.Is(err, sql.ErrNoRows):
		status = http.StatusNotFound
	case errors.Is(err, errConflict):
		status = http.StatusConflict
	case errors.Is(err, errFull):
		status = http.StatusTooManyRequests
	default:
		status = http.StatusServiceUnavailable
	}
	reply(w, status, nil)
}
