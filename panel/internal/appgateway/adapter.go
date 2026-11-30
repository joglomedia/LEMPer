package appgateway

import (
	"bytes"
	"context"
	"encoding/json/v2"
	"errors"
	"os"
	"os/exec"
	"syscall"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/appjobs"
	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

const (
	adapterName    = "panel_app_job.sh"
	catalogTimeout = 17 * time.Second
	switchTimeout  = 50 * time.Second
)

type commandAdapter struct{ installation string }

func (a commandAdapter) Catalog(ctx context.Context, subject string) (appjobs.Catalog, error) {
	var result appjobs.Catalog
	err := a.run(ctx, catalogTimeout, "catalog", appjobs.CatalogRequest{Subject: subject}, &result)
	return result, err
}

func (a commandAdapter) Switch(ctx context.Context, input appjobs.Submission) (appjobs.Result, error) {
	var result appjobs.Result
	err := a.run(ctx, switchTimeout, "switch", input, &result)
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
	body, err := json.Marshal(input)
	if err != nil || len(body) > appjobs.MaxRequest {
		return appjobs.ErrUnavailable
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, action)
	cmd.Dir = "/"
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LANG=C", "LC_ALL=C", "HOME=/root",
		"LEMPER_PANEL_APPS_INSTALLATION=" + a.installation}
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
	// Keep both the command payload and its diagnostics out of service logs.
	err = cmd.Run()
	if ctx.Err() != nil || stdout.overflow {
		return appjobs.ErrUnavailable
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		switch exit.ExitCode() {
		case 3:
			return appjobs.ErrDenied
		case 4:
			return appjobs.ErrConflict
		case 5:
			return appjobs.ErrBusy
		}
	}
	if err != nil || json.Unmarshal(stdout.buffer.Bytes(), result, json.RejectUnknownMembers(true)) != nil {
		return appjobs.ErrUnavailable
	}
	return nil
}

type boundedOutput struct {
	buffer   bytes.Buffer
	overflow bool
}

func (b *boundedOutput) Write(p []byte) (int, error) {
	if len(p) > appjobs.MaxResponse-b.buffer.Len() {
		b.overflow = true
	}
	if b.overflow {
		return len(p), nil
	}
	return b.buffer.Write(p)
}
