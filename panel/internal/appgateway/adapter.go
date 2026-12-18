package appgateway

import (
	"context"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/appjobs"
	"github.com/joglomedia/LEMPer/panel/internal/backupjobs"
	"github.com/joglomedia/LEMPer/panel/internal/databasejobs"
	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

const (
	adapterName     = "panel_app_job.sh"
	catalogTimeout  = 17 * time.Second
	mutationTimeout = 50 * time.Second
	restoreTimeout  = 4 * time.Minute
)

type commandAdapter struct{ installation string }

var _ appjobs.Backend = commandAdapter{}
var _ databasejobs.Backend = commandAdapter{}
var _ databasejobs.DownloadBackend = commandAdapter{}
var _ databasejobs.RestoreBackend = commandAdapter{}
var _ backupjobs.Backend = commandAdapter{}

func (a commandAdapter) Catalog(ctx context.Context, subject string) (appjobs.Catalog, error) {
	var result appjobs.Catalog
	err := a.run(ctx, catalogTimeout, "catalog", appjobs.CatalogRequest{Subject: subject}, &result)
	return result, err
}

func (a commandAdapter) Switch(ctx context.Context, input appjobs.Submission) (appjobs.Result, error) {
	var result appjobs.Result
	err := a.run(ctx, mutationTimeout, "switch", input, &result)
	return result, err
}

func (a commandAdapter) Deploy(ctx context.Context, input appjobs.DeployRequest) (appjobs.DeployResult, error) {
	var result appjobs.DeployResult
	err := a.run(ctx, mutationTimeout, "deploy", input, &result)
	return result, err
}

func (a commandAdapter) DatabaseCatalog(ctx context.Context, subject string) (databasejobs.Catalog, error) {
	var result databasejobs.Catalog
	err := a.runDatabase(ctx, catalogTimeout, "database-catalog", databasejobs.CatalogRequest{Subject: subject}, &result)
	return result, err
}

func (a commandAdapter) DatabaseCreate(ctx context.Context, input databasejobs.CreateRequest) (databasejobs.Result, error) {
	var result databasejobs.Result
	err := a.runDatabase(ctx, mutationTimeout, "database-create", input, &result)
	return result, err
}

func (a commandAdapter) DatabaseRotate(ctx context.Context, input databasejobs.RotateRequest) (databasejobs.RotateResult, error) {
	var result databasejobs.RotateResult
	err := a.runDatabase(ctx, mutationTimeout, "database-rotate", input, &result)
	return result, err
}

func (a commandAdapter) DatabaseDelete(ctx context.Context, input databasejobs.DeleteRequest) (databasejobs.DeleteResult, error) {
	var result databasejobs.DeleteResult
	err := a.runDatabase(ctx, mutationTimeout, "database-delete", input, &result)
	return result, err
}

func (a commandAdapter) DatabaseLoginDelete(ctx context.Context, input databasejobs.LoginDeleteRequest) (databasejobs.LoginDeleteResult, error) {
	var result databasejobs.LoginDeleteResult
	err := a.runDatabase(ctx, mutationTimeout, "database-login-delete", input, &result)
	return result, err
}

func (a commandAdapter) DatabaseExport(ctx context.Context, input databasejobs.ExportRequest) (databasejobs.ExportResult, error) {
	var result databasejobs.ExportResult
	err := a.runDatabase(ctx, mutationTimeout, "database-export", input, &result)
	return result, err
}

func (a commandAdapter) DatabaseDownload(ctx context.Context, input databasejobs.DownloadRequest) (databasejobs.ExportResult, error) {
	var result databasejobs.ExportResult
	err := a.runDatabase(ctx, mutationTimeout, "database-download", input, &result)
	return result, err
}

func (a commandAdapter) DatabaseRestore(ctx context.Context, input databasejobs.RestoreRequest) (databasejobs.RestoreResult, error) {
	var result databasejobs.RestoreResult
	err := a.runDatabase(ctx, mutationTimeout, "database-restore", input, &result)
	return result, err
}

func (a commandAdapter) BackupRestore(ctx context.Context, input backupjobs.RestoreRequest) (backupjobs.RestoreResult, error) {
	var result backupjobs.RestoreResult
	err := a.runBackup(ctx, restoreTimeout, "backup-restore", input, &result)
	return result, err
}

func (a commandAdapter) run(ctx context.Context, timeout time.Duration, action string, input, result any) error {
	if a.installation == "" || gateway.ReadInstallation(gateway.InstallationPath) != a.installation {
		return appjobs.ErrDenied
	}
	path := gateway.TrustedAdapter(adapterName)
	if path == "" {
		return appjobs.ErrUnavailable
	}
	return a.runCommand(ctx, timeout, path, action, input, result)
}

func (a commandAdapter) runCommand(ctx context.Context, timeout time.Duration, path, action string, input, result any) error {
	maxResponse := appjobs.MaxResponse
	if action == "deploy" {
		maxResponse = appjobs.MaxDeployResponse
	}
	switch gateway.RunAdapter(ctx, timeout, path, action, "LEMPER_PANEL_APPS_INSTALLATION="+a.installation, input, result, appjobs.MaxRequest, maxResponse) {
	case 0:
		return nil
	case 3:
		return appjobs.ErrDenied
	case 4:
		return appjobs.ErrConflict
	case 5:
		return appjobs.ErrBusy
	case 6:
		return appjobs.ErrCapacity
	default:
		return appjobs.ErrUnavailable
	}
}

func (a commandAdapter) runDatabase(ctx context.Context, timeout time.Duration, action string, input, result any) error {
	if a.installation == "" || gateway.ReadInstallation(gateway.InstallationPath) != a.installation {
		return databasejobs.ErrDenied
	}
	path := gateway.TrustedAdapter(adapterName)
	if path == "" {
		return databasejobs.ErrUnavailable
	}
	switch gateway.RunAdapter(ctx, timeout, path, action, "LEMPER_PANEL_APPS_INSTALLATION="+a.installation, input, result, databasejobs.MaxRequest, databasejobs.MaxResponse) {
	case 0:
		return nil
	case 3:
		return databasejobs.ErrDenied
	case 4:
		return databasejobs.ErrConflict
	case 5:
		return databasejobs.ErrBusy
	case 6:
		return databasejobs.ErrCapacity
	default:
		return databasejobs.ErrUnavailable
	}
}

func (a commandAdapter) runBackup(ctx context.Context, timeout time.Duration, action string, input, result any) error {
	if a.installation == "" || gateway.ReadInstallation(gateway.InstallationPath) != a.installation {
		return backupjobs.ErrDenied
	}
	path := gateway.TrustedAdapter(adapterName)
	if path == "" {
		return backupjobs.ErrUnavailable
	}
	switch gateway.RunAdapter(ctx, timeout, path, action, "LEMPER_PANEL_APPS_INSTALLATION="+a.installation, input, result, backupjobs.MaxRequest, backupjobs.MaxResponse) {
	case 0:
		return nil
	case 3:
		return backupjobs.ErrDenied
	case 4:
		return backupjobs.ErrConflict
	case 5:
		return backupjobs.ErrBusy
	case 6:
		return backupjobs.ErrCapacity
	default:
		return backupjobs.ErrUnavailable
	}
}
