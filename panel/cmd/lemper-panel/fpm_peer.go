package main

import (
	"errors"
	"os"
	"regexp"
)

var (
	fpmSocketPath = regexp.MustCompile(`^/run/php/php8\.[2-5]-fpm(\.[a-z_][a-z0-9_-]{0,31})?\.sock$`)
	errFPMProbe   = errors.New("invalid FPM peer probe")
	errFPMPeer    = errors.New("could not verify FPM socket peer")
)

// The app authority supplies the canonical socket path and the service MainPID.
// Limit the probe to the supported FPM sockets and send no FastCGI data.
func runFPMProbe(socket, pidText string) error {
	pid := serviceProbePID(pidText)
	if os.Geteuid() != 0 || !fpmSocketPath.MatchString(socket) || pid == 0 {
		return errFPMProbe
	}
	return verifyFPMPeer(socket, pid)
}

func verifyFPMPeer(socket string, masterPID int32) error {
	conn := dialServicePeer(socket, masterPID, 0)
	if conn == nil {
		return errFPMPeer
	}
	conn.Close()
	return nil
}
