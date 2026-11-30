package appjobs

import (
	"bytes"
	"context"
	"encoding/json/v2"
	"io"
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

func (c *client) Switch(ctx context.Context, input Submission) (Result, error) {
	if !input.Valid() {
		return Result{}, ErrConflict
	}
	var result Result
	if err := c.call(ctx, SwitchPath, input, &result); err != nil {
		return Result{}, err
	}
	if !result.ValidFor(input) {
		return Result{}, ErrUnavailable
	}
	return result, nil
}

func (c *client) call(ctx context.Context, route string, input, output any) error {
	body, err := json.Marshal(input)
	if err != nil || len(body) > MaxRequest {
		return ErrUnavailable
	}
	r, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://gateway"+route, bytes.NewReader(body))
	if err != nil {
		return ErrUnavailable
	}
	r.Header.Set("Content-Type", "application/json")
	res, err := c.http.Do(r)
	if err != nil {
		return ErrUnavailable
	}
	defer res.Body.Close()
	switch res.StatusCode {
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
	types := res.Header.Values("Content-Type")
	if len(types) != 1 || types[0] != "application/json" || len(res.Header.Values("Content-Encoding")) != 0 {
		return ErrUnavailable
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, MaxResponse+1))
	if err != nil || len(data) > MaxResponse || json.Unmarshal(data, output, json.RejectUnknownMembers(true)) != nil {
		return ErrUnavailable
	}
	return nil
}
