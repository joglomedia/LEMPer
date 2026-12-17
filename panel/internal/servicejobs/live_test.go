package servicejobs

import "testing"

func TestLiveUnitStates(t *testing.T) {
	ids := map[string]string{"knot.service": "knot", "fail2ban.service": "fail2ban", "postfix.service": "postfix", "missing.service": "missing"}
	got := parseStates("Id=fail2ban.service\nActiveState=failed\nLoadState=loaded\n\nId=knot.service\nLoadState=loaded\nActiveState=activating\n\nId=postfix.service\nLoadState=loaded\nActiveState=active\n\nId=postfix@-.service\nLoadState=loaded\nActiveState=inactive\n", ids)
	if got["knot"] != "starting" || got["fail2ban"] != "failed" || got["postfix"] != "stopped" || got["missing"] != "" {
		t.Fatal(got)
	}
	if parseStates("Id=knot.service\nId=knot.service", ids) != nil {
		t.Fatal("duplicate id accepted")
	}
}
