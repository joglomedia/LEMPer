package databasejobs

import (
	"encoding/json/v2"
	"strings"
	"testing"
)

func createRequest() CreateRequest {
	return CreateRequest{Subject: "customer-01", Site: "site-one", Generation: 3,
		RequestID: strings.Repeat("a", 32), Database: "app_db", Login: "app.user"}
}

func rotateRequest() RotateRequest {
	return RotateRequest{Subject: "customer-01", Site: "site-one", Generation: 3,
		RequestID: strings.Repeat("a", 32), Login: "app.user"}
}

func deleteRequest() DeleteRequest {
	return DeleteRequest{Subject: "customer-01", Site: "site-one", Generation: 3,
		RequestID: strings.Repeat("a", 32), Database: "app_db"}
}

func loginDeleteRequest() LoginDeleteRequest {
	return LoginDeleteRequest{Subject: "customer-01", Site: "site-one", Generation: 3,
		RequestID: strings.Repeat("a", 32), Login: "app.user"}
}

func exportRequest() ExportRequest {
	return ExportRequest{Subject: "customer-01", Site: "site-one", Generation: 3,
		RequestID: strings.Repeat("a", 32), Database: "app_db"}
}

func TestCreateRequestValidation(t *testing.T) {
	for _, tc := range []struct {
		name   string
		mutate func(*CreateRequest)
		valid  bool
	}{
		{"current", func(*CreateRequest) {}, true},
		{"subject", func(r *CreateRequest) { r.Subject = "Customer-01" }, false},
		{"site", func(r *CreateRequest) { r.Site = "../site" }, false},
		{"generation zero", func(r *CreateRequest) { r.Generation = 0 }, false},
		{"generation negative", func(r *CreateRequest) { r.Generation = -1 }, false},
		{"request id", func(r *CreateRequest) { r.RequestID = strings.Repeat("A", 32) }, false},
		{"request id length", func(r *CreateRequest) { r.RequestID = "abc" }, false},
		{"database leading digit", func(r *CreateRequest) { r.Database = "1app" }, false},
		{"database uppercase", func(r *CreateRequest) { r.Database = "App" }, false},
		{"database punctuation", func(r *CreateRequest) { r.Database = "app-db" }, false},
		{"database length", func(r *CreateRequest) { r.Database = "a" + strings.Repeat("b", 64) }, false},
		{"login root", func(r *CreateRequest) { r.Login = "root" }, false},
		{"login lemper", func(r *CreateRequest) { r.Login = "lemper" }, false},
		{"login punctuation", func(r *CreateRequest) { r.Login = "app/user" }, false},
		{"login length", func(r *CreateRequest) { r.Login = strings.Repeat("a", 33) }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			request := createRequest()
			tc.mutate(&request)
			if got := request.Valid(); got != tc.valid {
				t.Fatalf("Valid() = %t, want %t", got, tc.valid)
			}
		})
	}
}

func TestRotateRequestValidation(t *testing.T) {
	for _, tc := range []struct {
		name   string
		mutate func(*RotateRequest)
		valid  bool
	}{
		{"current", func(*RotateRequest) {}, true},
		{"subject", func(r *RotateRequest) { r.Subject = "Customer-01" }, false},
		{"site", func(r *RotateRequest) { r.Site = "../site" }, false},
		{"generation zero", func(r *RotateRequest) { r.Generation = 0 }, false},
		{"generation negative", func(r *RotateRequest) { r.Generation = -1 }, false},
		{"request id", func(r *RotateRequest) { r.RequestID = strings.Repeat("A", 32) }, false},
		{"request id length", func(r *RotateRequest) { r.RequestID = "abc" }, false},
		{"login root", func(r *RotateRequest) { r.Login = "root" }, false},
		{"login lemper", func(r *RotateRequest) { r.Login = "lemper" }, false},
		{"login punctuation", func(r *RotateRequest) { r.Login = "app/user" }, false},
		{"login length", func(r *RotateRequest) { r.Login = strings.Repeat("a", 33) }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			request := rotateRequest()
			tc.mutate(&request)
			if got := request.Valid(); got != tc.valid {
				t.Fatalf("Valid() = %t, want %t", got, tc.valid)
			}
		})
	}
}

func TestDeleteRequestValidation(t *testing.T) {
	for _, tc := range []struct {
		name   string
		mutate func(*DeleteRequest)
		valid  bool
	}{
		{"current", func(*DeleteRequest) {}, true},
		{"subject", func(r *DeleteRequest) { r.Subject = "Customer-01" }, false},
		{"site", func(r *DeleteRequest) { r.Site = "../site" }, false},
		{"generation zero", func(r *DeleteRequest) { r.Generation = 0 }, false},
		{"generation negative", func(r *DeleteRequest) { r.Generation = -1 }, false},
		{"request id", func(r *DeleteRequest) { r.RequestID = strings.Repeat("A", 32) }, false},
		{"request id length", func(r *DeleteRequest) { r.RequestID = "abc" }, false},
		{"database leading digit", func(r *DeleteRequest) { r.Database = "1app" }, false},
		{"database uppercase", func(r *DeleteRequest) { r.Database = "App" }, false},
		{"database punctuation", func(r *DeleteRequest) { r.Database = "app-db" }, false},
		{"database length", func(r *DeleteRequest) { r.Database = "a" + strings.Repeat("b", 64) }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			request := deleteRequest()
			tc.mutate(&request)
			if got := request.Valid(); got != tc.valid {
				t.Fatalf("Valid() = %t, want %t", got, tc.valid)
			}
		})
	}
}

func TestLoginDeleteRequestValidation(t *testing.T) {
	for _, tc := range []struct {
		name   string
		mutate func(*LoginDeleteRequest)
		valid  bool
	}{
		{"current", func(*LoginDeleteRequest) {}, true},
		{"subject", func(r *LoginDeleteRequest) { r.Subject = "Customer-01" }, false},
		{"site", func(r *LoginDeleteRequest) { r.Site = "../site" }, false},
		{"generation zero", func(r *LoginDeleteRequest) { r.Generation = 0 }, false},
		{"generation negative", func(r *LoginDeleteRequest) { r.Generation = -1 }, false},
		{"request id", func(r *LoginDeleteRequest) { r.RequestID = strings.Repeat("A", 32) }, false},
		{"request id length", func(r *LoginDeleteRequest) { r.RequestID = "abc" }, false},
		{"login root", func(r *LoginDeleteRequest) { r.Login = "root" }, false},
		{"login lemper", func(r *LoginDeleteRequest) { r.Login = "lemper" }, false},
		{"login punctuation", func(r *LoginDeleteRequest) { r.Login = "app/user" }, false},
		{"login length", func(r *LoginDeleteRequest) { r.Login = strings.Repeat("a", 33) }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			request := loginDeleteRequest()
			tc.mutate(&request)
			if got := request.Valid(); got != tc.valid {
				t.Fatalf("Valid() = %t, want %t", got, tc.valid)
			}
		})
	}
}

func TestExportRequestValidation(t *testing.T) {
	for _, tc := range []struct {
		name   string
		mutate func(*ExportRequest)
		valid  bool
	}{
		{"current", func(*ExportRequest) {}, true},
		{"subject", func(r *ExportRequest) { r.Subject = "Customer-01" }, false},
		{"site", func(r *ExportRequest) { r.Site = "../site" }, false},
		{"generation zero", func(r *ExportRequest) { r.Generation = 0 }, false},
		{"request id", func(r *ExportRequest) { r.RequestID = strings.Repeat("A", 32) }, false},
		{"database uppercase", func(r *ExportRequest) { r.Database = "App" }, false},
		{"database punctuation", func(r *ExportRequest) { r.Database = "app-db" }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			request := exportRequest()
			tc.mutate(&request)
			if got := request.Valid(); got != tc.valid {
				t.Fatalf("Valid() = %t, want %t", got, tc.valid)
			}
		})
	}
}

func TestResultValidForRequiresMatchingAppliedReceiptAndPassword(t *testing.T) {
	request := createRequest()
	result := Result{Database: request.Database, Login: request.Login, RequestID: request.RequestID,
		State: "applied", Password: strings.Repeat("x", 32)}
	for _, tc := range []struct {
		name   string
		mutate func(*Result)
		valid  bool
	}{
		{"applied", func(*Result) {}, true},
		{"pending", func(r *Result) { r.State = "pending" }, false},
		{"database", func(r *Result) { r.Database = "other" }, false},
		{"login", func(r *Result) { r.Login = "other" }, false},
		{"request id", func(r *Result) { r.RequestID = strings.Repeat("b", 32) }, false},
		{"short password", func(r *Result) { r.Password = "short" }, false},
		{"long password", func(r *Result) { r.Password = strings.Repeat("x", 129) }, false},
		{"newline", func(r *Result) { r.Password = strings.Repeat("x", 31) + "\n" }, false},
		{"carriage return", func(r *Result) { r.Password = strings.Repeat("x", 31) + "\r" }, false},
		{"nul", func(r *Result) { r.Password = strings.Repeat("x", 31) + "\x00" }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			receipt := result
			tc.mutate(&receipt)
			if got := receipt.ValidFor(request); got != tc.valid {
				t.Fatalf("ValidFor() = %t, want %t", got, tc.valid)
			}
		})
	}
}

func TestRotateResultValidForRequiresMatchingAppliedReceiptAndPassword(t *testing.T) {
	request := rotateRequest()
	result := RotateResult{Login: request.Login, RequestID: request.RequestID,
		State: "applied", Password: strings.Repeat("x", 32)}
	for _, tc := range []struct {
		name   string
		mutate func(*RotateResult)
		valid  bool
	}{
		{"applied", func(*RotateResult) {}, true},
		{"pending", func(r *RotateResult) { r.State = "pending" }, false},
		{"login", func(r *RotateResult) { r.Login = "other" }, false},
		{"request id", func(r *RotateResult) { r.RequestID = strings.Repeat("b", 32) }, false},
		{"short password", func(r *RotateResult) { r.Password = "short" }, false},
		{"long password", func(r *RotateResult) { r.Password = strings.Repeat("x", 129) }, false},
		{"newline", func(r *RotateResult) { r.Password = strings.Repeat("x", 31) + "\n" }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			receipt := result
			tc.mutate(&receipt)
			if got := receipt.ValidFor(request); got != tc.valid {
				t.Fatalf("ValidFor() = %t, want %t", got, tc.valid)
			}
		})
	}
}

func TestDeleteResultValidForRequiresMatchingAppliedReceipt(t *testing.T) {
	request := deleteRequest()
	result := DeleteResult{Database: request.Database, RequestID: request.RequestID, State: "applied"}
	for _, tc := range []struct {
		name   string
		mutate func(*DeleteResult)
		valid  bool
	}{
		{"applied", func(*DeleteResult) {}, true},
		{"pending", func(r *DeleteResult) { r.State = "pending" }, false},
		{"database", func(r *DeleteResult) { r.Database = "other" }, false},
		{"request id", func(r *DeleteResult) { r.RequestID = strings.Repeat("b", 32) }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			receipt := result
			tc.mutate(&receipt)
			if got := receipt.ValidFor(request); got != tc.valid {
				t.Fatalf("ValidFor() = %t, want %t", got, tc.valid)
			}
		})
	}
}

func TestLoginDeleteResultValidForRequiresMatchingAppliedReceipt(t *testing.T) {
	request := loginDeleteRequest()
	result := LoginDeleteResult{Login: request.Login, RequestID: request.RequestID, State: "applied"}
	for _, tc := range []struct {
		name   string
		mutate func(*LoginDeleteResult)
		valid  bool
	}{
		{"applied", func(*LoginDeleteResult) {}, true},
		{"pending", func(r *LoginDeleteResult) { r.State = "pending" }, false},
		{"login", func(r *LoginDeleteResult) { r.Login = "other" }, false},
		{"request id", func(r *LoginDeleteResult) { r.RequestID = strings.Repeat("b", 32) }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			receipt := result
			tc.mutate(&receipt)
			if got := receipt.ValidFor(request); got != tc.valid {
				t.Fatalf("ValidFor() = %t, want %t", got, tc.valid)
			}
		})
	}
}

func TestExportResultValidForRequiresMatchingAppliedReceiptAndArtifact(t *testing.T) {
	request := exportRequest()
	result := ExportResult{Database: request.Database, RequestID: request.RequestID, State: "applied",
		Staging: strings.Repeat("a", 64) + "/" + request.RequestID + "/database.sql.gz",
		SHA256:  strings.Repeat("b", 64), Bytes: 2048}
	for _, tc := range []struct {
		name   string
		mutate func(*ExportResult)
		valid  bool
	}{
		{"applied", func(*ExportResult) {}, true},
		{"pending", func(r *ExportResult) { r.State = "pending" }, false},
		{"database", func(r *ExportResult) { r.Database = "other" }, false},
		{"request id", func(r *ExportResult) { r.RequestID = strings.Repeat("b", 32) }, false},
		{"absolute staging", func(r *ExportResult) { r.Staging = "/var/lib/export/database.sql.gz" }, false},
		{"traversal staging", func(r *ExportResult) { r.Staging = "../../database.sql.gz" }, false},
		{"short digest", func(r *ExportResult) { r.SHA256 = "abc" }, false},
		{"zero bytes", func(r *ExportResult) { r.Bytes = 0 }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			receipt := result
			tc.mutate(&receipt)
			if got := receipt.ValidFor(request); got != tc.valid {
				t.Fatalf("ValidFor() = %t, want %t", got, tc.valid)
			}
		})
	}
}

func TestDownloadResultValidForRequiresMatchingAppliedReceiptAndArtifact(t *testing.T) {
	request := DownloadRequest{Subject: "customer-01", Site: "site-one", Generation: 3,
		RequestID: strings.Repeat("a", 32), Database: "app_db"}
	result := ExportResult{Database: request.Database, RequestID: request.RequestID, State: "applied",
		Staging: strings.Repeat("a", 64) + "/" + request.RequestID + "/database.sql.gz",
		SHA256:  strings.Repeat("b", 64), Bytes: 2048}
	for _, tc := range []struct {
		name   string
		mutate func(*ExportResult)
		valid  bool
	}{
		{"applied", func(*ExportResult) {}, true},
		{"pending", func(r *ExportResult) { r.State = "pending" }, false},
		{"database", func(r *ExportResult) { r.Database = "other" }, false},
		{"request id", func(r *ExportResult) { r.RequestID = strings.Repeat("b", 32) }, false},
		{"traversal staging", func(r *ExportResult) { r.Staging = "../../database.sql.gz" }, false},
		{"zero bytes", func(r *ExportResult) { r.Bytes = 0 }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			receipt := result
			tc.mutate(&receipt)
			if got := receipt.ValidForDownload(request); got != tc.valid {
				t.Fatalf("ValidForDownload() = %t, want %t", got, tc.valid)
			}
		})
	}
	if (DownloadRequest{}).Valid() || (DownloadRequest{Subject: "customer-01", Site: "site-one", Generation: 3,
		RequestID: strings.Repeat("a", 32), Database: "App_db"}).Valid() {
		t.Fatal("accepted an invalid download request")
	}
}

func TestRestoreRequestValidation(t *testing.T) {
	request := RestoreRequest{Subject: "customer-01", Site: "site-one", Generation: 3,
		RequestID: strings.Repeat("a", 32), SourceRequestID: strings.Repeat("b", 32), Database: "app_db"}
	for _, tc := range []struct {
		name   string
		mutate func(*RestoreRequest)
		valid  bool
	}{
		{"current", func(*RestoreRequest) {}, true},
		{"subject", func(r *RestoreRequest) { r.Subject = "Customer-01" }, false},
		{"site", func(r *RestoreRequest) { r.Site = "../site" }, false},
		{"generation zero", func(r *RestoreRequest) { r.Generation = 0 }, false},
		{"request id", func(r *RestoreRequest) { r.RequestID = strings.Repeat("A", 32) }, false},
		{"source request id", func(r *RestoreRequest) { r.SourceRequestID = "abc" }, false},
		{"database uppercase", func(r *RestoreRequest) { r.Database = "App_db" }, false},
		{"database punctuation", func(r *RestoreRequest) { r.Database = "app-db" }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			value := request
			tc.mutate(&value)
			if got := value.Valid(); got != tc.valid {
				t.Fatalf("Valid() = %t, want %t", got, tc.valid)
			}
		})
	}
}

func TestRestoreResultValidForRequiresIsolatedAppliedTarget(t *testing.T) {
	request := RestoreRequest{Subject: "customer-01", Site: "site-one", Generation: 3,
		RequestID: strings.Repeat("a", 32), SourceRequestID: strings.Repeat("b", 32), Database: "app_db"}
	result := RestoreResult{Database: request.Database, RequestID: request.RequestID,
		SourceRequestID: request.SourceRequestID, Target: "lemper_restore_" + request.RequestID,
		State: "applied", Tables: 4, Bytes: 2048}
	for _, tc := range []struct {
		name   string
		mutate func(*RestoreResult)
		valid  bool
	}{
		{"applied", func(*RestoreResult) {}, true},
		{"pending", func(r *RestoreResult) { r.State = "pending" }, false},
		{"database", func(r *RestoreResult) { r.Database = "other" }, false},
		{"source request id", func(r *RestoreResult) { r.SourceRequestID = strings.Repeat("c", 32) }, false},
		{"target prefix", func(r *RestoreResult) { r.Target = "app_db" }, false},
		{"target traversal", func(r *RestoreResult) { r.Target = "../lemper_restore_" + request.RequestID }, false},
		{"negative tables", func(r *RestoreResult) { r.Tables = -1 }, false},
		{"zero bytes", func(r *RestoreResult) { r.Bytes = 0 }, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			value := result
			tc.mutate(&value)
			if got := value.ValidFor(request); got != tc.valid {
				t.Fatalf("ValidFor() = %t, want %t", got, tc.valid)
			}
		})
	}
}

func TestCatalogWireContract(t *testing.T) {
	const site = `{"id":"site-one","name":"shared.test","generation":2}`
	const database = `{"kind":"database","name":"app_db","state":"active"}`
	const login = `{"kind":"login","name":"app.user","state":"pending"}`
	point := `{"site":"site-one","site_name":"shared.test","generation":2,"request_id":"` +
		strings.Repeat("c", 32) + `","database":"app_db","sha256":"` + strings.Repeat("d", 64) +
		`","bytes":2048,"download":true,"restore":false}`
	wire := func(sites, rotate, deleteSites, loginDelete, exportSites, restoreSites, recovery, resources string) string {
		return `{"sites":` + sites + `,"rotate_sites":` + rotate + `,"delete_sites":` + deleteSites +
			`,"login_delete_sites":` + loginDelete + `,"export_sites":` + exportSites +
			`,"restore_sites":` + restoreSites + `,"recovery_points":` + recovery + `,"resources":` + resources + `}`
	}
	for _, tc := range []struct {
		name, body string
		valid      bool
	}{
		{"empty", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`), true},
		{"site resources and recovery", wire(`[`+site+`]`, `[`+site+`]`, `[`+site+`]`, `[`+site+`]`,
			`[`+site+`]`, `[`+site+`]`, `[`+point+`]`, `[`+database+`,`+login+`]`), true},
		{"missing sites", `{"resources":[]}`, false},
		{"missing rotate sites", `{"sites":[],"delete_sites":[],"login_delete_sites":[],"export_sites":[],"restore_sites":[],"recovery_points":[],"resources":[]}`, false},
		{"missing delete sites", `{"sites":[],"rotate_sites":[],"login_delete_sites":[],"export_sites":[],"restore_sites":[],"recovery_points":[],"resources":[]}`, false},
		{"missing login delete sites", `{"sites":[],"rotate_sites":[],"delete_sites":[],"export_sites":[],"restore_sites":[],"recovery_points":[],"resources":[]}`, false},
		{"missing export sites", `{"sites":[],"rotate_sites":[],"delete_sites":[],"login_delete_sites":[],"restore_sites":[],"recovery_points":[],"resources":[]}`, false},
		{"missing restore sites", `{"sites":[],"rotate_sites":[],"delete_sites":[],"login_delete_sites":[],"export_sites":[],"recovery_points":[],"resources":[]}`, false},
		{"missing recovery points", `{"sites":[],"rotate_sites":[],"delete_sites":[],"login_delete_sites":[],"export_sites":[],"restore_sites":[],"resources":[]}`, false},
		{"missing resources", `{"sites":[]}`, false},
		{"null rotate sites", wire(`[]`, `null`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`), false},
		{"null delete sites", wire(`[]`, `[]`, `null`, `[]`, `[]`, `[]`, `[]`, `[]`), false},
		{"null login delete sites", wire(`[]`, `[]`, `[]`, `null`, `[]`, `[]`, `[]`, `[]`), false},
		{"null export sites", wire(`[]`, `[]`, `[]`, `[]`, `null`, `[]`, `[]`, `[]`), false},
		{"null restore sites", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `null`, `[]`, `[]`), false},
		{"null recovery points", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `null`, `[]`), false},
		{"null resources", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `null`), false},
		{"uppercase site name", wire(`[`+strings.Replace(site, "shared.test", "Shared.Test", 1)+`]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`), false},
		{"generation zero", wire(`[`+strings.Replace(site, `"generation":2`, `"generation":0`, 1)+`]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`), false},
		{"duplicate site", wire(`[`+site+`,`+site+`]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`), false},
		{"duplicate rotate site", wire(`[]`, `[`+site+`,`+site+`]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`), false},
		{"duplicate delete site", wire(`[]`, `[]`, `[`+site+`,`+site+`]`, `[]`, `[]`, `[]`, `[]`, `[]`), false},
		{"duplicate login delete site", wire(`[]`, `[]`, `[]`, `[`+site+`,`+site+`]`, `[]`, `[]`, `[]`, `[]`), false},
		{"duplicate export site", wire(`[]`, `[]`, `[]`, `[]`, `[`+site+`,`+site+`]`, `[]`, `[]`, `[]`), false},
		{"duplicate restore site", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[`+site+`,`+site+`]`, `[]`, `[]`), false},
		{"unknown kind", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+strings.Replace(database, `"database"`, `"schema"`, 1)+`]`), false},
		{"uppercase resource", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+strings.Replace(database, "app_db", "App_db", 1)+`]`), true},
		{"reserved login", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+strings.Replace(login, "app.user", "root", 1)+`]`), false},
		{"unknown state", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+strings.Replace(database, "active", "released", 1)+`]`), false},
		{"duplicate resource", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+database+`,`+database+`]`), false},
		{"database bytes", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+strings.Replace(database, `"state":"active"`, `"state":"active","bytes":4096`, 1)+`]`), true},
		{"negative database bytes", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+strings.Replace(database, `"state":"active"`, `"state":"active","bytes":-1`, 1)+`]`), false},
		{"oversized database bytes", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+strings.Replace(database, `"state":"active"`, `"state":"active","bytes":9007199254740992`, 1)+`]`), false},
		{"login bytes", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+strings.Replace(login, `"state":"pending"`, `"state":"pending","bytes":1`, 1)+`]`), false},
		{"invalid recovery site", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+strings.Replace(point, `"site":"site-one"`, `"site":"Site"`, 1)+`]`, `[]`), false},
		{"invalid recovery site name", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+strings.Replace(point, `"site_name":"shared.test"`, `"site_name":"../site"`, 1)+`]`, `[]`), false},
		{"invalid recovery digest", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+strings.Replace(point, strings.Repeat("d", 64), "bad", 1)+`]`, `[]`), false},
		{"invalid recovery bytes", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+strings.Replace(point, `"bytes":2048`, `"bytes":0`, 1)+`]`, `[]`), false},
		{"recovery without action", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+strings.Replace(point, `"download":true`, `"download":false`, 1)+`]`, `[]`), false},
		{"duplicate recovery point", wire(`[]`, `[]`, `[]`, `[]`, `[]`, `[]`,
			`[`+point+`,`+point+`]`, `[]`), false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var catalog Catalog
			err := json.Unmarshal([]byte(tc.body), &catalog, json.RejectUnknownMembers(true))
			if valid := err == nil && catalog.Valid(); valid != tc.valid {
				t.Fatalf("Catalog.Valid() = %t, want %t (decode error %v)", valid, tc.valid, err)
			}
		})
	}
}
