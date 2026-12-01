package cacheworker

import (
	"context"
	"crypto/sha256"
	"errors"
	"io"
	"net"
	"net/http"
	"slices"
	"strconv"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/cachecontract"
)

func warmClient(port uint16) *http.Client {
	endpoint := net.JoinHostPort("127.0.0.1", strconv.Itoa(int(port)))
	dial := net.Dialer{Timeout: 2 * time.Second}
	return &http.Client{
		Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return dial.DialContext(ctx, "tcp4", endpoint)
			},
			DisableCompression:     true,
			MaxResponseHeaderBytes: 16 << 10,
			DisableKeepAlives:      true,
		},
		Timeout:       4 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

func (h hostBackend) verify(ctx context.Context, input cachecontract.Submission) error {
	paths := h.WarmPaths
	if input.Operation == "purge_url" {
		paths = []string{input.Path}
	}
	for _, path := range paths {
		if !h.current() {
			return errRevoked
		}
		origin, err := h.observe(ctx, path, true, "BYPASS")
		if err != nil {
			return err
		}
		fresh, err := h.observe(ctx, path, false, "MISS", "HIT")
		if err != nil || fresh != origin {
			return errors.New("cache response differs from origin")
		}
		hit, err := h.observe(ctx, path, false, "HIT")
		if err != nil || hit != origin {
			return errors.New("fresh response was not cached")
		}
	}
	return nil
}

func (h hostBackend) observe(ctx context.Context, path string, bypass bool, expected ...string) ([32]byte, error) {
	const limit = 2 << 20
	var empty [32]byte
	authority := h.Domain
	if (h.Scheme != "http" || h.Port != 80) && (h.Scheme != "https" || h.Port != 443) {
		authority = net.JoinHostPort(h.Domain, strconv.Itoa(int(h.Port)))
	}
	r, err := http.NewRequestWithContext(ctx, http.MethodGet, h.Scheme+"://"+authority+path, nil)
	if err != nil || r.URL.EscapedPath() != path {
		return empty, errors.New("invalid warm path")
	}
	if bypass {
		r.Header.Set("Cache-Control", "no-cache")
	}
	res, err := h.client.Do(r)
	if err != nil {
		return empty, err
	}
	defer res.Body.Close()
	header := "X-FastCGI-Cache"
	if h.Backend == "proxy" {
		header = "X-Cache-Status"
	}
	status := res.Header.Values(header)
	if res.StatusCode != http.StatusOK || len(status) != 1 || !slices.Contains(expected, status[0]) {
		return empty, errors.New("unexpected cache verification response")
	}
	hash := sha256.New()
	n, err := io.Copy(hash, io.LimitReader(res.Body, limit+1))
	if err != nil || n > limit {
		return empty, errors.New("cache verification body is unavailable or too large")
	}
	return [32]byte(hash.Sum(nil)), nil
}
