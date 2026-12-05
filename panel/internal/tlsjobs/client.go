package tlsjobs

import (
	"bytes"
	"context"
	"encoding/json/v2"
	"io"
	"net/http"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

// GatewaySocket is the systemd-owned socket for the admin service.
const GatewaySocket = "/run/lemper-panel-gateway/admin.sock"
const TenantSocket = "/run/lemper-panel-gateway/tenant.sock"

// ClientTimeout bounds a single synchronous gateway request.
const ClientTimeout = 25 * time.Second

type client struct{ http *http.Client }

func NewClient() Backend       { return newClient(GatewaySocket) }
func NewTenantClient() Backend { return newClient(TenantSocket) }

func newClient(path string) *client {
	return &client{http: gateway.RootClient(path, ClientTimeout, ErrUnavailable)}
}

func (c *client) List(ctx context.Context, actor string) ([]Target, error) {
	var targets []Target
	err := c.call(ctx, "/v1/list", map[string]string{"actor": actor}, &targets)
	if err == nil && targets == nil {
		err = ErrUnavailable
	}
	return targets, err
}

func (c *client) Submit(ctx context.Context, submission Submission) (Job, error) {
	var job Job
	err := c.call(ctx, "/v1/submit", submission, &job)
	if err == nil && (job.ID == "" || job.Site != submission.Site || job.Generation != submission.Generation) {
		return Job{}, ErrUnavailable
	}
	return job, err
}

func (c *client) Status(ctx context.Context, actor, id string) (Job, error) {
	var job Job
	err := c.call(ctx, "/v1/status", map[string]string{"actor": actor, "id": id}, &job)
	if err == nil && (job.ID == "" || job.ID != id) {
		return Job{}, ErrUnavailable
	}
	return job, err
}

func (c *client) call(ctx context.Context, endpoint string, input, output any) error {
	body, err := json.Marshal(input)
	if err != nil {
		return ErrUnavailable
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://gateway"+endpoint, bytes.NewReader(body))
	if err != nil {
		return ErrUnavailable
	}
	req.Header.Set("Content-Type", "application/json")
	res, err := c.http.Do(req)
	if err != nil {
		return ErrUnavailable
	}
	defer res.Body.Close()
	switch res.StatusCode {
	case http.StatusOK:
	case http.StatusBadRequest, http.StatusForbidden, http.StatusNotFound:
		return ErrDenied
	case http.StatusConflict:
		return ErrConflict
	case http.StatusTooManyRequests:
		return ErrBusy
	default:
		return ErrUnavailable
	}
	const limit = 2 << 20
	data, err := io.ReadAll(io.LimitReader(res.Body, limit+1))
	if err != nil || len(data) > limit || res.Header.Get("Content-Type") != "application/json" ||
		json.Unmarshal(data, output, json.RejectUnknownMembers(true)) != nil {
		return ErrUnavailable
	}
	return nil
}
