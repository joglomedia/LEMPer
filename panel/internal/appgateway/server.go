// Package appgateway serves root app operations over the tenant Unix socket.
package appgateway

import (
	"context"
	"encoding/json/v2"
	"errors"
	"io"
	"mime"
	"net"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/appjobs"
	"github.com/joglomedia/LEMPer/panel/internal/backupjobs"
	"github.com/joglomedia/LEMPer/panel/internal/databasejobs"
	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

func Serve(listener net.Listener) error {
	defer listener.Close()
	if os.Getuid() != 0 || os.Geteuid() != 0 || os.Getgid() != 0 || os.Getegid() != 0 {
		return errors.New("apps gateway requires root")
	}
	uid, ok := gateway.TenantUID(listener, appjobs.GatewaySocket)
	if !ok {
		return errors.New("apps gateway socket is unsafe")
	}
	installation := gateway.ReadInstallation(gateway.InstallationPath)
	if installation == "" {
		return errors.New("apps gateway installation identifier is unavailable")
	}
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer cancel()
	return serve(ctx, listener, uid, commandAdapter{installation: installation})
}

type handler struct {
	lifetime context.Context
	backend  appjobs.Backend
	active   chan struct{}
}

func serve(ctx context.Context, listener net.Listener, uid uint32, backend appjobs.Backend) error {
	err := gateway.ServePeerHTTP(ctx, listener, uid, mutationTimeout+3*time.Second, func(lifetime context.Context) http.Handler {
		return &handler{lifetime: lifetime, backend: backend, active: make(chan struct{}, 1)}
	})
	if err != nil {
		return errors.New("apps gateway listener stopped")
	}
	return nil
}

func (h *handler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	if r.Host != "gateway" || r.URL.IsAbs() || r.URL.RawQuery != "" || r.URL.ForceQuery || r.ProtoMajor != 1 || r.ProtoMinor != 1 {
		w.WriteHeader(http.StatusBadRequest)
		return
	}
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", "POST")
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	var execute func() (any, error)
	maxResponse := appjobs.MaxResponse
	switch r.URL.EscapedPath() {
	case appjobs.CatalogPath:
		var input appjobs.CatalogRequest
		if !gateway.ReadJSON(w, r, &input, appjobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			result, err := h.backend.Catalog(r.Context(), input.Subject)
			if err == nil && !result.Valid() {
				err = appjobs.ErrUnavailable
			}
			return result, err
		}
	case appjobs.SwitchPath:
		var input appjobs.Submission
		if !gateway.ReadJSON(w, r, &input, appjobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			// Once admitted, let the bounded adapter finish verification or
			// rollback even if the browser disconnects.
			result, err := h.backend.Switch(h.lifetime, input)
			if err == nil && !result.ValidFor(input) {
				err = appjobs.ErrUnavailable
			}
			return result, err
		}
	case appjobs.DeployPath:
		var input appjobs.DeployRequest
		if !gateway.ReadJSON(w, r, &input, appjobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		maxResponse = appjobs.MaxDeployResponse
		execute = func() (any, error) {
			result, err := h.backend.Deploy(h.lifetime, input)
			if err == nil && !result.ValidFor(input) {
				err = appjobs.ErrUnavailable
			}
			return result, err
		}
	case databasejobs.CatalogPath:
		backend, ok := h.backend.(databasejobs.Backend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input databasejobs.CatalogRequest
		if !gateway.ReadJSON(w, r, &input, databasejobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		maxResponse = databasejobs.MaxResponse
		execute = func() (any, error) {
			result, err := backend.DatabaseCatalog(r.Context(), input.Subject)
			if err == nil && !result.Valid() {
				err = databasejobs.ErrUnavailable
			}
			return result, err
		}
	case databasejobs.CreatePath:
		backend, ok := h.backend.(databasejobs.Backend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input databasejobs.CreateRequest
		if !gateway.ReadJSON(w, r, &input, databasejobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		maxResponse = databasejobs.MaxResponse
		execute = func() (any, error) {
			// Once admitted, finish the bounded creation or leave a private
			// pending receipt for explicit host recovery.
			result, err := backend.DatabaseCreate(h.lifetime, input)
			if err == nil && !result.ValidFor(input) {
				err = databasejobs.ErrUnavailable
			}
			return result, err
		}
	case databasejobs.RotatePath:
		backend, ok := h.backend.(databasejobs.Backend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input databasejobs.RotateRequest
		if !gateway.ReadJSON(w, r, &input, databasejobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		maxResponse = databasejobs.MaxResponse
		execute = func() (any, error) {
			// Rotation is idempotent through its request receipt. Finish the
			// bounded operation after admission even if the browser disconnects.
			result, err := backend.DatabaseRotate(h.lifetime, input)
			if err == nil && !result.ValidFor(input) {
				err = databasejobs.ErrUnavailable
			}
			return result, err
		}
	case databasejobs.DeletePath:
		backend, ok := h.backend.(databasejobs.Backend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input databasejobs.DeleteRequest
		if !gateway.ReadJSON(w, r, &input, databasejobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		maxResponse = databasejobs.MaxResponse
		execute = func() (any, error) {
			// Deletion records a pending receipt before dropping the schema, so
			// finish reconciliation after admission even if the browser leaves.
			result, err := backend.DatabaseDelete(h.lifetime, input)
			if err == nil && !result.ValidFor(input) {
				err = databasejobs.ErrUnavailable
			}
			return result, err
		}
	case databasejobs.LoginDeletePath:
		backend, ok := h.backend.(databasejobs.Backend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input databasejobs.LoginDeleteRequest
		if !gateway.ReadJSON(w, r, &input, databasejobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		maxResponse = databasejobs.MaxResponse
		execute = func() (any, error) {
			result, err := backend.DatabaseLoginDelete(h.lifetime, input)
			if err == nil && !result.ValidFor(input) {
				err = databasejobs.ErrUnavailable
			}
			return result, err
		}
	case databasejobs.ExportPath:
		backend, ok := h.backend.(databasejobs.Backend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input databasejobs.ExportRequest
		if !gateway.ReadJSON(w, r, &input, databasejobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		maxResponse = databasejobs.MaxResponse
		execute = func() (any, error) {
			// The private receipt makes an interrupted staging export resumable.
			result, err := backend.DatabaseExport(h.lifetime, input)
			if err == nil && !result.ValidFor(input) {
				err = databasejobs.ErrUnavailable
			}
			return result, err
		}
	case databasejobs.DownloadPath:
		backend, ok := h.backend.(databasejobs.DownloadBackend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input databasejobs.DownloadRequest
		if !gateway.ReadJSON(w, r, &input, databasejobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		result, err := backend.DatabaseDownload(r.Context(), input)
		if err != nil {
			writeGatewayError(w, err)
			return
		}
		if !result.ValidForDownload(input) {
			writeGatewayError(w, databasejobs.ErrUnavailable)
			return
		}
		file, err := databasejobs.OpenArchive(result.Staging, result.SHA256, result.Bytes)
		if file != nil {
			defer file.Close()
		}
		if err != nil {
			writeGatewayError(w, databasejobs.ErrUnavailable)
			return
		}
		// Archive transfer may outlive the normal gateway response window.
		if err := http.NewResponseController(w).SetWriteDeadline(time.Now().Add(databasejobs.StreamTimeout + time.Minute)); err != nil &&
			!errors.Is(err, http.ErrNotSupported) {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		w.Header().Set("Content-Type", "application/gzip")
		w.Header().Set("Content-Disposition", mime.FormatMediaType("attachment",
			map[string]string{"filename": result.Database + "-" + result.RequestID + ".sql.gz"}))
		w.Header().Set("Content-Length", strconv.FormatInt(result.Bytes, 10))
		w.WriteHeader(http.StatusOK)
		if _, err := io.CopyN(w, file, result.Bytes); err != nil {
			panic(http.ErrAbortHandler)
		}
		return
	case databasejobs.RestorePath:
		backend, ok := h.backend.(databasejobs.RestoreBackend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input databasejobs.RestoreRequest
		if !gateway.ReadJSON(w, r, &input, databasejobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			// The restore receipt survives a browser disconnect and is safe to replay.
			result, err := backend.DatabaseRestore(h.lifetime, input)
			if err == nil && !result.ValidFor(input) {
				err = databasejobs.ErrUnavailable
			}
			return result, err
		}
	case backupjobs.RestorePath:
		backend, ok := h.backend.(backupjobs.Backend)
		if !ok {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input backupjobs.RestoreRequest
		if !gateway.ReadJSON(w, r, &input, backupjobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		maxResponse = backupjobs.MaxResponse
		execute = func() (any, error) {
			// The adapter records a private pending receipt before restoring, so
			// finish a bounded staging copy even if the browser disconnects.
			result, err := backend.BackupRestore(h.lifetime, input)
			if err == nil && !result.ValidFor(input) {
				err = backupjobs.ErrUnavailable
			}
			return result, err
		}
	default:
		w.WriteHeader(http.StatusNotFound)
		return
	}
	select {
	case h.active <- struct{}{}:
		defer func() { <-h.active }()
	default:
		w.WriteHeader(http.StatusTooManyRequests)
		return
	}
	if r.Context().Err() != nil {
		return
	}
	if r.URL.EscapedPath() == backupjobs.RestorePath {
		// A staging restore may run for minutes; extend only this admitted
		// request beyond the gateway's normal response window.
		if err := http.NewResponseController(w).SetWriteDeadline(time.Now().Add(restoreTimeout + 2*time.Second)); err != nil &&
			!errors.Is(err, http.ErrNotSupported) {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
	}
	result, err := execute()
	if err != nil {
		writeGatewayError(w, err)
		return
	}
	body, err := json.Marshal(result)
	if err != nil || len(body) > maxResponse {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Write(body)
}

func writeGatewayError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, appjobs.ErrDenied), errors.Is(err, databasejobs.ErrDenied),
		errors.Is(err, backupjobs.ErrDenied):
		w.WriteHeader(http.StatusForbidden)
	case errors.Is(err, appjobs.ErrConflict), errors.Is(err, databasejobs.ErrConflict),
		errors.Is(err, backupjobs.ErrConflict):
		w.WriteHeader(http.StatusConflict)
	case errors.Is(err, appjobs.ErrCapacity), errors.Is(err, databasejobs.ErrCapacity),
		errors.Is(err, backupjobs.ErrCapacity):
		w.WriteHeader(http.StatusUnprocessableEntity)
	case errors.Is(err, appjobs.ErrBusy), errors.Is(err, databasejobs.ErrBusy),
		errors.Is(err, backupjobs.ErrBusy):
		w.WriteHeader(http.StatusTooManyRequests)
	default:
		w.WriteHeader(http.StatusServiceUnavailable)
	}
}
