package cacheworker

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json/v2"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/cachecontract"
	"github.com/joglomedia/LEMPer/panel/internal/gateway"
	"golang.org/x/sys/unix"
)

const (
	bindingDir = "/etc/lemper/cache-operator"
	socketDir  = "/run/lemper/cache-operator"
	stateDir   = "/var/lib/lemper/cache-operator"
)

var (
	siteID = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,47}$`)
	fqdn   = regexp.MustCompile(`^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$`)
	digest = regexp.MustCompile(`^[a-f0-9]{64}$`)
)

type binding struct {
	Version    int            `json:"version"`
	Site       string         `json:"site_id"`
	Generation int32          `json:"generation"`
	Domain     string         `json:"domain"`
	Backend    string         `json:"backend"`
	Scheme     string         `json:"scheme"`
	Port       uint16         `json:"port"`
	WarmPaths  []string       `json:"warm_paths"`
	WordPress  *wordpressPeer `json:"wordpress,omitempty"`
}

func (b binding) valid(site string) bool {
	if b.Version != 1 || b.Site != site || b.Generation < 1 || len(b.Domain) > 253 || !fqdn.MatchString(b.Domain) ||
		(b.Backend != "fastcgi" && b.Backend != "proxy") || (b.Scheme != "http" && b.Scheme != "https") ||
		b.Port == 0 || len(b.WarmPaths) == 0 || len(b.WarmPaths) > 4 {
		return false
	}
	seen := make(map[string]bool, len(b.WarmPaths))
	if b.WordPress != nil && (b.Backend != "fastcgi" || !b.WordPress.valid()) {
		return false
	}
	for _, path := range b.WarmPaths {
		if seen[path] || !operatorPath.MatchString(path) || !cachecontract.ValidPath(path) {
			return false
		}
		seen[path] = true
	}
	return true
}

// Protected names are taken from the unit instance, never from an HTTP request.
func socketPath(site string) string { return filepath.Join(socketDir, site+".sock") }

func readBinding(path, site string) (binding, string) {
	var b binding
	if !gateway.TrustedDirectories(filepath.Dir(path)) || !privateMode(path, 0o600) {
		return b, ""
	}
	f, err := os.OpenFile(path, os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return b, ""
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !privateInfo(info, 0o600) || info.Size() < 1 || info.Size() > 16384 {
		return b, ""
	}
	data, err := io.ReadAll(io.LimitReader(f, 16385))
	if err != nil || int64(len(data)) != info.Size() ||
		json.Unmarshal(data, &b, json.RejectUnknownMembers(true)) != nil || !b.valid(site) {
		return b, ""
	}
	sum := sha256.Sum256(data)
	return b, hex.EncodeToString(sum[:])
}

type hostBackend struct {
	binding
	file, fingerprint string
	client            *http.Client
}

func (h hostBackend) current() bool {
	_, hash := readBinding(h.file, h.Site)
	return hash != "" && hash == h.fingerprint
}

type command struct {
	Site      string      `json:"site"`
	Binding   string      `json:"binding"`
	Domain    string      `json:"domain"`
	Backend   string      `json:"backend"`
	Operation string      `json:"operation,omitempty"`
	Path      string      `json:"path,omitempty"`
	Epoch     string      `json:"epoch,omitempty"`
	Baseline  string      `json:"baseline,omitempty"`
	Actor     string      `json:"actor,omitempty"`
	Panel     *panelClaim `json:"panel,omitempty"`
}

func (h hostBackend) run(ctx context.Context, action string, j job) (string, error) {
	if !h.current() {
		return "", errRevoked
	}
	script := gateway.TrustedAdapter("cache_job.sh")
	if script == "" {
		return "", errors.New("cache adapter unavailable")
	}
	input := command{Site: h.Site, Binding: h.fingerprint, Domain: h.Domain, Backend: h.Backend}
	input.Panel = claimFromJob(j)
	if action == "invalidate" {
		input.Operation, input.Path, input.Baseline = j.input.Operation, j.input.Path, j.baseline
		input.Epoch = strings.ReplaceAll(j.id, "-", "")
		if input.Panel != nil {
			input.Actor = "panel"
		} else if strings.HasSuffix(j.binding, wordpressSuffix) {
			input.Actor = "wordpress"
		}
	}
	var result struct {
		Baseline string `json:"baseline"`
	}
	timeout := 35 * time.Second
	if action == "authorize" {
		timeout = 500 * time.Millisecond
	}
	code := gateway.RunAdapter(ctx, timeout, script, action, "LEMPER_CACHE_OPERATOR=1", input, &result, 4096, 256)
	switch code {
	case 0:
		if action == "prepare" && !digest.MatchString(result.Baseline) {
			return "", errors.New("invalid cache adapter reply")
		}
		return result.Baseline, nil
	case 3:
		return "", errRevoked
	case 4:
		return "", errConflict
	default:
		return "", errors.New("cache adapter failed")
	}
}

func (h hostBackend) prepare(ctx context.Context) (string, error) {
	return h.run(ctx, "prepare", job{})
}

func (h hostBackend) preparePanel(ctx context.Context, j job) (string, error) {
	return h.run(ctx, "prepare", j)
}

func (h hostBackend) authorizeWordPress(ctx context.Context) error {
	_, err := h.run(ctx, "authorize", job{})
	return err
}

func (h hostBackend) invalidate(ctx context.Context, j job) error {
	_, err := h.run(ctx, "invalidate", j)
	return err
}

// Serve starts work even if no new request reaches the socket after a restart.
func Serve(listener net.Listener, site string) error {
	if !siteID.MatchString(site) || os.Geteuid() != 0 || os.Getegid() != 0 {
		return errors.New("cache worker requires root and a valid site ID")
	}
	socket := socketPath(site)
	if listener.Addr().Network() != "unix" || listener.Addr().String() != socket ||
		!gateway.TrustedDirectories(socketDir) || !privateMode(socket, os.ModeSocket|0o600) {
		return errors.New("unsafe cache worker socket")
	}
	file := filepath.Join(bindingDir, site+".json")
	b, fingerprint := readBinding(file, site)
	if fingerprint == "" {
		return errors.New("invalid cache worker binding")
	}
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, os.Interrupt)
	defer stop()
	j, err := openJournal(ctx, filepath.Join(stateDir, site, "jobs.sqlite"))
	if err != nil {
		return errors.New("cache journal unavailable")
	}
	defer j.close()
	target := hostBackend{binding: b, file: file, fingerprint: fingerprint, client: warmClient(b.Port)}
	defer target.client.CloseIdleConnections()
	w := &worker{journal: j, target: target, panel: target, binding: fingerprint, site: site, gen: b.Generation, wake: make(chan struct{}, 1)}
	var panelDone chan error
	if _, err := os.Lstat(filepath.Join(bindingDir, site+".panel.json")); err == nil {
		panel, uid, err := panelListener(site)
		if err != nil {
			log.Print("Cache panel listener unavailable")
		} else {
			defer panel.Close()
			panelDone = make(chan error, 1)
			go func() {
				panelDone <- gateway.ServePeerHTTP(ctx, panel, uid, 5*time.Second, func(lifetime context.Context) http.Handler {
					return panelHandler{worker: w, lifetime: lifetime}
				})
			}()
		}
	}
	var wordpress net.Listener
	if b.WordPress != nil {
		wordpress, err = wordpressListener(site, *b.WordPress)
		if err != nil {
			return err
		}
		defer wordpress.Close()
		w.wordpress = fingerprint + wordpressSuffix
	}
	workerDone := make(chan error, 1)
	go func() {
		workerDone <- w.run(ctx)
		stop()
	}()
	wordpressDone := make(chan error, 1)
	if wordpress != nil {
		go func() {
			wordpressDone <- gateway.ServePeerHTTP(ctx, wordpress, b.WordPress.UID, 5*time.Second, func(lifetime context.Context) http.Handler {
				return handler{worker: w, lifetime: lifetime, wordpress: true}
			})
			stop()
		}()
	}
	httpErr := gateway.ServePeerHTTP(ctx, listener, 0, 5*time.Second, func(lifetime context.Context) http.Handler {
		return handler{worker: w, lifetime: lifetime}
	})
	stop()
	if panelDone != nil && <-panelDone != nil {
		log.Print("Cache panel listener stopped")
	}
	if wordpress != nil && <-wordpressDone != nil && httpErr == nil {
		httpErr = errors.New("WordPress cache listener stopped")
	}
	if <-workerDone != nil {
		return errors.New("cache scheduler stopped")
	}
	return httpErr
}
