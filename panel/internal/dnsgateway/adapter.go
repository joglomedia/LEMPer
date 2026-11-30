package dnsgateway

import (
	"context"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/dnsjobs"
	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

const checkTimeout = 40 * time.Second

type commandAdapter struct{ installation string }

func (a commandAdapter) Catalog(ctx context.Context, subject string) (dnsjobs.Catalog, error) {
	var result dnsjobs.Catalog
	err := a.run(ctx, 17*time.Second, "catalog", dnsjobs.CatalogRequest{Subject: subject}, &result)
	return result, err
}

func (a commandAdapter) Check(ctx context.Context, request dnsjobs.CheckRequest) (dnsjobs.Result, error) {
	var result dnsjobs.Result
	err := a.run(ctx, checkTimeout, "check", request, &result)
	return result, err
}

func (a commandAdapter) run(ctx context.Context, timeout time.Duration, action string, input, result any) error {
	if a.installation == "" || gateway.ReadInstallation(gateway.InstallationPath) != a.installation {
		return dnsjobs.ErrDenied
	}
	path := gateway.TrustedAdapter("panel_dns_job.sh")
	if path == "" {
		return dnsjobs.ErrUnavailable
	}
	switch gateway.RunAdapter(ctx, timeout, path, action, "LEMPER_PANEL_DNS_INSTALLATION="+a.installation,
		input, result, dnsjobs.MaxRequest, dnsjobs.MaxResponse) {
	case 0:
		return nil
	case 3:
		return dnsjobs.ErrDenied
	case 4:
		return dnsjobs.ErrConflict
	case 5:
		return dnsjobs.ErrBusy
	default:
		return dnsjobs.ErrUnavailable
	}
}
