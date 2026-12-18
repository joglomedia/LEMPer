package gateway

import (
	"context"
	"net/http"
	"net/http/httptrace"
	"net/textproto"
	"strings"
)

// Only fixed phase names cross the root gateway. Neither adapter diagnostics
// nor a command's output are part of this protocol.
type progressKey struct{}

const progressHeader = "X-Lemper-Phase"

func validPhase(s string) bool {
	switch s {
	case "checking", "applying", "verifying", "publishing":
		return true
	}
	return false
}

// TraceProgress is opt-in for the private HTTP/1.1 service socket. Interim
// responses do not change the final status or strict JSON receipt contract.
func TraceProgress(ctx context.Context, phases chan<- string) context.Context {
	return httptrace.WithClientTrace(ctx, &httptrace.ClientTrace{
		Got1xxResponse: func(code int, headers textproto.MIMEHeader) error {
			if phase := headers.Get(progressHeader); code == http.StatusProcessing && validPhase(phase) {
				select {
				case phases <- phase:
				default:
				}
			}
			return nil
		},
	})
}

func ServiceProgress(ctx context.Context, w http.ResponseWriter) context.Context {
	return context.WithValue(ctx, progressKey{}, &phaseWriter{send: func(phase string) {
		w.Header().Set(progressHeader, phase)
		w.WriteHeader(http.StatusProcessing)
		w.Header().Del(progressHeader)
	}})
}

type phaseWriter struct {
	send  func(string)
	line  []byte
	count int
}

// Write drains arbitrary stderr in constant space, ignoring all lines except
// the adapter's exact protocol markers. cmd.Run joins this writer on return.
func (p *phaseWriter) Write(data []byte) (int, error) {
	for _, b := range data {
		if b != '\n' {
			if len(p.line) < 64 {
				p.line = append(p.line, b)
			}
			continue
		}
		if phase, ok := strings.CutPrefix(string(p.line), "lemper-phase="); ok && validPhase(phase) && p.count < 8 {
			p.send(phase)
			p.count++
		}
		p.line = p.line[:0]
	}
	return len(data), nil
}
