package gateway

import (
	"bytes"
	"context"
	"encoding/json/v2"
	"errors"
	"os"
	"os/exec"
	"syscall"
	"time"
)

// RunAdapter sends a bounded JSON request on stdin and decodes only stdout.
// A failed command returns its exit code without exposing either stream.
func RunAdapter(ctx context.Context, timeout time.Duration, path, action, installationEnv string, input, result any, maxRequest, maxResponse int) int {
	body, err := json.Marshal(input)
	if err != nil || len(body) > maxRequest {
		return 1
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, path, action)
	cmd.Dir = "/"
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LANG=C", "LC_ALL=C", "HOME=/root",
		installationEnv}
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		err := syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
		if err == syscall.ESRCH {
			return os.ErrProcessDone
		}
		return err
	}
	cmd.WaitDelay = time.Second
	stdout := boundedOutput{limit: maxResponse}
	cmd.Stdin = bytes.NewReader(body)
	cmd.Stdout = &stdout
	if progress, ok := ctx.Value(progressKey{}).(*phaseWriter); ok {
		cmd.Env = append(cmd.Env, "LEMPER_PANEL_PROGRESS=1")
		cmd.Stderr = progress
	}
	// Keep both the command payload and its diagnostics out of service logs.
	err = cmd.Run()
	if ctx.Err() != nil || stdout.overflow {
		return 1
	}
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		return exit.ExitCode()
	}
	if err != nil || json.Unmarshal(stdout.buffer.Bytes(), result, json.RejectUnknownMembers(true)) != nil {
		return 1
	}
	return 0
}

type boundedOutput struct {
	buffer   bytes.Buffer
	overflow bool
	limit    int
}

func (b *boundedOutput) Write(p []byte) (int, error) {
	if len(p) > b.limit-b.buffer.Len() {
		b.overflow = true
	}
	if b.overflow {
		return len(p), nil
	}
	return b.buffer.Write(p)
}
