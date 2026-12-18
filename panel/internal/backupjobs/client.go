package backupjobs

import (
	"context"
	"net/http"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

// ClientTimeout stays inside the tenant service's five-minute response budget
// while allowing a site-sized staging restore to finish.
const ClientTimeout = 4*time.Minute + 15*time.Second

type client struct{ http *http.Client }

func NewClient() Backend {
	return &client{http: gateway.RootClient(GatewaySocket, ClientTimeout, ErrUnavailable)}
}

func (c *client) BackupRestore(ctx context.Context, input RestoreRequest) (RestoreResult, error) {
	if !input.Valid() {
		return RestoreResult{}, ErrDenied
	}
	var result RestoreResult
	if err := c.call(ctx, RestorePath, input, &result); err != nil {
		return RestoreResult{}, err
	}
	if !result.ValidFor(input) {
		return RestoreResult{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) call(ctx context.Context, route string, input, output any) error {
	switch gateway.PostJSON(ctx, c.http, route, input, output, MaxRequest, MaxResponse) {
	case http.StatusOK:
		return nil
	case http.StatusForbidden:
		return ErrDenied
	case http.StatusConflict:
		return ErrConflict
	case http.StatusUnprocessableEntity:
		return ErrCapacity
	case http.StatusTooManyRequests:
		return ErrBusy
	default:
		return ErrUnavailable
	}
}
