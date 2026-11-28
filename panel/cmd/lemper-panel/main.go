package main

import (
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/activation"
	"github.com/joglomedia/LEMPer/panel/internal/server"
)

const version = "lemper-panel 0.1.0 inventory-v1"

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
	default:
		return errors.New("usage: lemper-panel {serve tenant|serve admin|worker|version}")
	}

	handler, err := server.NewHandler(role)
	if err != nil {
		return err
	}
	listener, err := activation.Listener()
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
	return httpServer.Serve(listener)
}
