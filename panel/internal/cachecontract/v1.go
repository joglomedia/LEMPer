// Package cachecontract defines the v1 site-bound cache job wire types.
package cachecontract

import (
	"bytes"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/url"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"
)

type Manifest struct {
	Version       int      `json:"version"`
	SiteID        string   `json:"site_id"`
	Generation    int32    `json:"generation"`
	SubmitUID     uint32   `json:"submit_uid"`
	CanonicalHost string   `json:"canonical_host"`
	Aliases       []string `json:"aliases"`
	Scheme        string   `json:"scheme"`
	Zone          string   `json:"zone"`
	CacheRoot     string   `json:"cache_root"`
	KeyFormat     string   `json:"key_format"`
	WarmPaths     []string `json:"warm_paths"`
	Socket        string   `json:"socket"`
	Journal       string   `json:"journal"`
}

type Submission struct {
	RequestID string `json:"request_id"`
	Operation string `json:"operation"`
	Path      string `json:"path,omitempty"`
}

type Accepted struct {
	JobID string `json:"job_id"`
}

type Status struct {
	JobID      string  `json:"job_id"`
	RequestID  string  `json:"request_id"`
	SiteID     string  `json:"site_id"`
	Generation int32   `json:"generation"`
	State      string  `json:"state"`
	Reason     *string `json:"reason"`
}

var (
	idPattern       = regexp.MustCompile(`^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$`)
	pathPattern     = regexp.MustCompile(`^/(?:[a-zA-Z0-9._~!$&'()*+,;=:@/-]|%[[:xdigit:]]{2})*$`)
	ambiguousEscape = regexp.MustCompile(`(?i)%(?:2f|5c|3f|23|25)`)
	errRequest      = errors.New("invalid cache job submission")
)

// NewRequestID returns a random ID in the format used by cache jobs and requests.
func NewRequestID() string {
	var b [16]byte
	rand.Read(b[:])
	b[6] = b[6]&0x0f | 0x40
	b[8] = b[8]&0x3f | 0x80
	s := hex.EncodeToString(b[:])
	return s[:8] + "-" + s[8:12] + "-" + s[12:16] + "-" + s[16:20] + "-" + s[20:]
}

// ValidPath checks an escaped local path without rewriting its bytes.
func ValidPath(path string) bool {
	if len(path) > 2048 || !pathPattern.MatchString(path) || strings.Contains(path, "//") || ambiguousEscape.MatchString(path) {
		return false
	}
	decoded, err := url.PathUnescape(path)
	if err != nil || !utf8.ValidString(decoded) || strings.ContainsFunc(decoded, unicode.IsControl) {
		return false
	}
	for segment := range strings.SplitSeq(decoded, "/") {
		if segment == "." || segment == ".." {
			return false
		}
	}
	return true
}

// ParseSubmission preserves escaped path bytes. Exact field names and single
// occurrences matter because this envelope crosses a Unix peer boundary.
func ParseSubmission(data []byte) (Submission, error) {
	var zero Submission
	if len(data) > 4096 {
		return zero, errRequest
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	if first, err := dec.Token(); err != nil || first != json.Delim('{') {
		return zero, errRequest
	}
	values := make(map[string]string, 3)
	for dec.More() {
		key, err := dec.Token()
		if err != nil || (key != "request_id" && key != "operation" && key != "path") {
			return zero, errRequest
		}
		name := key.(string)
		if _, seen := values[name]; seen {
			return zero, errRequest
		}
		token, err := dec.Token()
		value, ok := token.(string)
		if err != nil || !ok {
			return zero, errRequest
		}
		values[name] = value
	}
	if end, err := dec.Token(); err != nil || end != json.Delim('}') {
		return zero, errRequest
	}
	if _, err := dec.Token(); err != io.EOF || !idPattern.MatchString(values["request_id"]) {
		return zero, errRequest
	}
	path, hasPath := values["path"]
	switch values["operation"] {
	case "purge_url":
		if !ValidPath(path) {
			return zero, errRequest
		}
	case "purge_site":
		if hasPath {
			return zero, errRequest
		}
	default:
		return zero, errRequest
	}
	return Submission{RequestID: values["request_id"], Operation: values["operation"], Path: path}, nil
}
