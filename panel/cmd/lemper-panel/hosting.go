package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/fileops"
	"github.com/joglomedia/LEMPer/panel/internal/inventory"
	"github.com/joglomedia/LEMPer/panel/internal/server"
)

const transferTimeout = 5 * time.Minute

var revisionID = regexp.MustCompile(`^[a-f0-9]{64}$`)

type hostingBackend struct{}

func withCurrentHosting(subject string, use func(*inventory.Snapshot, *inventory.Dashboard) error) error {
	return withCurrentSnapshot(server.Tenant, subject, func(snapshot *inventory.Snapshot) error {
		data, err := readCompanion(server.Tenant, subject)
		if err != nil {
			return server.ErrHostingUnavailable
		}
		dashboard, err := inventory.ParseDashboard(data, subject)
		if err != nil {
			return server.ErrHostingUnavailable
		}
		return use(snapshot, dashboard)
	})
}

func readBounded(r io.Reader, limit int64) ([]byte, error) {
	data, err := io.ReadAll(io.LimitReader(r, limit+1))
	if err != nil || int64(len(data)) > limit {
		return nil, server.ErrHostingUnavailable
	}
	return data, nil
}

func (hostingBackend) Sites(subject string) ([]server.Site, *server.Quota, error) {
	var sites []server.Site
	var quota *server.Quota
	err := withCurrentHosting(subject, func(snapshot *inventory.Snapshot, dashboard *inventory.Dashboard) error {
		sites, quota = visibleSites(snapshot, dashboard)
		return nil
	})
	if err != nil {
		return nil, nil, err
	}
	return sites, quota, nil
}

func visibleSites(snapshot *inventory.Snapshot, dashboard *inventory.Dashboard) ([]server.Site, *server.Quota) {
	status, grants, ok := snapshot.List(dashboard.Subject, "hosting")
	if !ok {
		return nil, nil
	}
	var quota *server.Quota
	if q := dashboard.Quota; status == "available" && q != nil {
		quota = &server.Quota{DiskUsedKiB: q.DiskUsedKiB, DiskLimitKiB: q.DiskLimitKiB, InodesUsed: q.InodesUsed, InodesLimit: q.InodesLimit}
	}
	var sites []server.Site
	for _, grant := range grants {
		list, download := slices.Contains(grant.Actions, "files.list"), slices.Contains(grant.Actions, "files.download")
		if grant.Kind == "directory" {
			sites = append(sites, server.Site{ID: grant.ID, Name: grant.Name, Directory: true,
				Generation: grant.Generation, List: list, Download: download})
			continue
		}
		if grant.Kind != "site" || !slices.Contains(grant.Actions, "site.read") {
			continue
		}
		details, ok := dashboard.Sites[grant.ID]
		if !ok || details.Generation != grant.Generation {
			continue
		}
		site := server.Site{ID: grant.ID, Name: grant.Name, Runtime: details.Runtime,
			Generation: grant.Generation, List: list, Download: download,
			Write: list && download && slices.Contains(grant.Actions, "files.write")}
		if slices.Contains(grant.Actions, "site.database.read") {
			site.ReadDatabase = true
			site.Database = details.Database
		}
		if slices.Contains(grant.Actions, "site.backup.read") {
			site.ReadBackup = true
			site.Backup = details.Backup
		}
		if slices.Contains(grant.Actions, "site.backup.restore") && slices.Contains(grant.Actions, "site.backup.read") {
			site.RestoreBackup = true
		}
		sites = append(sites, site)
	}
	return sites, quota
}

func workerResponse(ctx context.Context, method, subject, site string, generation int32, change fileops.Change, body io.Reader) (*http.Response, error) {
	action := "files.write"
	expectedStatus := http.StatusNoContent
	switch change.Operation {
	case "list", "download":
		action = "files." + change.Operation
		expectedStatus = http.StatusOK
	case "edit", "trash-list":
		expectedStatus = http.StatusOK
	case "upload", "mkdir", "move", "save", "trash", "restore":
		if method != http.MethodPost {
			return nil, fileops.ErrInvalid
		}
	default:
		return nil, fileops.ErrInvalid
	}
	if expectedStatus == http.StatusOK && method != http.MethodHead && method != http.MethodGet {
		return nil, fileops.ErrInvalid
	}
	var socket string
	err := withCurrentHosting(subject, func(snapshot *inventory.Snapshot, dashboard *inventory.Dashboard) error {
		grant, ok := snapshot.Resolve(subject, "hosting", site, action, generation)
		if !ok {
			return errDenied
		}
		switch grant.Kind {
		case "directory":
			if action != "files.list" && action != "files.download" {
				return errDenied
			}
		case "site":
			if dashboard.Sites[site].Generation != generation {
				return errDenied
			}
		default:
			return errDenied
		}
		if action == "files.write" && (!slices.Contains(grant.Actions, "site.read") ||
			!slices.Contains(grant.Actions, "files.list") || !slices.Contains(grant.Actions, "files.download")) {
			return errDenied
		}
		// Only the protected publisher supplies the worker login.
		socket = "/run/lemper-panel-workers/" + dashboard.Login + ".sock"
		return nil
	})
	if err != nil {
		return nil, err
	}
	query := url.Values{"subject": {subject}, "site": {site}, "generation": {strconv.FormatInt(int64(generation), 10)}, "path": {change.Path}}
	req, err := http.NewRequestWithContext(ctx, method, "http://worker/"+change.Operation+"?"+query.Encode(), body)
	if err != nil {
		return nil, errDenied
	}
	if change.Destination != "" {
		req.Header.Set("X-Lemper-Destination", url.QueryEscape(change.Destination))
	}
	if change.Revision != "" {
		req.Header.Set("X-Lemper-Revision", change.Revision)
	}
	if change.Item != "" {
		req.Header.Set("X-Lemper-Item", change.Item)
	}
	dialer := net.Dialer{Timeout: 3 * time.Second}
	client := http.Client{Timeout: transferTimeout, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Transport: &http.Transport{DisableKeepAlives: true, DisableCompression: true, ResponseHeaderTimeout: 10 * time.Second,
			MaxResponseHeaderBytes: 8 << 10, DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return dialer.DialContext(ctx, "unix", socket)
			}}}
	res, err := client.Do(req)
	if err != nil {
		// An interrupted multipart reader must abort the worker upload. Preserve a
		// validation error from that reader without relaying transport diagnostics.
		for _, known := range []error{fileops.ErrInvalid, fileops.ErrTooLarge, errDenied} {
			if errors.Is(err, known) {
				return nil, known
			}
		}
		return nil, server.ErrHostingUnavailable
	}
	if res.StatusCode != expectedStatus {
		res.Body.Close()
		return nil, workerStatusError(res.StatusCode)
	}
	return res, nil
}

func workerStatusError(status int) error {
	switch status {
	case http.StatusBadRequest, http.StatusUnprocessableEntity:
		return fileops.ErrInvalid
	case http.StatusForbidden, http.StatusNotFound:
		return errDenied
	case http.StatusConflict:
		return fileops.ErrConflict
	case http.StatusRequestEntityTooLarge:
		return fileops.ErrTooLarge
	case http.StatusTooManyRequests:
		return fileops.ErrBusy
	case http.StatusInsufficientStorage:
		return fileops.ErrQuota
	default:
		return server.ErrHostingUnavailable
	}
}

func (hostingBackend) Files(ctx context.Context, subject, site string, generation int32, path string) (server.Listing, error) {
	res, err := workerResponse(ctx, http.MethodGet, subject, site, generation, fileops.Change{Operation: "list", Path: path}, nil)
	if err != nil {
		return server.Listing{}, err
	}
	defer res.Body.Close()
	var listing server.Listing
	if decodeWorkerJSON(res.Body, 2<<20, &listing) != nil || listing.Entries == nil {
		return server.Listing{}, server.ErrHostingUnavailable
	}
	return listing, nil
}

func decodeWorkerJSON(r io.Reader, limit int64, dest any) error {
	data, err := readBounded(r, limit)
	if err != nil || !json.Valid(data) {
		return server.ErrHostingUnavailable
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if dec.Decode(dest) != nil {
		return server.ErrHostingUnavailable
	}
	return nil
}

func (hostingBackend) Download(ctx context.Context, subject, site string, generation int32, path string, head bool) (io.ReadCloser, int64, error) {
	method := http.MethodGet
	if head {
		method = http.MethodHead
	}
	res, err := workerResponse(ctx, method, subject, site, generation, fileops.Change{Operation: "download", Path: path}, nil)
	if err != nil {
		return nil, 0, err
	}
	if res.ContentLength < 0 {
		res.Body.Close()
		return nil, 0, server.ErrHostingUnavailable
	}
	return res.Body, res.ContentLength, nil
}

func (hostingBackend) Edit(ctx context.Context, subject, site string, generation int32, path string) (fileops.Editor, error) {
	res, err := workerResponse(ctx, http.MethodGet, subject, site, generation, fileops.Change{Operation: "edit", Path: path}, nil)
	if err != nil {
		return fileops.Editor{}, err
	}
	defer res.Body.Close()
	var editor fileops.Editor
	// JSON can escape a single character as six bytes.
	if decodeWorkerJSON(res.Body, 6*fileops.MaxEditBytes+256, &editor) != nil ||
		len(editor.Text) > fileops.MaxEditBytes || !revisionID.MatchString(editor.Revision) {
		return fileops.Editor{}, server.ErrHostingUnavailable
	}
	return editor, nil
}

func (hostingBackend) Trash(ctx context.Context, subject, site string, generation int32) ([]fileops.TrashEntry, error) {
	res, err := workerResponse(ctx, http.MethodGet, subject, site, generation, fileops.Change{Operation: "trash-list"}, nil)
	if err != nil {
		return nil, err
	}
	defer res.Body.Close()
	var entries []fileops.TrashEntry
	const maxTrashJSON = fileops.MaxTrashItems * (4095*6 + 128)
	if decodeWorkerJSON(res.Body, maxTrashJSON, &entries) != nil || entries == nil || len(entries) > fileops.MaxTrashItems {
		return nil, server.ErrHostingUnavailable
	}
	return entries, nil
}

func (hostingBackend) Mutate(ctx context.Context, subject, site string, generation int32, change fileops.Change, body io.Reader) error {
	res, err := workerResponse(ctx, http.MethodPost, subject, site, generation, change, body)
	if err != nil {
		return err
	}
	res.Body.Close()
	return nil
}
