package servicejobs

import (
	"context"
	"os/exec"
	"regexp"
	"strings"
	"time"
)

var unitName = regexp.MustCompile(`^[a-z][a-z0-9_.@-]{0,63}$`)

type UnitState struct {
	Health, Boot string
	CanStop      bool
}

// UnitStates reads only the service names from a validated local dashboard.
// Run as the web user, without the mutation gateway or a shell.
func (*client) UnitStates(ctx context.Context, names []string) map[string]UnitState {
	if len(names) == 0 || len(names) > 512 {
		return nil
	}
	args := []string{"show", "--no-pager", "--property=Id,LoadState,ActiveState,UnitFileState,CanStop,RefuseManualStop,RequiredBy,BoundBy,ConsistsOf,PropagatesStopTo,TriggeredBy", "--"}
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

func stopRelationship(key string) bool {
	switch key {
	case "RequiredBy", "BoundBy", "ConsistsOf", "TriggeredBy", "PropagatesStopTo":
		return true
	}
	return false
}

func parseStates(data string, ids map[string]string) map[string]UnitState {
	states := make(map[string]UnitState)
	for _, block := range strings.Split(strings.TrimSpace(data), "\n\n") {
		fields := map[string]string{}
		clearLinks := 0
		for _, line := range strings.Split(block, "\n") {
			key, value, ok := strings.Cut(line, "=")
			if _, duplicate := fields[key]; !ok || duplicate || (value == "" && key != "UnitFileState" && !stopRelationship(key)) {
				return nil
			}
			if stopRelationship(key) && value == "" {
				clearLinks++
			}
			fields[key] = value
		}
		id := fields["Id"]
		if id == "" || states[id].Health != "" {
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
		boot := "unknown"
		if b := fields["UnitFileState"]; fields["LoadState"] == "loaded" && (b == "enabled" || b == "disabled") {
			boot = b
		}
		states[id] = UnitState{state, boot, fields["ActiveState"] == "active" &&
			fields["LoadState"] == "loaded" && fields["CanStop"] == "yes" && fields["RefuseManualStop"] == "no" &&
			clearLinks == 5}
	}
	out := make(map[string]UnitState)
	for id, name := range ids {
		state := states[id]
		if name == "postfix" && state.Health != "" && state.Health != "absent" && states["postfix@-.service"].Health != "absent" {
			state.Health = states["postfix@-.service"].Health
			state.CanStop = states["postfix@-.service"].CanStop
		}
		if state.Health != "" {
			out[name] = state
		}
	}
	return out
}
