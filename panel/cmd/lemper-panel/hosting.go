package main

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/server"
)

const transferTimeout = 5 * time.Minute

type hostingBackend struct{}

type hostingView struct {
	snapshot  *inventory.Snapshot
	dashboard *inventory.Dashboard
}

func currentHosting(subject string) (*hostingView, error) {
	var view hostingView
	err := withCurrentSnapshot(server.Tenant, subject, func(snapshot *inventory.Snapshot) error {
		data, err := readCompanion(server.Tenant, subject)
		if err != nil {
			return server.ErrHostingUnavailable
		}
		view.dashboard, err = inventory.ParseDashboard(data, subject)
		if err != nil {
			return server.ErrHostingUnavailable
		}
		view.snapshot = snapshot
		return nil
	})
	if err != nil {
		return nil, err
	}
	return &view, nil
}

func readBounded(r io.Reader, limit int64) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil || int64(len(data)) > limit {
		return nil, server.ErrHostingUnavailable
	}
	return data, nil
}

func (hostingBackend) Sites(subject string) ([]server.Site, *server.Quota, error) {
	view, err := currentHosting(subject)
	if err != nil {
		return nil, nil, err
	}
	status, grants, ok := view.snapshot.List(subject, "hosting")
	if !ok {
		return nil, nil, errDenied
	}
	var quota *server.Quota
	if q := view.dashboard.Quota; status == "available" && q != nil {
		quota = &server.Quota{DiskUsedKiB: q.DiskUsedKiB, DiskLimitKiB: q.DiskLimitKiB, InodesUsed: q.InodesUsed, InodesLimit: q.InodesLimit}
	}
	var sites []server.Site
	for _, grant := range grants {
		if grant.Kind != "site" || !slices.Contains(grant.Actions, "site.read") {
			continue
		}
		details, ok := view.dashboard.Sites[grant.ID]
		if !ok || details.Generation != grant.Generation {
			continue
		}
		sites = append(sites, server.Site{ID: grant.ID, Name: grant.Name, Runtime: details.Runtime,
			Generation: grant.Generation, List: slices.Contains(grant.Actions, "files.list"),
			Download: slices.Contains(grant.Actions, "files.download")})
	}
	return sites, quota, nil
}

func workerResponse(ctx context.Context, method, subject, site string, generation int32, path, operation string) (*http.Response, error) {
	view, err := currentHosting(subject)
	if err != nil {
		return nil, err
	}
	grant, ok := view.snapshot.Resolve(subject, "hosting", site, "files."+operation, generation)
	if !ok || grant.Kind != "site" || view.dashboard.Sites[site].Generation != generation {
		return nil, errDenied
	}
	// The login is supplied by the protected publisher. Never dial a path or
	// forward cookies, Host or other headers supplied by the browser.
	socket := "/run/lemper-panel-workers/" + view.dashboard.Login + ".sock"
	query := url.Values{"subject": {subject}, "site": {site}, "generation": {strconv.FormatInt(int64(generation), 10)}, "path": {path}}
	req, err := http.NewRequestWithContext(ctx, method, "http://worker/"+operation+"?"+query.Encode(), nil)
	if err != nil {
		return nil, errDenied
	}
	dialer := net.Dialer{Timeout: 3 * time.Second}
	client := http.Client{Timeout: transferTimeout, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Transport: &http.Transport{DisableKeepAlives: true, DisableCompression: true, ResponseHeaderTimeout: 10 * time.Second,
			MaxResponseHeaderBytes: 8 << 10, DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return dialer.DialContext(ctx, "unix", socket)
			}}}
	res, err := client.Do(req)
	if err != nil {
		return nil, server.ErrHostingUnavailable
	}
	if res.StatusCode != http.StatusOK {
		res.Body.Close()
		if res.StatusCode >= 500 {
			return nil, server.ErrHostingUnavailable
		}
		return nil, errDenied
	}
	return res, nil
}

func (hostingBackend) Files(ctx context.Context, subject, site string, generation int32, path string) (server.Listing, error) {
	res, err := workerResponse(ctx, http.MethodGet, subject, site, generation, path, "list")
	if err != nil {
		return server.Listing{}, err
	}
	defer res.Body.Close()
	data, err := readBounded(res.Body, 2<<20)
	var listing server.Listing
	if err != nil || !json.Valid(data) {
		return server.Listing{}, server.ErrHostingUnavailable
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if dec.Decode(&listing) != nil || listing.Entries == nil {
		return server.Listing{}, server.ErrHostingUnavailable
	}
	return listing, nil
}

func (hostingBackend) Download(ctx context.Context, subject, site string, generation int32, path string, head bool) (io.ReadCloser, int64, error) {
	method := http.MethodGet
	if head {
		method = http.MethodHead
	}
	res, err := workerResponse(ctx, method, subject, site, generation, path, "download")
	if err != nil {
		return nil, 0, err
	}
	if res.ContentLength < 0 {
		res.Body.Close()
		return nil, 0, server.ErrHostingUnavailable
	}
	return res.Body, res.ContentLength, nil
}
