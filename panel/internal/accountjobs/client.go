package accountjobs

import (
	"bytes"
	"context"
	"encoding/json/v2"
	"io"
	"net/http"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

// ClientTimeout leaves room for a response within the default Nginx upstream timeout.
const ClientTimeout = 55 * time.Second
const CatalogTimeout = 22 * time.Second

type client struct{ http *http.Client }

func NewClient() Backend { return newClient(GatewaySocket) }

func newClient(path string) *client {
	return &client{http: gateway.RootClient(path, ClientTimeout, ErrUnavailable)}
}

func (c *client) Catalog(ctx context.Context, actor string) (Catalog, error) {
	input := CatalogRequest{Actor: actor}
	if !input.Valid() {
		return Catalog{}, ErrDenied
	}
	ctx, cancel := context.WithTimeout(ctx, CatalogTimeout)
	defer cancel()
	var result Catalog
	if err := c.call(ctx, "/v1/catalog", input, &result); err != nil {
		return Catalog{}, err
	}
	if !result.ValidFor(actor) {
		return Catalog{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) Apply(ctx context.Context, input Submission) (Result, error) {
	if !input.Valid() {
		return Result{}, ErrConflict
	}
	var result Result
	if err := c.call(ctx, "/v1/apply", input, &result); err != nil {
		return Result{}, err
	}
	if !result.ValidFor(input) {
		return Result{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) call(ctx context.Context, path string, input, output any) error {
	body, err := json.Marshal(input)
	if err != nil || len(body) > MaxRequest {
		return ErrUnavailable
	}
	r, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://gateway"+path, bytes.NewReader(body))
	if err != nil {
		return ErrUnavailable
	}
	r.Header.Set("Content-Type", "application/json")
	w, err := c.http.Do(r)
	if err != nil {
		return ErrUnavailable
	}
	defer w.Body.Close()
	switch w.StatusCode {
	case http.StatusOK:
	case http.StatusForbidden:
		return ErrDenied
	case http.StatusConflict:
		return ErrConflict
	case http.StatusTooManyRequests:
		return ErrBusy
	default:
		return ErrUnavailable
	}
	data, err := io.ReadAll(io.LimitReader(w.Body, MaxResponse+1))
	if err != nil || len(data) > MaxResponse || w.Header.Get("Content-Type") != "application/json" ||
		json.Unmarshal(data, output, json.RejectUnknownMembers(true)) != nil {
		return ErrUnavailable
	}
	return nil
}
