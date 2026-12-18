package appgateway

import (
	"context"
	"encoding/json/v2"
	"fmt"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/appjobs"
	"github.com/joglomedia/LEMPer/panel/internal/backupjobs"
	"github.com/joglomedia/LEMPer/panel/internal/databasejobs"
)

const validCatalog = `{"subject":"tenant-one"}`

var validSwitch = `{"subject":"tenant-one","app":"desk","generation":2,"runtime":"php@8.4","revision":"` + strings.Repeat("a", 64) + `","request_id":"` + strings.Repeat("b", 32) + `"}`

type stubAdapter struct {
	catalog   func(context.Context, string) (appjobs.Catalog, error)
	switchApp func(context.Context, appjobs.Submission) (appjobs.Result, error)
	deploy    func(context.Context, appjobs.DeployRequest) (appjobs.DeployResult, error)
}

type databaseStub struct {
	stubAdapter
	databaseCatalog     func(context.Context, string) (databasejobs.Catalog, error)
	databaseCreate      func(context.Context, databasejobs.CreateRequest) (databasejobs.Result, error)
	databaseRotate      func(context.Context, databasejobs.RotateRequest) (databasejobs.RotateResult, error)
	databaseDelete      func(context.Context, databasejobs.DeleteRequest) (databasejobs.DeleteResult, error)
	databaseLoginDelete func(context.Context, databasejobs.LoginDeleteRequest) (databasejobs.LoginDeleteResult, error)
	databaseExport      func(context.Context, databasejobs.ExportRequest) (databasejobs.ExportResult, error)
	databaseDownload    func(context.Context, databasejobs.DownloadRequest) (databasejobs.ExportResult, error)
	databaseRestore     func(context.Context, databasejobs.RestoreRequest) (databasejobs.RestoreResult, error)
	backupRestore       func(context.Context, backupjobs.RestoreRequest) (backupjobs.RestoreResult, error)
}

func (a databaseStub) DatabaseCatalog(ctx context.Context, subject string) (databasejobs.Catalog, error) {
	return a.databaseCatalog(ctx, subject)
}

func (a databaseStub) DatabaseCreate(ctx context.Context, input databasejobs.CreateRequest) (databasejobs.Result, error) {
	return a.databaseCreate(ctx, input)
}

func (a databaseStub) DatabaseRotate(ctx context.Context, input databasejobs.RotateRequest) (databasejobs.RotateResult, error) {
	return a.databaseRotate(ctx, input)
}

func (a databaseStub) DatabaseDelete(ctx context.Context, input databasejobs.DeleteRequest) (databasejobs.DeleteResult, error) {
	return a.databaseDelete(ctx, input)
}

func (a databaseStub) DatabaseLoginDelete(ctx context.Context, input databasejobs.LoginDeleteRequest) (databasejobs.LoginDeleteResult, error) {
	return a.databaseLoginDelete(ctx, input)
}

func (a databaseStub) DatabaseExport(ctx context.Context, input databasejobs.ExportRequest) (databasejobs.ExportResult, error) {
	return a.databaseExport(ctx, input)
}

func (a databaseStub) DatabaseDownload(ctx context.Context, input databasejobs.DownloadRequest) (databasejobs.ExportResult, error) {
	return a.databaseDownload(ctx, input)
}

func (a databaseStub) DatabaseRestore(ctx context.Context, input databasejobs.RestoreRequest) (databasejobs.RestoreResult, error) {
	return a.databaseRestore(ctx, input)
}

func (a databaseStub) BackupRestore(ctx context.Context, input backupjobs.RestoreRequest) (backupjobs.RestoreResult, error) {
	return a.backupRestore(ctx, input)
}

func (a stubAdapter) Catalog(ctx context.Context, subject string) (appjobs.Catalog, error) {
	return a.catalog(ctx, subject)
}

func (a stubAdapter) Switch(ctx context.Context, input appjobs.Submission) (appjobs.Result, error) {
	return a.switchApp(ctx, input)
}

func (a stubAdapter) Deploy(ctx context.Context, input appjobs.DeployRequest) (appjobs.DeployResult, error) {
	return a.deploy(ctx, input)
}

func gatewayRequest(h http.Handler, ctx context.Context, path, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequestWithContext(ctx, http.MethodPost, path, strings.NewReader(body))
	r.Host = "gateway"
	r.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

func TestAppsGatewayStrictProtocol(t *testing.T) {
	calls := 0
	h := &handler{lifetime: t.Context(), active: make(chan struct{}, 1), backend: stubAdapter{
		catalog: func(_ context.Context, subject string) (appjobs.Catalog, error) {
			calls++
			if subject != "tenant-one" {
				t.Error("catalog used wrong subject")
			}
			return appjobs.Catalog{Resources: []appjobs.Resource{}}, nil
		},
		switchApp: func(_ context.Context, s appjobs.Submission) (appjobs.Result, error) {
			calls++
			return appjobs.Result{App: s.App, Runtime: s.Runtime, State: "applied"}, nil
		},
	}}
	for _, test := range []struct {
		path, body string
		status     int
	}{
		{appjobs.CatalogPath + "?", validCatalog, 400},
		{"/v1/%63atalog", validCatalog, 404},
		{"/v1/apply", validSwitch, 404},
		{appjobs.CatalogPath, `{"subject":"tenant-one","actor":"operator"}`, 400},
		{appjobs.CatalogPath, `{"subject":"tenant-one","subject":"other"}`, 400},
		{appjobs.CatalogPath, `{"Subject":"tenant-one"}`, 400},
		{appjobs.CatalogPath, `{"subject":null}`, 400},
		{appjobs.CatalogPath, validCatalog + `{}`, 400},
		{appjobs.CatalogPath, validCatalog + strings.Repeat(" ", appjobs.MaxRequest), 400},
		{databasejobs.CatalogPath, validCatalog, 404},
		{databasejobs.CreatePath, validCatalog, 404},
		{databasejobs.RotatePath, validCatalog, 404},
		{databasejobs.DeletePath, validCatalog, 404},
		{databasejobs.LoginDeletePath, validCatalog, 404},
		{databasejobs.ExportPath, validCatalog, 404},
		{databasejobs.DownloadPath, validCatalog, 404},
		{backupjobs.RestorePath, validCatalog, 404},
		{appjobs.SwitchPath, strings.Replace(validSwitch, `"generation":2`, `"generation":"2"`, 1), 400},
		{appjobs.SwitchPath, strings.Replace(validSwitch, `"generation":2`, `"generation":2.0`, 1), 400},
		{appjobs.SwitchPath, strings.Replace(validSwitch, `"generation":2`, `"generation":2e0`, 1), 400},
		{appjobs.SwitchPath, strings.Replace(validSwitch, `"generation":2`, `"generation":0`, 1), 400},
		{appjobs.SwitchPath, strings.Replace(validSwitch, `"generation":2`, `"generation":2147483648`, 1), 400},
		{appjobs.SwitchPath, strings.Replace(validSwitch, `"generation":2,`, `"socket":"/run/private.sock",`, 1), 400},
		{appjobs.SwitchPath, strings.Replace(validSwitch, "php@8.4", "php@8.1", 1), 400},
		{appjobs.SwitchPath, strings.Replace(validSwitch, `"app":"desk"`, `"app":"shared.test/desk"`, 1), 400},
		{appjobs.CatalogPath, validCatalog, 200},
		{appjobs.SwitchPath, validSwitch, 200},
	} {
		if got := gatewayRequest(h, t.Context(), test.path, test.body); got.Code != test.status {
			t.Errorf("request to %s has status %d, want %d", test.path, got.Code, test.status)
		}
	}
	if calls != 2 {
		t.Fatalf("adapter called %d times, want 2", calls)
	}
}

func TestBackupGatewayContract(t *testing.T) {
	request := backupjobs.RestoreRequest{Subject: "tenant-one", Site: "site-one", Generation: 2,
		RequestID: strings.Repeat("a", 32), Snapshot: strings.Repeat("b", 64)}
	validRestore, err := json.Marshal(request)
	if err != nil {
		t.Fatal(err)
	}
	receipt := backupjobs.RestoreResult{Site: request.Site, Domain: "shared.test", RequestID: request.RequestID,
		State: "applied", Snapshot: request.Snapshot, BackedUpAt: 1700000000, VerifiedAt: 1700000010,
		Files: 4, Bytes: 8192, Staging: strings.Repeat("c", 64) + "/" + request.RequestID}
	lifetime, cancel := context.WithCancel(t.Context())
	defer cancel()
	calls := 0
	var failure error
	h := &handler{lifetime: lifetime, active: make(chan struct{}, 1), backend: databaseStub{
		backupRestore: func(ctx context.Context, input backupjobs.RestoreRequest) (backupjobs.RestoreResult, error) {
			calls++
			if ctx != lifetime || input != request {
				t.Fatal("restore lost the reviewed request or gateway lifetime")
			}
			return receipt, failure
		},
	}}
	if w := gatewayRequest(h, t.Context(), backupjobs.RestorePath, string(validRestore)); w.Code != 200 ||
		!strings.Contains(w.Body.String(), `"staging":"`+receipt.Staging+`"`) {
		t.Fatalf("restore response %d: %s", w.Code, w.Body.String())
	}
	for _, invalid := range []string{
		strings.Replace(string(validRestore), `"subject":"tenant-one"`, `"Subject":"tenant-one"`, 1),
		strings.Replace(string(validRestore), `"site":"site-one"`, `"site":"../site"`, 1),
		strings.Replace(string(validRestore), `"generation":2`, `"generation":0`, 1),
		strings.Replace(string(validRestore), `,"snapshot":"`+request.Snapshot+`"`, ``, 1),
		strings.Replace(string(validRestore), `"snapshot":"`+request.Snapshot+`"`, `"snapshot":"short"`, 1),
		strings.Replace(string(validRestore), `"snapshot":"`+request.Snapshot+`"`, `"snapshot":"`+strings.Repeat("B", 64)+`"`, 1),
		strings.Replace(string(validRestore), `"request_id":`, `"root":"/private","request_id":`, 1),
		string(validRestore) + strings.Repeat(" ", backupjobs.MaxRequest),
	} {
		if w := gatewayRequest(h, t.Context(), backupjobs.RestorePath, invalid); w.Code != http.StatusBadRequest {
			t.Fatalf("invalid restore request returned %d", w.Code)
		}
	}
	if calls != 1 {
		t.Fatalf("adapter called %d times, want 1", calls)
	}
	for _, tc := range []struct {
		failure error
		status  int
	}{
		{backupjobs.ErrDenied, 403}, {backupjobs.ErrConflict, 409},
		{backupjobs.ErrCapacity, 422}, {backupjobs.ErrBusy, 429},
		{backupjobs.ErrUnavailable, 503},
	} {
		failure = tc.failure
		if w := gatewayRequest(h, t.Context(), backupjobs.RestorePath, string(validRestore)); w.Code != tc.status {
			t.Errorf("restore %v status %d, want %d", tc.failure, w.Code, tc.status)
		}
	}
}

func TestDatabaseGatewayContract(t *testing.T) {
	request := databasejobs.CreateRequest{Subject: "tenant-one", Site: "site-one", Generation: 2,
		RequestID: strings.Repeat("a", 32), Database: "app_db", Login: "app.user"}
	validCreate, err := json.Marshal(request)
	if err != nil {
		t.Fatal(err)
	}
	rotate := databasejobs.RotateRequest{Subject: "tenant-one", Site: "site-one", Generation: 2,
		RequestID: strings.Repeat("c", 32), Login: "app.user"}
	validRotate, err := json.Marshal(rotate)
	if err != nil {
		t.Fatal(err)
	}
	deletion := databasejobs.DeleteRequest{Subject: "tenant-one", Site: "site-one", Generation: 2,
		RequestID: strings.Repeat("d", 32), Database: "app_db"}
	validDelete, err := json.Marshal(deletion)
	if err != nil {
		t.Fatal(err)
	}
	loginDeletion := databasejobs.LoginDeleteRequest{Subject: "tenant-one", Site: "site-one", Generation: 2,
		RequestID: strings.Repeat("e", 32), Login: "app.user"}
	validLoginDelete, err := json.Marshal(loginDeletion)
	if err != nil {
		t.Fatal(err)
	}
	export := databasejobs.ExportRequest{Subject: "tenant-one", Site: "site-one", Generation: 2,
		RequestID: strings.Repeat("f", 32), Database: "app_db"}
	validExport, err := json.Marshal(export)
	if err != nil {
		t.Fatal(err)
	}
	restore := databasejobs.RestoreRequest{Subject: "tenant-one", Site: "site-one", Generation: 2,
		RequestID: strings.Repeat("1", 32), SourceRequestID: export.RequestID, Database: "app_db"}
	validRestore, err := json.Marshal(restore)
	if err != nil {
		t.Fatal(err)
	}
	catalog := databasejobs.Catalog{Sites: []databasejobs.Site{{ID: "site-one", Name: "shared.test", Generation: 2}},
		RotateSites:      []databasejobs.Site{{ID: "site-one", Name: "shared.test", Generation: 2}},
		DeleteSites:      []databasejobs.Site{{ID: "site-one", Name: "shared.test", Generation: 2}},
		LoginDeleteSites: []databasejobs.Site{{ID: "site-one", Name: "shared.test", Generation: 2}},
		ExportSites:      []databasejobs.Site{{ID: "site-one", Name: "shared.test", Generation: 2}},
		RestoreSites:     []databasejobs.Site{{ID: "site-one", Name: "shared.test", Generation: 2}},
		RecoveryPoints:   []databasejobs.RecoveryPoint{},
		Resources:        []databasejobs.Resource{{Kind: "database", Name: "app_db", State: "active"}}}
	receipt := databasejobs.Result{Database: request.Database, Login: request.Login, RequestID: request.RequestID,
		State: "applied", Password: strings.Repeat("x", 32)}
	rotated := databasejobs.RotateResult{Login: rotate.Login, RequestID: rotate.RequestID,
		State: "applied", Password: strings.Repeat("y", 32)}
	deleted := databasejobs.DeleteResult{Database: deletion.Database, RequestID: deletion.RequestID, State: "applied"}
	loginDeleted := databasejobs.LoginDeleteResult{Login: loginDeletion.Login, RequestID: loginDeletion.RequestID,
		State: "applied"}
	exported := databasejobs.ExportResult{Database: export.Database, RequestID: export.RequestID,
		State: "applied", Staging: strings.Repeat("a", 64) + "/" + export.RequestID + "/database.sql.gz",
		SHA256: strings.Repeat("b", 64), Bytes: 2048}
	restored := databasejobs.RestoreResult{Database: restore.Database, RequestID: restore.RequestID,
		SourceRequestID: restore.SourceRequestID, Target: "lemper_restore_" + restore.RequestID,
		State: "applied", Tables: 3, Bytes: 2048}
	lifetime, cancel := context.WithCancel(t.Context())
	defer cancel()
	calls := 0
	var catalogFailure, createFailure, rotateFailure, deleteFailure, loginDeleteFailure, exportFailure, restoreFailure error
	h := &handler{lifetime: lifetime, active: make(chan struct{}, 1), backend: databaseStub{
		databaseCatalog: func(ctx context.Context, subject string) (databasejobs.Catalog, error) {
			calls++
			if ctx.Err() != nil || subject != "tenant-one" {
				t.Error("catalog lost its request context or subject")
			}
			return catalog, catalogFailure
		},
		databaseCreate: func(ctx context.Context, input databasejobs.CreateRequest) (databasejobs.Result, error) {
			calls++
			if ctx != lifetime || input != request {
				t.Fatal("create lost the reviewed request or gateway lifetime")
			}
			return receipt, createFailure
		},
		databaseRotate: func(ctx context.Context, input databasejobs.RotateRequest) (databasejobs.RotateResult, error) {
			calls++
			if ctx != lifetime || input != rotate {
				t.Fatal("rotate lost the reviewed request or gateway lifetime")
			}
			return rotated, rotateFailure
		},
		databaseDelete: func(ctx context.Context, input databasejobs.DeleteRequest) (databasejobs.DeleteResult, error) {
			calls++
			if ctx != lifetime || input != deletion {
				t.Fatal("delete lost the reviewed request or gateway lifetime")
			}
			return deleted, deleteFailure
		},
		databaseLoginDelete: func(ctx context.Context, input databasejobs.LoginDeleteRequest) (databasejobs.LoginDeleteResult, error) {
			calls++
			if ctx != lifetime || input != loginDeletion {
				t.Fatal("login delete lost the reviewed request or gateway lifetime")
			}
			return loginDeleted, loginDeleteFailure
		},
		databaseExport: func(ctx context.Context, input databasejobs.ExportRequest) (databasejobs.ExportResult, error) {
			calls++
			if ctx != lifetime || input != export {
				t.Fatal("export lost the reviewed request or gateway lifetime")
			}
			return exported, exportFailure
		},
		databaseRestore: func(ctx context.Context, input databasejobs.RestoreRequest) (databasejobs.RestoreResult, error) {
			calls++
			if ctx != lifetime || input != restore {
				t.Fatal("restore lost the reviewed request or gateway lifetime")
			}
			return restored, restoreFailure
		},
	}}
	if w := gatewayRequest(h, t.Context(), databasejobs.CatalogPath, `{"subject":"tenant-one"}`); w.Code != 200 ||
		!strings.Contains(w.Body.String(), `"shared.test"`) {
		t.Fatalf("catalog response %d: %s", w.Code, w.Body.String())
	}
	if w := gatewayRequest(h, t.Context(), databasejobs.CreatePath, string(validCreate)); w.Code != 200 ||
		!strings.Contains(w.Body.String(), `"password":"`+receipt.Password+`"`) {
		t.Fatalf("create response %d: %s", w.Code, w.Body.String())
	}
	if w := gatewayRequest(h, t.Context(), databasejobs.RotatePath, string(validRotate)); w.Code != 200 ||
		!strings.Contains(w.Body.String(), `"password":"`+rotated.Password+`"`) {
		t.Fatalf("rotate response %d: %s", w.Code, w.Body.String())
	}
	if w := gatewayRequest(h, t.Context(), databasejobs.DeletePath, string(validDelete)); w.Code != 200 ||
		!strings.Contains(w.Body.String(), `"state":"applied"`) {
		t.Fatalf("delete response %d: %s", w.Code, w.Body.String())
	}
	if w := gatewayRequest(h, t.Context(), databasejobs.LoginDeletePath, string(validLoginDelete)); w.Code != 200 ||
		!strings.Contains(w.Body.String(), `"state":"applied"`) {
		t.Fatalf("login delete response %d: %s", w.Code, w.Body.String())
	}
	if w := gatewayRequest(h, t.Context(), databasejobs.ExportPath, string(validExport)); w.Code != 200 ||
		!strings.Contains(w.Body.String(), `"sha256":"`+exported.SHA256+`"`) {
		t.Fatalf("export response %d: %s", w.Code, w.Body.String())
	}
	if w := gatewayRequest(h, t.Context(), databasejobs.RestorePath, string(validRestore)); w.Code != 200 ||
		!strings.Contains(w.Body.String(), `"target":"`+restored.Target+`"`) {
		t.Fatalf("restore response %d: %s", w.Code, w.Body.String())
	}
	for _, invalid := range []string{
		strings.Replace(string(validCreate), `"subject":"tenant-one"`, `"Subject":"tenant-one"`, 1),
		strings.Replace(string(validCreate), `"site":"site-one"`, `"site":"../site"`, 1),
		strings.Replace(string(validCreate), `"generation":2`, `"generation":2.0`, 1),
		strings.Replace(string(validCreate), `"generation":2`, `"generation":0`, 1),
		strings.Replace(string(validCreate), `"database":"app_db"`, `"database":"App_db"`, 1),
		strings.Replace(string(validCreate), `"login":"app.user"`, `"login":"root"`, 1),
		strings.Replace(string(validCreate), `"request_id":`, `"password":"from-browser",`, 1),
		string(validCreate) + strings.Repeat(" ", databasejobs.MaxRequest),
	} {
		if w := gatewayRequest(h, t.Context(), databasejobs.CreatePath, invalid); w.Code != http.StatusBadRequest {
			t.Fatalf("invalid request returned %d", w.Code)
		}
	}
	for _, invalid := range []string{
		strings.Replace(string(validRotate), `"login":"app.user"`, `"login":"root"`, 1),
		strings.Replace(string(validRotate), `"generation":2`, `"generation":0`, 1),
		strings.Replace(string(validRotate), `"subject":"tenant-one"`, `"subject":"Tenant"`, 1),
		strings.Replace(string(validRotate), `"request_id":`, `"password":"from-browser",`, 1),
		string(validRotate) + strings.Repeat(" ", databasejobs.MaxRequest),
	} {
		if w := gatewayRequest(h, t.Context(), databasejobs.RotatePath, invalid); w.Code != http.StatusBadRequest {
			t.Fatalf("invalid rotate request returned %d", w.Code)
		}
	}
	for _, invalid := range []string{
		strings.Replace(string(validDelete), `"database":"app_db"`, `"database":"App_db"`, 1),
		strings.Replace(string(validDelete), `"generation":2`, `"generation":0`, 1),
		strings.Replace(string(validDelete), `"request_id":`, `"password":"from-browser",`, 1),
		string(validDelete) + strings.Repeat(" ", databasejobs.MaxRequest),
	} {
		if w := gatewayRequest(h, t.Context(), databasejobs.DeletePath, invalid); w.Code != http.StatusBadRequest {
			t.Fatalf("invalid delete request returned %d", w.Code)
		}
	}
	for _, invalid := range []string{
		strings.Replace(string(validLoginDelete), `"login":"app.user"`, `"login":"root"`, 1),
		strings.Replace(string(validLoginDelete), `"generation":2`, `"generation":0`, 1),
		strings.Replace(string(validLoginDelete), `"request_id":`, `"password":"from-browser",`, 1),
		string(validLoginDelete) + strings.Repeat(" ", databasejobs.MaxRequest),
	} {
		if w := gatewayRequest(h, t.Context(), databasejobs.LoginDeletePath, invalid); w.Code != http.StatusBadRequest {
			t.Fatalf("invalid login delete request returned %d", w.Code)
		}
	}
	for _, invalid := range []string{
		strings.Replace(string(validExport), `"database":"app_db"`, `"database":"App_db"`, 1),
		strings.Replace(string(validExport), `"generation":2`, `"generation":0`, 1),
		strings.Replace(string(validExport), `"request_id":`, `"path":"/private",`, 1),
		string(validExport) + strings.Repeat(" ", databasejobs.MaxRequest),
	} {
		if w := gatewayRequest(h, t.Context(), databasejobs.ExportPath, invalid); w.Code != http.StatusBadRequest {
			t.Fatalf("invalid export request returned %d", w.Code)
		}
	}
	for _, invalid := range []string{
		strings.Replace(string(validRestore), `"database":"app_db"`, `"database":"App_db"`, 1),
		strings.Replace(string(validRestore), `"source_request_id":"`+export.RequestID+`"`, `"source_request_id":"abc"`, 1),
		strings.Replace(string(validRestore), `"request_id":`, `"path":"/private",`, 1),
		string(validRestore) + strings.Repeat(" ", databasejobs.MaxRequest),
	} {
		if w := gatewayRequest(h, t.Context(), databasejobs.RestorePath, invalid); w.Code != http.StatusBadRequest {
			t.Fatalf("invalid restore request returned %d", w.Code)
		}
	}
	if calls != 7 {
		t.Fatalf("adapter called %d times, want 7", calls)
	}
	for _, tc := range []struct {
		failure error
		status  int
	}{
		{databasejobs.ErrDenied, 403}, {databasejobs.ErrConflict, 409},
		{databasejobs.ErrCapacity, 422}, {databasejobs.ErrBusy, 429},
		{databasejobs.ErrUnavailable, 503},
	} {
		catalogFailure, createFailure, rotateFailure, deleteFailure, loginDeleteFailure = tc.failure, tc.failure,
			tc.failure, tc.failure, tc.failure
		exportFailure, restoreFailure = tc.failure, tc.failure
		if w := gatewayRequest(h, t.Context(), databasejobs.CatalogPath, `{"subject":"tenant-one"}`); w.Code != tc.status {
			t.Errorf("catalog %v status %d, want %d", tc.failure, w.Code, tc.status)
		}
		if w := gatewayRequest(h, t.Context(), databasejobs.CreatePath, string(validCreate)); w.Code != tc.status {
			t.Errorf("create %v status %d, want %d", tc.failure, w.Code, tc.status)
		}
		if w := gatewayRequest(h, t.Context(), databasejobs.RotatePath, string(validRotate)); w.Code != tc.status {
			t.Errorf("rotate %v status %d, want %d", tc.failure, w.Code, tc.status)
		}
		if w := gatewayRequest(h, t.Context(), databasejobs.DeletePath, string(validDelete)); w.Code != tc.status {
			t.Errorf("delete %v status %d, want %d", tc.failure, w.Code, tc.status)
		}
		if w := gatewayRequest(h, t.Context(), databasejobs.LoginDeletePath, string(validLoginDelete)); w.Code != tc.status {
			t.Errorf("login delete %v status %d, want %d", tc.failure, w.Code, tc.status)
		}
		if w := gatewayRequest(h, t.Context(), databasejobs.ExportPath, string(validExport)); w.Code != tc.status {
			t.Errorf("export %v status %d, want %d", tc.failure, w.Code, tc.status)
		}
		if w := gatewayRequest(h, t.Context(), databasejobs.RestorePath, string(validRestore)); w.Code != tc.status {
			t.Errorf("restore %v status %d, want %d", tc.failure, w.Code, tc.status)
		}
	}
}

func TestDatabaseDownloadGatewayRejectsInvalidReceipt(t *testing.T) {
	request := databasejobs.DownloadRequest{Subject: "tenant-one", Site: "site-one", Generation: 2,
		RequestID: strings.Repeat("f", 32), Database: "app_db"}
	encoded, err := json.Marshal(request)
	if err != nil {
		t.Fatal(err)
	}
	var failure error
	h := &handler{lifetime: t.Context(), active: make(chan struct{}, 1), backend: databaseStub{
		databaseDownload: func(_ context.Context, input databasejobs.DownloadRequest) (databasejobs.ExportResult, error) {
			if input != request {
				t.Fatal("download changed the reviewed request")
			}
			return databasejobs.ExportResult{Database: request.Database, RequestID: request.RequestID,
				State: "pending", Staging: strings.Repeat("a", 64) + "/" + request.RequestID + "/database.sql.gz",
				SHA256: strings.Repeat("b", 64), Bytes: 64}, failure
		},
	}}
	if w := gatewayRequest(h, t.Context(), databasejobs.DownloadPath, string(encoded)); w.Code != http.StatusServiceUnavailable {
		t.Fatalf("pending download returned %d", w.Code)
	}
	for _, invalid := range []string{
		strings.Replace(string(encoded), `"subject":"tenant-one"`, `"Subject":"tenant-one"`, 1),
		strings.Replace(string(encoded), `"site":"site-one"`, `"site":"../site"`, 1),
		strings.Replace(string(encoded), `"generation":2`, `"generation":0`, 1),
		strings.Replace(string(encoded), `"request_id":`, `"staging":"/private","request_id":`, 1),
		string(encoded) + strings.Repeat(" ", databasejobs.MaxRequest),
	} {
		if w := gatewayRequest(h, t.Context(), databasejobs.DownloadPath, invalid); w.Code != http.StatusBadRequest {
			t.Fatalf("invalid download request returned %d", w.Code)
		}
	}
	for _, tc := range []struct {
		failure error
		status  int
	}{
		{databasejobs.ErrDenied, 403}, {databasejobs.ErrConflict, 409},
		{databasejobs.ErrBusy, 429}, {databasejobs.ErrUnavailable, 503},
	} {
		failure = tc.failure
		if w := gatewayRequest(h, t.Context(), databasejobs.DownloadPath, string(encoded)); w.Code != tc.status {
			t.Errorf("download %v status %d, want %d", tc.failure, w.Code, tc.status)
		}
	}
}

func TestAppsGatewayDoesNotInterruptAdmittedSwitchOnDisconnect(t *testing.T) {
	start, release := make(chan struct{}), make(chan struct{})
	request, disconnect := context.WithCancel(t.Context())
	defer disconnect()
	done := make(chan *httptest.ResponseRecorder, 1)
	h := &handler{lifetime: t.Context(), active: make(chan struct{}, 1), backend: stubAdapter{
		switchApp: func(ctx context.Context, s appjobs.Submission) (appjobs.Result, error) {
			close(start)
			<-release
			if ctx.Err() != nil {
				t.Error("disconnect interrupted the switch")
			}
			return appjobs.Result{App: s.App, Runtime: "php@8.3", State: "rolled_back"}, nil
		},
	}}
	go func() { done <- gatewayRequest(h, request, appjobs.SwitchPath, validSwitch) }()
	<-start
	disconnect()
	busy := gatewayRequest(h, t.Context(), appjobs.CatalogPath, validCatalog)
	close(release)
	if busy.Code != http.StatusTooManyRequests {
		t.Errorf("concurrent request status %d", busy.Code)
	}
	out := <-done
	if out.Code != http.StatusOK || !strings.Contains(out.Body.String(), `"state":"rolled_back"`) {
		t.Fatal("verification result was lost after disconnect")
	}
}

func TestAppsGatewayDeployContract(t *testing.T) {
	rev, id := strings.Repeat("a", 64), strings.Repeat("b", 32)
	valid := `{"subject":"tenant-one","site":"mail","generation":2,"application":"snappymail","revision":"` + rev + `","request_id":"` + id + `"}`
	want := appjobs.DeployRequest{Subject: "tenant-one", Site: "mail", Generation: 2, Application: "snappymail", Revision: rev, RequestID: id}
	result := appjobs.DeployResult{Site: "mail", Application: "snappymail", Version: "2.38.2", State: "deployed"}
	calls := 0
	var failure error
	lifetime, cancel := context.WithCancel(t.Context())
	defer cancel()
	h := &handler{lifetime: lifetime, active: make(chan struct{}, 1), backend: stubAdapter{
		deploy: func(ctx context.Context, input appjobs.DeployRequest) (appjobs.DeployResult, error) {
			calls++
			if input != want || ctx != lifetime {
				t.Fatal("adapter lost the reviewed request or gateway lifetime")
			}
			return result, failure
		},
	}}
	for _, invalid := range []string{
		strings.Replace(valid, `"application":"snappymail"`, `"application":"wordpress"`, 1),
		strings.Replace(valid, `"site":"mail"`, `"site":"../mail"`, 1),
		strings.Replace(valid, `"subject":"tenant-one"`, `"Subject":"tenant-one"`, 1),
		strings.Replace(valid, `"site":`, `"site":"other","site":`, 1),
		strings.Replace(valid, `"site":`, `"path":"/srv/tenant","site":`, 1),
		strings.Replace(valid, `"site":`, `"version":"2.38.1","site":`, 1),
		strings.Replace(valid, `"generation":2`, `"generation":2.0`, 1),
		strings.Replace(valid, rev, rev[1:], 1), strings.Replace(valid, id, id[1:], 1),
		validSwitch, valid + strings.Repeat(" ", appjobs.MaxRequest),
	} {
		if w := gatewayRequest(h, t.Context(), appjobs.DeployPath, invalid); w.Code != http.StatusBadRequest {
			t.Fatalf("invalid request returned %d", w.Code)
		}
	}
	if calls != 0 {
		t.Fatal("invalid request reached the adapter")
	}
	for _, state := range []string{"deployed", "recovery_required"} {
		result.State = state
		w := gatewayRequest(h, t.Context(), appjobs.DeployPath, valid)
		var wire map[string]string
		expected := map[string]string{"site": "mail", "application": "snappymail", "version": "2.38.2", "state": state}
		if w.Code != http.StatusOK || w.Header().Get("Content-Type") != "application/json" ||
			json.Unmarshal(w.Body.Bytes(), &wire) != nil || !maps.Equal(wire, expected) {
			t.Fatalf("unexpected receipt: %d %s", w.Code, w.Body.String())
		}
	}
	result.Site = "foreign"
	if w := gatewayRequest(h, t.Context(), appjobs.DeployPath, valid); w.Code != http.StatusServiceUnavailable || w.Body.Len() != 0 {
		t.Fatal("mismatched receipt reached client")
	}
	for err, want := range map[error]int{appjobs.ErrDenied: 403, appjobs.ErrConflict: 409, appjobs.ErrBusy: 429} {
		failure = err
		if w := gatewayRequest(h, t.Context(), appjobs.DeployPath, valid); w.Code != want || w.Body.Len() != 0 {
			t.Fatalf("backend error returned %d, want %d", w.Code, want)
		}
	}
}

func TestAppsGatewayUsesKernelPeerUID(t *testing.T) {
	for _, uid := range []uint32{uint32(os.Geteuid()), uint32(os.Geteuid()) + 1} {
		addr := &net.UnixAddr{Name: filepath.Join(t.TempDir(), "tenant.sock"), Net: "unix"}
		listener, err := net.ListenUnix("unix", addr)
		if err != nil {
			t.Fatal(err)
		}
		ctx, cancel := context.WithCancel(t.Context())
		done := make(chan error, 1)
		var calls atomic.Int32
		go func() {
			done <- serve(ctx, listener, uid, stubAdapter{catalog: func(_ context.Context, _ string) (appjobs.Catalog, error) {
				calls.Add(1)
				return appjobs.Catalog{Resources: []appjobs.Resource{}}, nil
			}})
		}()
		c := &http.Client{Timeout: 3 * time.Second, Transport: &http.Transport{
			DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
				return (&net.Dialer{}).DialContext(ctx, "unix", addr.Name)
			},
		}}
		res, err := c.Post("http://gateway"+appjobs.CatalogPath, "application/json", strings.NewReader(validCatalog))
		if uid == uint32(os.Geteuid()) {
			if err != nil || res.StatusCode != http.StatusOK || calls.Load() != 1 {
				t.Errorf("expected UID did not reach the adapter: %v", err)
			}
		} else if err == nil || calls.Load() != 0 {
			t.Error("unexpected peer UID reached the gateway handler")
		}
		if res != nil {
			res.Body.Close()
		}
		cancel()
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
}

func TestAppAdapterUsesFixedEnvironmentAndBoundedOutput(t *testing.T) {
	t.Setenv("APPS_TEST_INHERITED", "filtered")
	a := commandAdapter{installation: strings.Repeat("a", 64)}
	file := filepath.Join(t.TempDir(), "adapter")
	for _, tc := range []struct {
		name, script string
		timeout      time.Duration
		want         error
	}{
		{"controlled input", `[[ $# == 1 && "$1" == catalog && -z "$APPS_TEST_INHERITED" ]] || exit 2
[[ "$PWD" == / && "${#LEMPER_PANEL_APPS_INSTALLATION}" == 64 ]] || exit 2
[[ "$(cat)" == '{"subject":"tenant-one"}' ]] || exit 2
printf '%s' 'discarded diagnostic' >&2
printf '%s' '{"resources":[]}'`, time.Second, nil},
		{"denied", "exit 3", time.Second, appjobs.ErrDenied},
		{"conflict", "exit 4", time.Second, appjobs.ErrConflict},
		{"busy", "exit 5", time.Second, appjobs.ErrBusy},
		{"unavailable", "exit 1", time.Second, appjobs.ErrUnavailable},
		{"unexpected output", `printf '%s' '{"resources":[],"unexpected":"detail"}'`, time.Second, appjobs.ErrUnavailable},
		{"oversized output", fmt.Sprintf(`printf '{"resources":[]}'; head -c %d /dev/zero | tr '\000' ' '`, appjobs.MaxResponse), 3 * time.Second, appjobs.ErrUnavailable},
		{"timed-out child", "sleep 30 & wait", 25 * time.Millisecond, appjobs.ErrUnavailable},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if err := os.WriteFile(file, []byte("#!/bin/bash\n"+tc.script+"\n"), 0o700); err != nil {
				t.Fatal(err)
			}
			start := time.Now()
			var result appjobs.Catalog
			err := a.runCommand(t.Context(), tc.timeout, file, "catalog", appjobs.CatalogRequest{Subject: "tenant-one"}, &result)
			if err != tc.want || (err == nil && !result.Valid()) || time.Since(start) > 5*time.Second {
				t.Fatalf("adapter got %v in %s, want %v", err, time.Since(start), tc.want)
			}
		})
	}
}
