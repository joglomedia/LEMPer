package dnsjobs

import (
	"context"
	"net/http"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

type client struct{ http *http.Client }

func NewClient() Backend {
	return &client{http: gateway.RootClient(GatewaySocket, 55*time.Second, ErrUnavailable)}
}

func (c *client) Catalog(ctx context.Context, subject string) (Catalog, error) {
	input := CatalogRequest{Subject: subject}
	if !input.Valid() {
		return Catalog{}, ErrDenied
	}
	ctx, cancel := context.WithTimeout(ctx, 22*time.Second)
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

func (c *client) Check(ctx context.Context, input CheckRequest) (Result, error) {
	if !input.Valid() {
		return Result{}, ErrConflict
	}
	var result Result
	if err := c.call(ctx, CheckPath, input, &result); err != nil {
		return Result{}, err
	}
	if !result.ValidFor(input) {
		return Result{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) call(ctx context.Context, path string, input, output any) error {
	switch gateway.PostJSON(ctx, c.http, path, input, output, MaxRequest, MaxResponse) {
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
