package databasejobs

import (
	"bytes"
	"context"
	"encoding/json/v2"
	"io"
	"net/http"
	"strconv"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

const (
	ClientTimeout  = 55 * time.Second
	CatalogTimeout = 20 * time.Second
	StreamTimeout  = 30 * time.Minute
)

type client struct {
	http   *http.Client
	stream *http.Client
}

func NewClient() Backend {
	return &client{
		http:   gateway.RootClient(GatewaySocket, ClientTimeout, ErrUnavailable),
		stream: gateway.RootClient(GatewaySocket, StreamTimeout, ErrUnavailable),
	}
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

func (c *client) DatabaseRestore(ctx context.Context, input RestoreRequest) (RestoreResult, error) {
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

func (c *client) DownloadDatabaseExport(ctx context.Context, input DownloadRequest) (io.ReadCloser, int64, error) {
	if !input.Valid() {
		return nil, 0, ErrDenied
	}
	body, err := json.Marshal(input)
	if err != nil || len(body) > MaxRequest {
		return nil, 0, ErrDenied
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://gateway"+DownloadPath, bytes.NewReader(body))
	if err != nil {
		return nil, 0, ErrUnavailable
	}
	request.Header.Set("Content-Type", "application/json")
	httpClient := c.stream
	if httpClient == nil {
		httpClient = c.http
	}
	response, err := httpClient.Do(request)
	if err != nil {
		return nil, 0, ErrUnavailable
	}
	if response.StatusCode != http.StatusOK {
		response.Body.Close()
		return nil, 0, statusError(response.StatusCode)
	}
	types := response.Header.Values("Content-Type")
	lengths := response.Header.Values("Content-Length")
	if len(types) != 1 || types[0] != "application/gzip" || len(response.Header.Values("Content-Encoding")) != 0 ||
		len(lengths) != 1 {
		response.Body.Close()
		return nil, 0, ErrUnavailable
	}
	size, err := strconv.ParseInt(lengths[0], 10, 64)
	if err != nil || size <= 0 || size > 9007199254740991 {
		response.Body.Close()
		return nil, 0, ErrUnavailable
	}
	return response.Body, size, nil
}

func (c *client) call(ctx context.Context, route string, input, output any) error {
	return statusError(gateway.PostJSON(ctx, c.http, route, input, output, MaxRequest, MaxResponse))
}

func statusError(status int) error {
	switch status {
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
