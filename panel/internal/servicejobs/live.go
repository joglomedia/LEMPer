package servicejobs

import (
	"context"
	"os/exec"
	"regexp"
	"strings"
	"time"
)

var unitName = regexp.MustCompile(`^[a-z][a-z0-9_.@-]{0,63}$`)

// UnitStates reads only the service names from a validated local dashboard.
// Run as the web user, without the mutation gateway or a shell.
func (*client) UnitStates(ctx context.Context, names []string) map[string]string {
	if len(names) == 0 || len(names) > 512 {
		return nil
	}
	args := []string{"show", "--no-pager", "--property=Id,LoadState,ActiveState", "--"}
	ids := make(map[string]string)
	for _, name := range names {
		if !unitName.MatchString(name) {
			return nil
		}
		id := name
		if !strings.HasSuffix(id, ".socket") && !strings.HasSuffix(id, ".timer") {
			id += ".service"
		}
		ids[id] = name
		args = append(args, id)
		if name == "postfix" {
			args = append(args, "postfix@-.service")
		}
	}
	ctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "/usr/bin/systemctl", args...)
	cmd.Env = []string{"LC_ALL=C"}
	data, err := cmd.Output()
	if err != nil {
		return nil
	}
	return parseStates(string(data), ids)
}

func parseStates(data string, ids map[string]string) map[string]string {
	states := make(map[string]string)
	for _, block := range strings.Split(strings.TrimSpace(data), "\n\n") {
		fields := map[string]string{}
		for _, line := range strings.Split(block, "\n") {
			key, value, ok := strings.Cut(line, "=")
			if !ok || value == "" || fields[key] != "" {
				return nil
			}
			fields[key] = value
		}
		id := fields["Id"]
		if id == "" || states[id] != "" {
			return nil
		}
		state := "unknown"
		switch fields["LoadState"] + ":" + fields["ActiveState"] {
		case "not-found:inactive":
			state = "absent"
		case "loaded:active", "loaded:reloading":
			state = "active"
		case "loaded:inactive":
			state = "stopped"
		case "loaded:failed":
			state = "failed"
		case "loaded:activating":
			state = "starting"
		case "loaded:deactivating":
			state = "stopping"
		}
		states[id] = state
	}
	out := make(map[string]string)
	for id, name := range ids {
		state := states[id]
		if name == "postfix" && state != "" && state != "absent" && states["postfix@-.service"] != "absent" {
			state = states["postfix@-.service"]
		}
		if state != "" {
			out[name] = state
		}
	}
	return out
}
