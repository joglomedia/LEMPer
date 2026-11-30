package dnsgateway

import (
	"context"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/dnsjobs"
	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

const checkTimeout = 40 * time.Second
const editTimeout = 105 * time.Second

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
	return runJob(ctx, a.installation, "panel_dns_job.sh", action, input, result, timeout, dnsjobs.MaxRequest)
}

type editAdapter struct{ installation string }

func (a editAdapter) Records(ctx context.Context, q dnsjobs.RecordsRequest) (dnsjobs.Records, error) {
	var result dnsjobs.Records
	err := a.run(ctx, "records", q, &result)
	return result, err
}

func (a editAdapter) Preview(ctx context.Context, q dnsjobs.PreviewRequest) (dnsjobs.Preview, error) {
	var result dnsjobs.Preview
	err := a.run(ctx, "preview", q, &result)
	return result, err
}

func (a editAdapter) Apply(ctx context.Context, q dnsjobs.ApplyRequest) (dnsjobs.Applied, error) {
	var result dnsjobs.Applied
	err := a.run(ctx, "apply", q, &result)
	return result, err
}

func (a editAdapter) run(ctx context.Context, action string, input, result any) error {
	return runJob(ctx, a.installation, "panel_dns_edit_job.sh", action, input, result, editTimeout, dnsjobs.MaxEditRequest)
}

func runJob(ctx context.Context, installation, script, action string, input, result any, timeout time.Duration, maxRequest int) error {
	if installation == "" || gateway.ReadInstallation(gateway.InstallationPath) != installation {
		return dnsjobs.ErrDenied
	}
	path := gateway.TrustedAdapter(script)
	if path == "" {
		return dnsjobs.ErrUnavailable
	}
	switch gateway.RunAdapter(ctx, timeout, path, action, "LEMPER_PANEL_DNS_INSTALLATION="+installation,
		input, result, maxRequest, dnsjobs.MaxResponse) {
	case 0:
		return nil
	case 3:
		return dnsjobs.ErrDenied
	case 4:
		return dnsjobs.ErrConflict
	case 5:
		return dnsjobs.ErrBusy
	case 6:
		return dnsjobs.ErrInvalid
	default:
		return dnsjobs.ErrUnavailable
	}
}
