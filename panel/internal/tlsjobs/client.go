package tlsjobs

import (
	"bytes"
	"context"
	"encoding/json/v2"
	"io"
	"net"
	"net/http"
	"time"

	"golang.org/x/sys/unix"
)

// GatewaySocket is the systemd-owned socket for the admin service.
const GatewaySocket = "/run/lemper-panel-gateway/admin.sock"

// ClientTimeout bounds a single synchronous gateway request.
const ClientTimeout = 25 * time.Second

type client struct{ http *http.Client }

func NewClient() Backend { return newClient(GatewaySocket) }

func newClient(path string) *client {
	dialer := net.Dialer{Timeout: 2 * time.Second}
	transport := &http.Transport{
		DisableKeepAlives: true, DisableCompression: true, MaxResponseHeaderBytes: 4096,
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			conn, err := dialer.DialContext(ctx, "unix", path)
			if err != nil {
				return nil, ErrUnavailable
			}
			uid, ok := UnixPeerUID(conn)
			if !ok || uid != 0 {
				conn.Close()
				return nil, ErrUnavailable
			}
			return conn, nil
		},
	}
	return &client{http: &http.Client{
		Transport: transport, Timeout: ClientTimeout,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}}
}

// UnixPeerUID reads the kernel-supplied identity of a connected Unix peer.
func UnixPeerUID(conn net.Conn) (uint32, bool) {
	peer, ok := conn.(*net.UnixConn)
	if !ok {
		return 0, false
	}
	raw, err := peer.SyscallConn()
	if err != nil {
		return 0, false
	}
	var cred *unix.Ucred
	err = raw.Control(func(fd uintptr) {
		cred, _ = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
	})
	if err != nil || cred == nil {
		return 0, false
	}
	return cred.Uid, true
}

func (c *client) List(ctx context.Context, actor string) ([]Target, error) {
	var targets []Target
	err := c.call(ctx, "/v1/list", map[string]string{"actor": actor}, &targets)
	if err == nil && targets == nil {
		err = ErrUnavailable
	}
	return targets, err
}

func (c *client) Submit(ctx context.Context, submission Submission) (Job, error) {
	var job Job
	err := c.call(ctx, "/v1/submit", submission, &job)
	if err == nil && (job.ID == "" || job.Site != submission.Site || job.Generation != submission.Generation) {
		return Job{}, ErrUnavailable
	}
	return job, err
}

func (c *client) Status(ctx context.Context, actor, id string) (Job, error) {
	var job Job
	err := c.call(ctx, "/v1/status", map[string]string{"actor": actor, "id": id}, &job)
	if err == nil && (job.ID == "" || job.ID != id) {
		return Job{}, ErrUnavailable
	}
	return job, err
}

func (c *client) call(ctx context.Context, endpoint string, input, output any) error {
	body, err := json.Marshal(input)
	if err != nil {
		return ErrUnavailable
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, "http://gateway"+endpoint, bytes.NewReader(body))
	if err != nil {
		return ErrUnavailable
	}
	req.Header.Set("Content-Type", "application/json")
	res, err := c.http.Do(req)
	if err != nil {
		return ErrUnavailable
	}
	defer res.Body.Close()
	switch res.StatusCode {
	case http.StatusOK:
	case http.StatusBadRequest, http.StatusForbidden, http.StatusNotFound:
		return ErrDenied
	case http.StatusConflict:
		return ErrConflict
	case http.StatusTooManyRequests:
		return ErrBusy
	default:
		return ErrUnavailable
	}
	const limit = 2 << 20
	data, err := io.ReadAll(io.LimitReader(res.Body, limit+1))
	if err != nil || len(data) > limit || res.Header.Get("Content-Type") != "application/json" ||
		json.Unmarshal(data, output, json.RejectUnknownMembers(true)) != nil {
		return ErrUnavailable
	}
	return nil
}
