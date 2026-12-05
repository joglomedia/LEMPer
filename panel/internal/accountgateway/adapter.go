package accountgateway

import (
	"bytes"
	"context"
	"encoding/json/v2"
	"errors"
	"os"
	"os/exec"
	"syscall"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/accountjobs"
	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

const (
	adapterName    = "panel_account_job.sh"
	catalogTimeout = 17 * time.Second
	applyTimeout   = 50 * time.Second
)

type commandAdapter struct{ installation string }

func (a commandAdapter) Catalog(ctx context.Context, actor string) (accountjobs.Catalog, error) {
	var result accountjobs.Catalog
	err := a.run(ctx, catalogTimeout, "catalog", accountjobs.CatalogRequest{Actor: actor}, &result)
	return result, err
}

func (a commandAdapter) Apply(ctx context.Context, input accountjobs.Submission) (accountjobs.Result, error) {
	var result accountjobs.Result
	err := a.run(ctx, applyTimeout, "apply", input, &result)
	return result, err
}

func (a commandAdapter) Plan(ctx context.Context, input accountjobs.PlanRequest) (accountjobs.PlanResponse, error) {
	var result accountjobs.PlanResponse
	err := a.run(ctx, applyTimeout, "plans", input, &result)
	return result, err
}

func (a commandAdapter) Contact(ctx context.Context, input accountjobs.ContactRequest) (accountjobs.Contact, error) {
	var result accountjobs.Contact
	err := a.run(ctx, catalogTimeout, "contact", input, &result)
	return result, err
}

func (a commandAdapter) Site(ctx context.Context, input accountjobs.SiteRequest) (accountjobs.SiteStatus, error) {
	var result accountjobs.SiteStatus
	err := a.run(ctx, applyTimeout, "site", input, &result)
	return result, err
}

func (a commandAdapter) Lifecycle(ctx context.Context, input accountjobs.SiteRequest) (accountjobs.SiteStatus, error) {
	var result accountjobs.SiteStatus
	err := a.run(ctx, applyTimeout, "lifecycle", input, &result)
	return result, err
}

func (a commandAdapter) Retention(ctx context.Context, input accountjobs.SiteRequest) (accountjobs.SiteStatus, error) {
	var result accountjobs.SiteStatus
	err := a.run(ctx, applyTimeout, "retention", input, &result)
	return result, err
}

func (a commandAdapter) run(ctx context.Context, timeout time.Duration, action string, input, result any) error {
	if a.installation == "" || gateway.ReadInstallation(gateway.InstallationPath) != a.installation {
		return accountjobs.ErrDenied
	}
	path := gateway.TrustedAdapter(adapterName)
	if path == "" {
		return accountjobs.ErrUnavailable
	}
	return a.runCommand(ctx, timeout, path, action, input, result)
}

func (a commandAdapter) runCommand(ctx context.Context, timeout time.Duration, path, action string, input, result any) error {
	body, err := json.Marshal(input)
	if err != nil || len(body) > accountjobs.MaxRequest {
		return accountjobs.ErrUnavailable
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, action)
	cmd.Dir = "/"
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LANG=C", "LC_ALL=C", "HOME=/root",
		"LEMPER_PANEL_ACCOUNTS_INSTALLATION=" + a.installation}
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		err := syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
		if err == syscall.ESRCH {
			return os.ErrProcessDone
		}
		return err
	}
	cmd.WaitDelay = time.Second
	stdout := boundedOutput{}
	cmd.Stdin = bytes.NewReader(body)
	cmd.Stdout = &stdout
	// The command result goes only to our pipe. Discard stderr even on failure.
	err = cmd.Run()
	if ctx.Err() != nil || stdout.overflow {
		return accountjobs.ErrUnavailable
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		switch exit.ExitCode() {
		case 3:
			return accountjobs.ErrDenied
		case 4:
			return accountjobs.ErrConflict
		case 5:
			return accountjobs.ErrBusy
		}
	}
	if err != nil || json.Unmarshal(stdout.buffer.Bytes(), result, json.RejectUnknownMembers(true)) != nil {
		return accountjobs.ErrUnavailable
	}
	return nil
}

type boundedOutput struct {
	buffer   bytes.Buffer
	overflow bool
}

func (b *boundedOutput) Write(p []byte) (int, error) {
	if len(p) > accountjobs.MaxResponse-b.buffer.Len() {
		b.overflow = true
	}
	if b.overflow {
		return len(p), nil
	}
	return b.buffer.Write(p)
}
