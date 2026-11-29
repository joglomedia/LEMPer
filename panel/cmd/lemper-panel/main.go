package main

import (
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/activation"
	"github.com/joglomedia/LEMPer/panel/internal/fileworker"
	"github.com/joglomedia/LEMPer/panel/internal/server"
)

const version = "lemper-panel 0.4.0 inventory-v1"

func main() {
	if err := run(os.Args[1:], os.Stdout); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(args []string, stdout io.Writer) error {
	var role server.Role
	switch {
	case len(args) == 1 && args[0] == "version":
		_, err := fmt.Fprintln(stdout, version)
		return err
	case len(args) == 1 && args[0] == "worker":
		role = server.Worker
	case len(args) == 2 && args[0] == "serve" && args[1] == "tenant":
		role = server.Tenant
	case len(args) == 2 && args[0] == "serve" && args[1] == "admin":
		role = server.Admin
	case len(args) == 4 && args[0] == "access" && validRoleSubject(server.Role(args[2]), args[3]) &&
		(args[1] == "issue" || args[1] == "recover" || args[1] == "disable"):
		return manageAccess(args[1], server.Role(args[2]), args[3])
	default:
		return errors.New("usage: lemper-panel {serve tenant|serve admin|worker|version|access {issue|recover|disable} {admin|tenant} SUBJECT}")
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
			handler, err = server.NewHostingHandler(store, check, hostingBackend{})
		} else {
			handler, err = server.NewAdminHandler(store, check, currentAdmin)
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
	}
	if role == server.Tenant || role == server.Worker {
		httpServer.WriteTimeout = transferTimeout
	}
	return httpServer.Serve(listener)
}
