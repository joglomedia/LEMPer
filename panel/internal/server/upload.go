package server

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"io"
	"io/fs"
	"mime"
	"mime/multipart"
	"net/http"
	"strings"
	"sync"

	"github.com/joglomedia/LEMPer/panel/internal/fileops"
)

const (
	maxUploadForm  = fileops.MaxUploadBytes + maxFormBytes
	uploadComplete = -1
)

func (h *accessHandler) uploadFile(w http.ResponseWriter, r *http.Request, writer FileWriter, subject string, site Site, folder string) {
	filename, body, status := h.parseUpload(r)
	if status != 0 {
		h.fileActionError(w, site, folder, status)
		return
	}
	child, ok := childPath(folder, filename)
	if !ok {
		h.fileActionError(w, site, folder, http.StatusBadRequest)
		return
	}
	change := fileops.Change{Operation: "upload", Path: child}
	session := cookieValue(r.CookiesNamed(h.sessionName), 256)
	body.authorize = func() error {
		current, err := h.store.Session(session)
		if err != nil || current != subject || !h.enrolled(subject) {
			return fs.ErrPermission
		}
		_, _, err = h.currentWriteGrant(subject, site.ID, site.Generation)
		return err
	}
	err := writer.Mutate(r.Context(), subject, site.ID, site.Generation, change, body)
	result := body.finishForwarding()
	switch {
	case result > 0:
		h.fileActionError(w, site, folder, result)
	case err != nil:
		h.fileActionError(w, site, folder, fileActionStatus(err))
	case result != uploadComplete:
		h.fileActionError(w, site, folder, http.StatusServiceUnavailable)
	default:
		http.Redirect(w, r, fileURL("/files", site, folder)+"#upload-complete", http.StatusSeeOther)
	}
}

func (h *accessHandler) parseUpload(r *http.Request) (string, *uploadBody, int) {
	types := r.Header.Values("Content-Type")
	if len(types) != 1 || len(r.Header.Values("Content-Encoding")) != 0 {
		return "", nil, http.StatusUnsupportedMediaType
	}
	media, params, err := mime.ParseMediaType(types[0])
	if err != nil || media != "multipart/form-data" || len(params) != 1 || !validBoundary(params["boundary"]) {
		return "", nil, http.StatusUnsupportedMediaType
	}
	if r.ContentLength > maxUploadForm {
		return "", nil, http.StatusRequestEntityTooLarge
	}
	raw := &multipartInput{
		// The transport reads asynchronously. Report limits through the reader
		// without allowing it to write to the browser response concurrently.
		Reader: bufio.NewReader(http.MaxBytesReader(nil, r.Body, maxUploadForm)),
		budget: maxFormBytes,
	}
	boundary := params["boundary"]
	firstLine := "--" + boundary + "\r\n"
	prefix, err := raw.Peek(len(firstLine))
	if err != nil || string(prefix) != firstLine {
		return "", nil, uploadErrorStatus(err)
	}
	mr := multipart.NewReader(raw, boundary)
	csrf, err := mr.NextRawPart()
	if err != nil {
		return "", nil, uploadErrorStatus(err)
	}
	_, ok := uploadPart(csrf, "csrf", false)
	if !ok {
		return "", nil, http.StatusBadRequest
	}
	csrfLen := len(h.csrfToken(r))
	value, err := io.ReadAll(io.LimitReader(csrf, int64(csrfLen+1)))
	if err != nil {
		return "", nil, uploadErrorStatus(err)
	}
	if !h.validCSRF(r, string(value)) {
		return "", nil, http.StatusForbidden
	}
	part, err := mr.NextRawPart()
	if err != nil {
		return "", nil, uploadErrorStatus(err)
	}
	name, ok := uploadPart(part, "file", true)
	if !ok {
		return "", nil, http.StatusBadRequest
	}
	raw.budget = -1
	return name, &uploadBody{ctx: r.Context(), parts: mr, file: part, input: raw, remaining: fileops.MaxUploadBytes}, 0
}

func validBoundary(s string) bool {
	if len(s) == 0 || len(s) > 70 || strings.HasSuffix(s, " ") {
		return false
	}
	for _, c := range s {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || strings.ContainsRune("'()+_,-./:=? ", c)) {
			return false
		}
	}
	return true
}

func uploadPart(part *multipart.Part, field string, file bool) (string, bool) {
	value := part.Header["Content-Disposition"]
	if len(value) != 1 {
		return "", false
	}
	n := 1
	if file && len(part.Header["Content-Type"]) == 1 {
		if _, _, err := mime.ParseMediaType(part.Header.Get("Content-Type")); err != nil {
			return "", false
		}
		n++
	}
	if len(part.Header) != n {
		return "", false
	}
	media, params, err := mime.ParseMediaType(value[0])
	if err != nil || media != "form-data" || params["name"] != field {
		return "", false
	}
	// Part.FileName discards directory prefixes. Validate the actual value.
	name := params["filename"]
	if file {
		return name, len(params) == 2 && name != ""
	}
	return "", len(params) == 1
}

// multipart.Reader buffers its input and skips epilogues. Return at most one
// line fragment per read, so any bytes after the closing boundary are still
// available to check in Reader when the parser reaches the last line.
type multipartInput struct {
	*bufio.Reader
	budget int
}

func (r *multipartInput) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if r.budget == 0 {
		return 0, fileops.ErrTooLarge
	}
	if _, err := r.Peek(1); err != nil {
		return 0, err
	}
	size := min(len(p), r.Buffered())
	if r.budget > 0 {
		size = min(size, r.budget)
	}
	available, _ := r.Peek(size)
	if i := bytes.IndexByte(available, '\n'); i >= 0 {
		size = i + 1
	}
	n, err := r.Reader.Read(p[:size])
	if r.budget > 0 {
		r.budget -= n
	}
	return n, err
}

type uploadBody struct {
	ctx       context.Context
	authorize func() error
	parts     *multipart.Reader
	file      *multipart.Part
	input     *multipartInput
	remaining int
	mu        sync.Mutex
	stopped   bool
	result    int
}

func (b *uploadBody) finishForwarding() int {
	// The worker transport may still be in Read after receiving an early
	// response. Take over only after that read has finished.
	b.mu.Lock()
	b.stopped = true
	result := b.result
	b.mu.Unlock()
	if result != uploadComplete && b.ctx.Err() == nil {
		// Nginx can still be forwarding the request to the tenant socket. Drain
		// the remaining bytes before replying so it can receive the worker's
		// error instead of a socket reset. Keep the multipart size limit and the
		// existing server read deadline, and never forward these bytes.
		_, _ = io.Copy(io.Discard, b.input.Reader)
	}
	return result
}

// A clean EOF lets the worker commit. It is only sent after verifying the
// size, closing boundary, exact part count, end of body and cancellation.
func (b *uploadBody) Read(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	switch {
	case b.stopped:
		return 0, io.ErrClosedPipe
	case b.result == uploadComplete:
		return 0, io.EOF
	case b.result > 0:
		return 0, fileops.ErrInvalid
	}
	if err := b.ctx.Err(); err != nil {
		return b.fail(0, err)
	}
	if len(p) == 0 {
		return 0, nil
	}
	// Coalesce short part reads (for example, files with many short lines)
	// and probe for one extra byte when at the limit.
	p = p[:min(len(p), b.remaining+1)]
	n := 0
	for n < len(p) {
		got, err := b.file.Read(p[n:])
		n += got
		if n > b.remaining {
			return b.fail(b.remaining, fileops.ErrTooLarge)
		}
		if err == io.EOF {
			return b.finish(n)
		}
		if err != nil {
			return b.fail(n, err)
		}
	}
	b.remaining -= n
	return n, nil
}

func (b *uploadBody) finish(n int) (int, error) {
	b.input.budget = maxFormBytes
	if _, err := b.parts.NextRawPart(); err != io.EOF {
		return b.fail(n, err)
	}
	if _, err := b.input.ReadByte(); err != io.EOF {
		return b.fail(n, err)
	}
	if err := b.authorize(); err != nil {
		b.result = hostingStatus(err)
		return n, err
	}
	if err := b.ctx.Err(); err != nil {
		return b.fail(n, err)
	}
	b.result = uploadComplete
	return n, io.EOF
}

func (b *uploadBody) fail(n int, err error) (int, error) {
	status := uploadErrorStatus(err)
	b.result = status
	if status == http.StatusRequestEntityTooLarge {
		return n, fileops.ErrTooLarge
	}
	return n, fileops.ErrInvalid
}

func uploadErrorStatus(err error) int {
	var limit *http.MaxBytesError
	if errors.As(err, &limit) || errors.Is(err, fileops.ErrTooLarge) || errors.Is(err, multipart.ErrMessageTooLarge) {
		return http.StatusRequestEntityTooLarge
	}
	return http.StatusBadRequest
}
