package servicejobs

import "testing"

func TestLiveStopCapability(t *testing.T) {
	const unit = "Id=crowdsec.service\nLoadState=loaded\nActiveState=active\nBoundBy=\nConsistsOf=\nTriggeredBy=\nPropagatesStopTo=\n"
	for props, want := range map[string]bool{
		"CanStop=yes\nRefuseManualStop=no\nRequiredBy=app.service": false,
		"CanStop=yes\nRefuseManualStop=no\nRequiredBy=":            true,
		"CanStop=yes":                       false,
		"CanStop=yes\nRefuseManualStop=yes": false,
		"CanStop=no\nRefuseManualStop=no":   false,
	} {
		got := parseStates(unit+props, map[string]string{"crowdsec.service": "crowdsec"})
		if got["crowdsec"].CanStop != want {
			t.Fatalf("unexpected stop capability for %q", props)
		}
	}
}

func TestLiveUnitStates(t *testing.T) {
	ids := map[string]string{"knot.service": "knot", "fail2ban.service": "fail2ban", "postfix.service": "postfix", "missing.service": "missing"}
	got := parseStates("Id=fail2ban.service\nUnitFileState=enabled\nActiveState=failed\nLoadState=loaded\n\nId=knot.service\nLoadState=loaded\nActiveState=activating\n\nId=postfix.service\nLoadState=loaded\nActiveState=active\n\nId=postfix@-.service\nLoadState=loaded\nActiveState=inactive\n", ids)
	if got["fail2ban"].Boot != "enabled" || got["knot"].Boot != "unknown" || got["knot"].Health != "starting" || got["fail2ban"].Health != "failed" || got["postfix"].Health != "stopped" || got["missing"].Health != "" {
		t.Fatal(got)
	}
	if parseStates("Id=knot.service\nId=knot.service", ids) != nil {
		t.Fatal("duplicate id accepted")
	}
}
