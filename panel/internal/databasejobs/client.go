package databasejobs

import (
	"context"
	"net/http"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

const (
	ClientTimeout  = 55 * time.Second
	CatalogTimeout = 20 * time.Second
)

type client struct{ http *http.Client }

func NewClient() Backend {
	return &client{http: gateway.RootClient(GatewaySocket, ClientTimeout, ErrUnavailable)}
}

func (c *client) DatabaseCatalog(ctx context.Context, subject string) (Catalog, error) {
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

func (c *client) DatabaseCreate(ctx context.Context, input CreateRequest) (Result, error) {
	if !input.Valid() {
		return Result{}, ErrDenied
	}
	var result Result
	if err := c.call(ctx, CreatePath, input, &result); err != nil {
		return Result{}, err
	}
	if !result.ValidFor(input) {
		return Result{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) DatabaseRotate(ctx context.Context, input RotateRequest) (RotateResult, error) {
	if !input.Valid() {
		return RotateResult{}, ErrDenied
	}
	var result RotateResult
	if err := c.call(ctx, RotatePath, input, &result); err != nil {
		return RotateResult{}, err
	}
	if !result.ValidFor(input) {
		return RotateResult{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) DatabaseDelete(ctx context.Context, input DeleteRequest) (DeleteResult, error) {
	if !input.Valid() {
		return DeleteResult{}, ErrDenied
	}
	var result DeleteResult
	if err := c.call(ctx, DeletePath, input, &result); err != nil {
		return DeleteResult{}, err
	}
	if !result.ValidFor(input) {
		return DeleteResult{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) DatabaseLoginDelete(ctx context.Context, input LoginDeleteRequest) (LoginDeleteResult, error) {
	if !input.Valid() {
		return LoginDeleteResult{}, ErrDenied
	}
	var result LoginDeleteResult
	if err := c.call(ctx, LoginDeletePath, input, &result); err != nil {
		return LoginDeleteResult{}, err
	}
	if !result.ValidFor(input) {
		return LoginDeleteResult{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) DatabaseExport(ctx context.Context, input ExportRequest) (ExportResult, error) {
	if !input.Valid() {
		return ExportResult{}, ErrDenied
	}
	var result ExportResult
	if err := c.call(ctx, ExportPath, input, &result); err != nil {
		return ExportResult{}, err
	}
	if !result.ValidFor(input) {
		return ExportResult{}, ErrUnavailable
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
