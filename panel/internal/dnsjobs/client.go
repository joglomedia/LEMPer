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

type editClient struct{ http *http.Client }

func NewEditClient() EditBackend {
	return &editClient{http: gateway.RootClient(EditSocket, 115*time.Second, ErrUnavailable)}
}

func (c *editClient) Records(ctx context.Context, q RecordsRequest) (Records, error) {
	return requestEdit[Records](ctx, c, RecordsPath, q)
}

func (c *editClient) Preview(ctx context.Context, q PreviewRequest) (Preview, error) {
	return requestEdit[Preview](ctx, c, PreviewPath, q)
}

func (c *editClient) Apply(ctx context.Context, q ApplyRequest) (Applied, error) {
	return requestEdit[Applied](ctx, c, ApplyPath, q)
}

func requestEdit[R interface{ ValidFor(Q) bool }, Q interface{ Valid() bool }](ctx context.Context, c *editClient, path string, q Q) (R, error) {
	var zero, result R
	if !q.Valid() {
		return zero, ErrInvalid
	}
	if err := call(ctx, c.http, path, q, &result, MaxEditRequest); err != nil {
		return zero, err
	}
	if !result.ValidFor(q) {
		return zero, ErrUnavailable
	}
	return result, nil
}

func (c *client) Catalog(ctx context.Context, subject string) (Catalog, error) {
	input := CatalogRequest{Subject: subject}
	if !input.Valid() {
		return Catalog{}, ErrDenied
	}
	ctx, cancel := context.WithTimeout(ctx, 22*time.Second)
	defer cancel()
	var result Catalog
	if err := call(ctx, c.http, CatalogPath, input, &result, MaxRequest); err != nil {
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
	if err := call(ctx, c.http, CheckPath, input, &result, MaxRequest); err != nil {
		return Result{}, err
	}
	if !result.ValidFor(input) {
		return Result{}, ErrUnavailable
	}
	return result, nil
}

func call(ctx context.Context, transport *http.Client, path string, input, output any, maxRequest int) error {
	switch gateway.PostJSON(ctx, transport, path, input, output, maxRequest, MaxResponse) {
	case http.StatusOK:
		return nil
	case http.StatusForbidden:
		return ErrDenied
	case http.StatusConflict:
		return ErrConflict
	case http.StatusTooManyRequests:
		return ErrBusy
	case http.StatusUnprocessableEntity:
		return ErrInvalid
	default:
		return ErrUnavailable
	}
}
