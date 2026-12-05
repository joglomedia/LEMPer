package server

import (
	"net/http"
	"net/netip"
	"strconv"
	"sync"
	"time"
)

const (
	submissionWindow = time.Minute
	submissionsPerIP = 8
	submissionsTotal = 64
)

// Reserve capacity before parsing forms or checking sessions. Failed requests
// keep their slot until the window resets. The total cap also bounds memory
// and limits parallel work across different addresses.
type submissionLimiter struct {
	mu      sync.Mutex
	expires time.Time
	total   int
	sources map[netip.Addr]int
}

type submission struct {
	limiter *submissionLimiter
	source  netip.Addr
	expires time.Time
}

func (h *accessHandler) reserve(w http.ResponseWriter, r *http.Request) (submission, bool) {
	l := &h.failures
	source := requestIP(r)
	l.mu.Lock()
	now := time.Now()
	if !now.Before(l.expires) {
		l.expires, l.total, l.sources = now.Add(submissionWindow), 0, make(map[netip.Addr]int)
	}
	if l.total >= submissionsTotal || l.sources[source] >= submissionsPerIP {
		retry := int(l.expires.Sub(now).Round(time.Second).Seconds())
		l.mu.Unlock()
		w.Header().Set("Retry-After", strconv.Itoa(max(1, retry)))
		requestError(w, http.StatusTooManyRequests)
		return submission{}, false
	}
	l.total++
	l.sources[source]++
	reserved := submission{limiter: l, source: source, expires: l.expires}
	l.mu.Unlock()
	return reserved, true
}

func (s submission) succeeded() {
	l := s.limiter
	l.mu.Lock()
	defer l.mu.Unlock()
	if s.expires != l.expires {
		return
	}
	l.total--
	l.sources[s.source]--
	if l.sources[s.source] == 0 {
		delete(l.sources, s.source)
	}
}

func requestIP(r *http.Request) netip.Addr {
	if peer, err := netip.ParseAddrPort(r.RemoteAddr); err == nil {
		return peer.Addr().Unmap().WithZone("")
	}
	// Nginx is the only unprivileged peer with access to the production
	// socket. It connects from an unnamed Unix address and replaces XFF.
	if r.RemoteAddr == "@" || r.RemoteAddr == "" {
		if forwarded := r.Header.Values("X-Forwarded-For"); len(forwarded) == 1 {
			if client, err := netip.ParseAddr(forwarded[0]); err == nil && client.Zone() == "" {
				return client.Unmap()
			}
		}
	}
	return netip.Addr{}
}
