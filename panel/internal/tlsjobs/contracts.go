// Package tlsjobs defines the operator web service's single-site TLS renewal contract.
package tlsjobs

import (
	"context"
	"errors"
)

var (
	ErrDenied      = errors.New("TLS job access denied")
	ErrConflict    = errors.New("TLS target or request has changed")
	ErrBusy        = errors.New("another operation is running")
	ErrUnavailable = errors.New("TLS renewal service unavailable")
)

type Target struct {
	Site        string `json:"site"`
	Generation  int32  `json:"generation"`
	Domain      string `json:"domain"`
	Fingerprint string `json:"fingerprint"`
	Expires     string `json:"expires"`
}

type Submission struct {
	Actor      string `json:"actor"`
	Site       string `json:"site"`
	Generation int32  `json:"generation"`
	Baseline   string `json:"baseline"`
	RequestID  string `json:"request_id"`
}

type Job struct {
	ID         string `json:"id"`
	Site       string `json:"site"`
	Generation int32  `json:"generation"`
	Domain     string `json:"domain"`
	State      string `json:"state"`
}

type Backend interface {
	List(context.Context, string) ([]Target, error)
	Submit(context.Context, Submission) (Job, error)
	Status(context.Context, string, string) (Job, error)
}
