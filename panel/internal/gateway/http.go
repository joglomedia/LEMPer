package gateway

import (
	"bytes"
	"context"
	"encoding/json/v2"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"net/http/httptrace"
	"time"
)

// PostJSON returns the gateway status. Malformed replies and transport failures
// become service unavailable, without including remote diagnostics.
func PostJSON(ctx context.Context, client *http.Client, route string, input, output any, maxRequest, maxResponse int) int {
	body, err := json.Marshal(input)
	if err != nil || len(body) > maxRequest {
		return http.StatusServiceUnavailable
	}
	r, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://gateway"+route, bytes.NewReader(body))
	if err != nil {
		return http.StatusServiceUnavailable
	}
	r.Header.Set("Content-Type", "application/json")
	if trace := httptrace.ContextClientTrace(ctx); trace != nil && trace.Got1xxResponse != nil {
		r.Header.Set("X-Lemper-Progress", "1")
	}
	res, err := client.Do(r)
	if err != nil {
		return http.StatusServiceUnavailable
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return res.StatusCode
	}
	types := res.Header.Values("Content-Type")
	if len(types) != 1 || types[0] != "application/json" || len(res.Header.Values("Content-Encoding")) != 0 {
		return http.StatusServiceUnavailable
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, int64(maxResponse)+1))
	if err != nil || len(data) > maxResponse || json.Unmarshal(data, output, json.RejectUnknownMembers(true)) != nil {
		return http.StatusServiceUnavailable
	}
	return http.StatusOK
}

// ReadJSON accepts a length-delimited, unencoded JSON body with known fields.
func ReadJSON(w http.ResponseWriter, r *http.Request, output any, maxRequest int64) bool {
	types := r.Header.Values("Content-Type")
	if r.ContentLength <= 0 || r.ContentLength > maxRequest || len(r.TransferEncoding) != 0 ||
		len(types) != 1 || types[0] != "application/json" || len(r.Header.Values("Content-Encoding")) != 0 {
		return false
	}
	data, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxRequest))
	return err == nil && int64(len(data)) == r.ContentLength && json.Unmarshal(data, output, json.RejectUnknownMembers(true)) == nil
}

// ServePeerHTTP authenticates Unix peers before accepting HTTP requests. The
// handler can use its service context to finish admitted writes on disconnect.
func ServePeerHTTP(ctx context.Context, listener net.Listener, uid uint32, timeout time.Duration, handler func(context.Context) http.Handler) error {
	lifetime, cancel := context.WithCancel(ctx)
	defer cancel()
	peer := NewPeerListener(listener, uid)
	serv := &http.Server{
		Handler: handler(lifetime), ReadHeaderTimeout: 2 * time.Second, ReadTimeout: 4 * time.Second,
		WriteTimeout: timeout, MaxHeaderBytes: 4 << 10,
		ErrorLog: log.New(io.Discard, "", 0), ConnState: peer.ConnState,
		BaseContext: func(net.Listener) context.Context { return lifetime },
	}
	serv.SetKeepAlivesEnabled(false)
	stopped := make(chan struct{})
	go func() {
		defer close(stopped)
		<-lifetime.Done()
		drain, stop := context.WithTimeout(context.Background(), 3*time.Second)
		defer stop()
		if serv.Shutdown(drain) != nil {
			serv.Close()
		}
	}()
	err := serv.Serve(peer)
	cancel()
	<-stopped
	if !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}
