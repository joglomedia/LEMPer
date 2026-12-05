// Package dnsgateway serves DNS operations on separate read and edit sockets.
package dnsgateway

import (
	"context"
	"encoding/json/v2"
	"errors"
	"net"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/dnsjobs"
	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

func Serve(listener net.Listener) error {
	return serve(listener, dnsjobs.GatewaySocket)
}

func ServeEdit(listener net.Listener) error {
	return serve(listener, dnsjobs.EditSocket)
}

func serve(listener net.Listener, socket string) error {
	defer listener.Close()
	if os.Getuid() != 0 || os.Geteuid() != 0 || os.Getgid() != 0 || os.Getegid() != 0 {
		return errors.New("DNS gateway requires root")
	}
	uid, ok := gateway.TenantUID(listener, socket)
	if !ok {
		return errors.New("DNS gateway socket is unsafe")
	}
	installation := gateway.ReadInstallation(gateway.InstallationPath)
	if installation == "" {
		return errors.New("DNS gateway installation identifier is unavailable")
	}
	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer cancel()
	timeout := checkTimeout
	if socket == dnsjobs.EditSocket {
		timeout = editTimeout
	}
	err := gateway.ServePeerHTTP(ctx, listener, uid, timeout+5*time.Second, func(lifetime context.Context) http.Handler {
		h := &handler{active: make(chan struct{}, 1), lifetime: lifetime}
		if socket == dnsjobs.EditSocket {
			h.editor = editAdapter{installation}
		} else {
			h.backend = commandAdapter{installation}
		}
		return h
	})
	if err != nil {
		return errors.New("DNS gateway listener stopped")
	}
	return nil
}

type handler struct {
	backend  dnsjobs.Backend
	editor   dnsjobs.EditBackend
	lifetime context.Context
	active   chan struct{}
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
	switch r.URL.EscapedPath() {
	case dnsjobs.CatalogPath:
		if h.backend == nil {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input dnsjobs.CatalogRequest
		if !gateway.ReadJSON(w, r, &input, dnsjobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			c, err := h.backend.Catalog(r.Context(), input.Subject)
			if err == nil && !c.Valid() {
				err = dnsjobs.ErrUnavailable
			}
			return c, err
		}
	case dnsjobs.CheckPath:
		if h.backend == nil {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		var input dnsjobs.CheckRequest
		if !gateway.ReadJSON(w, r, &input, dnsjobs.MaxRequest) || !input.Valid() {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		execute = func() (any, error) {
			result, err := h.backend.Check(r.Context(), input)
			if err == nil && !result.ValidFor(input) {
				err = dnsjobs.ErrUnavailable
			}
			return result, err
		}
	default:
		if h.editor == nil {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		switch r.URL.EscapedPath() {
		case dnsjobs.RecordsPath:
			execute = editOperation(w, r, r.Context(), h.editor.Records)
		case dnsjobs.PreviewPath:
			execute = editOperation(w, r, r.Context(), h.editor.Preview)
		case dnsjobs.ApplyPath:
			// Once admitted, a publication outlives a lost web connection.
			execute = editOperation(w, r, h.lifetime, h.editor.Apply)
		default:
			w.WriteHeader(http.StatusNotFound)
			return
		}
		if execute == nil {
			return
		}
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
	result, err := execute()
	if err != nil {
		switch {
		case errors.Is(err, dnsjobs.ErrDenied):
			w.WriteHeader(http.StatusForbidden)
		case errors.Is(err, dnsjobs.ErrConflict):
			w.WriteHeader(http.StatusConflict)
		case errors.Is(err, dnsjobs.ErrBusy):
			w.WriteHeader(http.StatusTooManyRequests)
		case errors.Is(err, dnsjobs.ErrInvalid):
			w.WriteHeader(http.StatusUnprocessableEntity)
		default:
			w.WriteHeader(http.StatusServiceUnavailable)
		}
		return
	}
	body, err := json.Marshal(result)
	if err != nil || len(body) > dnsjobs.MaxResponse {
		w.WriteHeader(http.StatusServiceUnavailable)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.Write(body)
}

func editOperation[Q interface{ Valid() bool }, R interface{ ValidFor(Q) bool }](w http.ResponseWriter, r *http.Request, ctx context.Context, call func(context.Context, Q) (R, error)) func() (any, error) {
	var q Q
	if !gateway.ReadJSON(w, r, &q, dnsjobs.MaxEditRequest) {
		w.WriteHeader(http.StatusBadRequest)
		return nil
	}
	if !q.Valid() {
		w.WriteHeader(http.StatusUnprocessableEntity)
		return nil
	}
	return func() (any, error) {
		reply, err := call(ctx, q)
		if err == nil && !reply.ValidFor(q) {
			err = dnsjobs.ErrUnavailable
		}
		return reply, err
	}
}
