package dnsjobs

import (
	"context"
	"encoding/json/v2"
	"errors"
	"maps"
	"net/netip"
	"regexp"
	"strconv"
	"strings"
)

const (
	EditSocket     = "/run/lemper-panel-dns-edit/tenant.sock"
	RecordsPath    = "/v1/records"
	PreviewPath    = "/v1/preview"
	ApplyPath      = "/v1/apply"
	MaxEditRequest = 32 << 10
	MaxEditValues  = 16
	// The compiler bounds an existing zone at 1024 records. A review includes
	// the complete existing set even when it exceeds the submission limit.
	maxExistingRecords = 1024
)

var ErrInvalid = errors.New("invalid or unsupported DNS edit")

type ZoneBase struct {
	Zone        string `json:"zone"`
	Generation  int32  `json:"generation"`
	Incarnation string `json:"incarnation"`
	Base        string `json:"base"`
}

type RecordsRequest struct {
	ZoneBase
	Subject string `json:"subject"`
}

func (q RecordsRequest) Valid() bool {
	return identifier.MatchString(q.Subject) && identifier.MatchString(q.Zone) && q.Generation > 0 &&
		incarnation.MatchString(q.Incarnation) && revision.MatchString(q.Base)
}

// DNS TTL and SOA serial zero have wire meanings. Pointers distinguish zero
// from an omitted or null member; an empty values array means deletion.
type RecordData struct {
	TTL    *uint32 `json:"ttl"`
	Values Values  `json:"values"`
}

type Values []string

func (v *Values) UnmarshalJSON(data []byte) error {
	var wire []*string
	if err := json.Unmarshal(data, &wire); err != nil || wire == nil || len(wire) > maxExistingRecords {
		return ErrInvalid
	}
	values := make(Values, len(wire))
	for i, s := range wire {
		if s == nil {
			return ErrInvalid
		}
		values[i] = *s
	}
	*v = values
	return nil
}

type Record struct {
	Owner string `json:"owner"`
	Type  string `json:"type"`
	RecordData
}

var ownerLabel = regexp.MustCompile(`^[a-z0-9_]([a-z0-9_-]{0,61}[a-z0-9_])?$`)

func validOwner(s string) bool {
	if s == "@" {
		return true
	}
	if len(s) > 253 {
		return false
	}
	for label := range strings.SplitSeq(s, ".") {
		if !ownerLabel.MatchString(label) {
			return false
		}
	}
	return true
}

func validTarget(s string) bool {
	name, ok := strings.CutSuffix(s, ".")
	return ok && validDomain(strings.ToLower(name))
}

// Normalize only for RRset comparison. The adapter receives the exact edit
// submitted by the tenant and protects reserved names using the compiled zone.
func recordValue(typ, value string) (string, bool) {
	for i := range len(value) {
		if value[i] < 32 || value[i] > 126 {
			return "", false
		}
	}
	switch typ {
	case "A", "AAAA":
		ip, err := netip.ParseAddr(value)
		return ip.String(), err == nil && ip.Zone() == "" && ((typ == "A" && ip.Is4()) || (typ == "AAAA" && ip.Is6()))
	case "CNAME":
		return strings.ToLower(value), validTarget(value)
	case "MX":
		p, host, ok := strings.Cut(value, " ")
		priority, err := strconv.ParseUint(p, 10, 16)
		return strconv.FormatUint(priority, 10) + " " + strings.ToLower(host), ok && len(p) <= 5 && err == nil && validTarget(host)
	case "TXT":
		return value, len(value) <= 255
	default:
		return "", false
	}
}

func valueSet(typ string, data RecordData) (map[string]bool, bool) {
	switch typ {
	case "A", "AAAA", "MX", "TXT":
	case "CNAME":
		if len(data.Values) > 1 {
			return nil, false
		}
	default:
		return nil, false
	}
	if data.TTL == nil || *data.TTL > 2147483647 || data.Values == nil || len(data.Values) > maxExistingRecords || len(data.Values) == 0 && *data.TTL != 0 {
		return nil, false
	}
	values := make(map[string]bool, len(data.Values))
	for _, value := range data.Values {
		key, ok := recordValue(typ, value)
		if !ok || values[key] {
			return nil, false
		}
		values[key] = true
	}
	return values, true
}

type PreviewRequest struct {
	RecordsRequest
	Record
}

func (q PreviewRequest) Valid() bool {
	if !q.RecordsRequest.Valid() || !validOwner(q.Owner) || len(q.Values) > MaxEditValues {
		return false
	}
	_, ok := valueSet(q.Type, q.RecordData)
	return ok
}

type ApplyRequest struct {
	PreviewRequest
	Candidate string `json:"candidate"`
}

func (q ApplyRequest) Valid() bool {
	return q.PreviewRequest.Valid() && revision.MatchString(q.Candidate) && q.Candidate != q.Base
}

type Records struct {
	ZoneBase
	Records     []Record `json:"records"`
	Secondaries string   `json:"secondaries"`
}

func validSecondaries(s string) bool {
	return s == "none" || s == "verified" || s == "unconfirmed"
}

func (r Records) ValidFor(q RecordsRequest) bool {
	if r.ZoneBase != q.ZoneBase || r.Records == nil || len(r.Records) > maxExistingRecords || !validSecondaries(r.Secondaries) {
		return false
	}
	seen := make(map[[2]string]bool, len(r.Records))
	total := 0
	for _, rr := range r.Records {
		key := [2]string{rr.Owner, rr.Type}
		total += len(rr.Values)
		if total > maxExistingRecords || !validOwner(rr.Owner) || len(rr.Values) == 0 || seen[key] {
			return false
		}
		if _, ok := valueSet(rr.Type, rr.RecordData); !ok {
			return false
		}
		seen[key] = true
	}
	return true
}

type Preview struct {
	ZoneBase
	Candidate string     `json:"candidate"`
	Serial    *uint32    `json:"serial"`
	Before    RecordData `json:"before"`
	After     RecordData `json:"after"`
}

func (r Preview) ValidFor(q PreviewRequest) bool {
	if r.ZoneBase != q.ZoneBase || r.Serial == nil || !revision.MatchString(r.Candidate) || r.Candidate == q.Base || len(r.After.Values) > MaxEditValues {
		return false
	}
	_, beforeOK := valueSet(q.Type, r.Before)
	after, afterOK := valueSet(q.Type, r.After)
	want, wantOK := valueSet(q.Type, q.RecordData)
	return beforeOK && afterOK && wantOK && *r.After.TTL == *q.TTL && maps.Equal(after, want)
}

type Applied struct {
	ZoneBase
	Candidate   string  `json:"candidate"`
	Serial      *uint32 `json:"serial"`
	Primary     string  `json:"primary"`
	Secondaries string  `json:"secondaries"`
}

func (r Applied) ValidFor(q ApplyRequest) bool {
	return r.ZoneBase == q.ZoneBase && r.Candidate == q.Candidate && r.Serial != nil &&
		(r.Primary == "verified" || r.Primary == "pending") && validSecondaries(r.Secondaries)
}

type EditBackend interface {
	Records(context.Context, RecordsRequest) (Records, error)
	Preview(context.Context, PreviewRequest) (Preview, error)
	Apply(context.Context, ApplyRequest) (Applied, error)
}
