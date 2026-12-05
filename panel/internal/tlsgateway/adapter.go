package tlsgateway

import (
	"context"
	"encoding/json/v2"
	"errors"
	"os"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
	"syscall"
	"time"

	transport "github.com/joglomedia/LEMPer/panel/internal/gateway"
	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
)

const (
	adapterPath    = "/opt/lemper/current/scripts/panel_tls_job.sh"
	listTimeout    = 17 * time.Second
	inspectTimeout = 11 * time.Second
	renewTimeout   = 5 * time.Minute
	maxOutput      = 2 << 20
	maxTargets     = 4096
)

var (
	identifier  = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,63}$`)
	idPattern   = regexp.MustCompile(`^[a-f0-9]{32}$`)
	fingerprint = regexp.MustCompile(`^[a-f0-9]{64}$`)
	label       = regexp.MustCompile(`^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$`)
	errStart    = errors.New("TLS adapter could not start")
)

type adapter interface {
	list(context.Context, string) ([]tlsjobs.Target, error)
	inspect(context.Context, string, string, int32) (tlsjobs.Target, error)
	renew(context.Context, tlsjobs.Submission) (tlsjobs.Target, error)
}

type commandAdapter struct{ installation string }

func (a commandAdapter) list(ctx context.Context, actor string) ([]tlsjobs.Target, error) {
	var targets []tlsjobs.Target
	err := a.run(ctx, listTimeout, &targets, "list", actor)
	return targets, err
}

func (a commandAdapter) inspect(ctx context.Context, actor, site string, generation int32) (tlsjobs.Target, error) {
	var target tlsjobs.Target
	err := a.run(ctx, inspectTimeout, &target, "inspect", actor, site, strconv.FormatInt(int64(generation), 10))
	return target, err
}

func (a commandAdapter) renew(ctx context.Context, input tlsjobs.Submission) (tlsjobs.Target, error) {
	var target tlsjobs.Target
	err := a.run(ctx, renewTimeout, &target, "renew", input.Actor, input.Site, strconv.FormatInt(int64(input.Generation), 10), input.Baseline)
	return target, err
}

func (a commandAdapter) run(ctx context.Context, timeout time.Duration, output any, args ...string) error {
	if a.installation == "" || transport.ReadInstallation(transport.InstallationPath) != a.installation {
		return tlsjobs.ErrDenied
	}
	if transport.TrustedAdapter("panel_tls_job.sh") == "" {
		return errStart
	}
	if actor, tenant := strings.CutPrefix(args[1], "tenant:"); tenant {
		args[0], args[1] = "tenant-"+args[0], actor
	}
	return runCommand(ctx, timeout, adapterPath, output, args...)
}

func runCommand(ctx context.Context, timeout time.Duration, path string, output any, args ...string) error {
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	cmd := exec.CommandContext(ctx, path, args...)
	cmd.Dir = "/"
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LANG=C", "LC_ALL=C", "HOME=/root"}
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
	cmd.Stdout = &stdout
	// Leave stderr on /dev/null. Neither helper diagnostics nor invalid JSON are returned.
	if err := cmd.Start(); err != nil {
		return errStart
	}
	err := cmd.Wait()
	if ctx.Err() != nil || stdout.overflow {
		return tlsjobs.ErrUnavailable
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		switch exit.ExitCode() {
		case 3:
			return tlsjobs.ErrDenied
		case 4:
			return tlsjobs.ErrConflict
		case 5:
			return tlsjobs.ErrBusy
		}
	}
	if err != nil || json.Unmarshal(stdout.data, output, json.RejectUnknownMembers(true)) != nil {
		return tlsjobs.ErrUnavailable
	}
	return nil
}

type boundedOutput struct {
	data     []byte
	overflow bool
}

func (b *boundedOutput) Write(p []byte) (int, error) {
	if len(p) > maxOutput-len(b.data) {
		b.overflow = true
	}
	if !b.overflow {
		b.data = append(b.data, p...)
	}
	return len(p), nil
}

func validDomain(domain string) bool {
	if len(domain) > 253 || !strings.Contains(domain, ".") {
		return false
	}
	for part := range strings.SplitSeq(domain, ".") {
		if !label.MatchString(part) {
			return false
		}
	}
	return true
}

func validTarget(t tlsjobs.Target) bool {
	expires, err := time.Parse(time.RFC3339, t.Expires)
	return identifier.MatchString(t.Site) && t.Generation > 0 && validDomain(t.Domain) &&
		fingerprint.MatchString(t.Fingerprint) && err == nil && expires.UTC().Format(time.RFC3339) == t.Expires
}
