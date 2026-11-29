// Package fileops defines the tenant web service's contract with its file worker.
package fileops

import "errors"

const (
	MaxUploadBytes = 32 << 20
	MaxEditBytes   = 256 << 10
	MaxTrashItems  = 200
)

var (
	ErrConflict = errors.New("file changed or destination exists")
	ErrQuota    = errors.New("filesystem quota or space exhausted")
	ErrTooLarge = errors.New("file exceeds size limit")
	ErrInvalid  = errors.New("invalid file operation")
	ErrBusy     = errors.New("file worker is busy")
)

type Editor struct {
	Text     string `json:"text"`
	Revision string `json:"revision"`
}

type TrashEntry struct {
	ID   string `json:"id"`
	Path string `json:"path"`
}

type Change struct {
	Operation, Path, Destination, Revision, Item string
}
