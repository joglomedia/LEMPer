package mailgateway

import (
	"context"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
	"github.com/joglomedia/LEMPer/panel/internal/mailjobs"
)

const (
	adapterName    = "panel_mail_job.sh"
	catalogTimeout = 17 * time.Second
	rotateTimeout  = 50 * time.Second
)

type commandAdapter struct{ installation string }

func (a commandAdapter) Catalog(ctx context.Context, subject string) (mailjobs.Catalog, error) {
	var result mailjobs.Catalog
	err := a.run(ctx, catalogTimeout, "catalog", mailjobs.CatalogRequest{Subject: subject}, &result)
	return result, err
}

func (a commandAdapter) Rotate(ctx context.Context, input mailjobs.Submission) (mailjobs.Result, error) {
	var result mailjobs.Result
	err := a.run(ctx, rotateTimeout, "rotate", input, &result)
	return result, err
}

func (a commandAdapter) run(ctx context.Context, timeout time.Duration, action string, input, result any) error {
	if a.installation == "" || gateway.ReadInstallation(gateway.InstallationPath) != a.installation {
		return mailjobs.ErrDenied
	}
	path := gateway.TrustedAdapter(adapterName)
	if path == "" {
		return mailjobs.ErrUnavailable
	}
	return a.runCommand(ctx, timeout, path, action, input, result)
}

func (a commandAdapter) runCommand(ctx context.Context, timeout time.Duration, path, action string, input, result any) error {
	switch gateway.RunAdapter(ctx, timeout, path, action, "LEMPER_PANEL_MAIL_INSTALLATION="+a.installation, input, result, mailjobs.MaxRequest, mailjobs.MaxResponse) {
	case 0:
		return nil
	case 3:
		return mailjobs.ErrDenied
	case 4:
		return mailjobs.ErrConflict
	case 5:
		return mailjobs.ErrBusy
	default:
		return mailjobs.ErrUnavailable
	}
}
