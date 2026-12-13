package main

import (
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/accountgateway"
	"github.com/joglomedia/LEMPer/panel/internal/accountjobs"
	"github.com/joglomedia/LEMPer/panel/internal/activation"
	"github.com/joglomedia/LEMPer/panel/internal/appgateway"
	"github.com/joglomedia/LEMPer/panel/internal/appjobs"
	"github.com/joglomedia/LEMPer/panel/internal/backupjobs"
	"github.com/joglomedia/LEMPer/panel/internal/cacheworker"
	"github.com/joglomedia/LEMPer/panel/internal/databasejobs"
	"github.com/joglomedia/LEMPer/panel/internal/dnsgateway"
	"github.com/joglomedia/LEMPer/panel/internal/dnsjobs"
	"github.com/joglomedia/LEMPer/panel/internal/fileworker"
	"github.com/joglomedia/LEMPer/panel/internal/mailgateway"
	"github.com/joglomedia/LEMPer/panel/internal/mailjobs"
	"github.com/joglomedia/LEMPer/panel/internal/server"
	"github.com/joglomedia/LEMPer/panel/internal/servicegateway"
	"github.com/joglomedia/LEMPer/panel/internal/servicejobs"
	"github.com/joglomedia/LEMPer/panel/internal/tlsgateway"
	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
)

const version = "lemper-panel 0.16.0 inventory-v1"

func main() {
	if err := run(os.Args[1:], os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, err)
		if errors.Is(err, errSubjectReserved) {
			os.Exit(4)
		}
		os.Exit(1)
	}
}

func run(args []string, stdout io.Writer) error {
	var role server.Role
	switch {
	case len(args) == 2 && args[0] == "cache-worker":
		listener, err := activation.Listener()
		if err != nil {
			return err
		}
		defer listener.Close()
		return cacheworker.Serve(listener, args[1])
	case len(args) > 0 && args[0] == "cache-job":
		return cacheworker.RunClient(args[1:], stdout)
	case len(args) == 2 && args[0] == "cache-verify":
		return cacheworker.VerifyControl(args[1])
	case len(args) == 1 && args[0] == "cache-control-gateway":
		listener, err := activation.Listener()
		if err != nil {
			return err
		}
		defer listener.Close()
		return cacheworker.ServeControl(listener)
	case len(args) == 1 && args[0] == "version":
		_, err := fmt.Fprintln(stdout, version)
		return err
	case len(args) == 1 && args[0] == "gateway":
		first, second, err := activation.Pair()
		if err != nil {
			return err
		}
		return tlsgateway.Serve(first, second)
	case len(args) == 1 && args[0] == "accounts-gateway":
		listener, err := activation.Listener()
		if err != nil {
			return err
		}
		defer listener.Close()
		return accountgateway.Serve(listener)
	case len(args) == 1 && args[0] == "apps-gateway":
		listener, err := activation.Listener()
		if err != nil {
			return err
		}
		defer listener.Close()
		return appgateway.Serve(listener)
	case len(args) == 1 && args[0] == "mail-gateway":
		listener, err := activation.Listener()
		if err != nil {
			return err
		}
		return mailgateway.Serve(listener)
	case len(args) == 1 && args[0] == "services-gateway":
		listener, err := activation.Listener()
		if err != nil {
			return err
		}
		return servicegateway.Serve(listener)
	case len(args) == 1 && (args[0] == "dns-gateway" || args[0] == "dns-edit-gateway"):
		listener, err := activation.Listener()
		if err != nil {
			return err
		}
		if args[0] == "dns-edit-gateway" {
			return dnsgateway.ServeEdit(listener)
		}
		return dnsgateway.Serve(listener)
	case len(args) == 3 && args[0] == "probe-fpm-peer":
		return runFPMProbe(args[1], args[2])
	case len(args) == 2 && args[0] == "probe-mariadb-peer":
		return runMariaDBProbe(args[1])
	case len(args) == 3 && args[0] == "probe-postgres-peer":
		return runPostgresProbe(args[1], args[2])
	case len(args) == 2 && args[0] == "probe-mongodb-peer":
		return runMongoDBProbe(args[1])
	case len(args) == 3 && args[0] == "probe-mail-filter":
		return runMailFilterProbe(args[1], args[2])
	case len(args) == 2 && args[0] == "probe-fail2ban-peer":
		return runFail2banProbe(args[1])
	case len(args) == 1 && args[0] == "worker":
		role = server.Worker
	case len(args) == 2 && args[0] == "serve" && args[1] == "tenant":
		role = server.Tenant
	case len(args) == 2 && args[0] == "serve" && args[1] == "admin":
		role = server.Admin
	case len(args) == 4 && args[0] == "access" && validRoleSubject(server.Role(args[2]), args[3]) &&
		(args[1] == "issue" || args[1] == "recover" || args[1] == "disable" ||
			((args[1] == "check-unused" || args[1] == "active-revision" || args[1] == "reissue-pending") && args[2] == "tenant")):
		return manageAccess(args[1], server.Role(args[2]), args[3], stdout)
	default:
		return errors.New("usage: lemper-panel {serve tenant|serve admin|worker|gateway|accounts-gateway|apps-gateway|mail-gateway|services-gateway|dns-gateway|dns-edit-gateway|cache-worker SITE|cache-control-gateway|cache-verify SITE|cache-job submit|cache-job status|version|access {issue|recover|disable} {admin|tenant} SUBJECT}")
	}

	listener, err := activation.Listener()
	if err != nil {
		return err
	}
	defer listener.Close()

	var handler http.Handler
	if role == server.Worker {
		handler, err = fileworker.New()
	} else {
		store, openErr := openAccess(role)
		if openErr != nil {
			return openErr
		}
		defer store.Close()
		check := func(subject string) bool { return enrolled(role, subject) }
		if role == server.Tenant {
			handler, err = server.NewHostingBackupHandler(store, check, hostingBackend{}, appsBackend{gateway: appjobs.NewClient()}, tlsjobs.NewTenantClient(), mailjobs.NewClient(), dnsjobs.NewClient(), dnsjobs.NewEditClient(), cacheworker.PanelClient{}, databasejobs.NewClient(), backupjobs.NewClient())
		} else {
			handler, err = server.NewAdminServicesHandler(store, check, currentAdmin, tlsjobs.NewClient(), accountjobs.NewClient(), servicejobs.NewClient())
		}
	}
	if err != nil {
		return err
	}
	httpServer := &http.Server{
		Handler:           handler,
		ReadHeaderTimeout: 5 * time.Second,
		ReadTimeout:       10 * time.Second,
		WriteTimeout:      10 * time.Second,
		IdleTimeout:       30 * time.Second,
		MaxHeaderBytes:    16 << 10,
	}
	if role == server.Worker {
		httpServer.ConnContext = fileworker.ConnContext
		// Move requests can carry two independently escaped 4095-byte paths.
		httpServer.MaxHeaderBytes = 32 << 10
	}
	if role == server.Tenant || role == server.Worker {
		httpServer.WriteTimeout = transferTimeout
		httpServer.Handler = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Method == http.MethodPost && r.URL.EscapedPath() == "/upload" {
				if err := http.NewResponseController(w).SetReadDeadline(time.Now().Add(transferTimeout)); err != nil {
					http.Error(w, "Upload unavailable", http.StatusServiceUnavailable)
					return
				}
			}
			handler.ServeHTTP(w, r)
		})
	}
	return httpServer.Serve(listener)
}
