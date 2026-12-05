package mailjobs

import (
	"context"
	"net/http"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

const (
	ClientTimeout  = 55 * time.Second
	CatalogTimeout = 22 * time.Second
)

type client struct{ http *http.Client }

func NewClient() Backend {
	return &client{http: gateway.RootClient(GatewaySocket, ClientTimeout, ErrUnavailable)}
}

func (c *client) Catalog(ctx context.Context, subject string) (Catalog, error) {
	input := CatalogRequest{Subject: subject}
	if !input.Valid() {
		return Catalog{}, ErrDenied
	}
	ctx, cancel := context.WithTimeout(ctx, CatalogTimeout)
	defer cancel()
	var result Catalog
	if err := c.call(ctx, CatalogPath, input, &result); err != nil {
		return Catalog{}, err
	}
	if !result.Valid() {
		return Catalog{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) Rotate(ctx context.Context, input Submission) (Result, error) {
	if !input.Valid() {
		return Result{}, ErrConflict
	}
	var result Result
	if err := c.call(ctx, RotatePath, input, &result); err != nil {
		return Result{}, err
	}
	if !result.ValidFor(input) {
		return Result{}, ErrUnavailable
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
	case http.StatusTooManyRequests:
		return ErrBusy
	default:
		return ErrUnavailable
	}
}
