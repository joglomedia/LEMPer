package tlsgateway

import (
	"context"
	"sync"

	"github.com/joglomedia/LEMPer/panel/internal/tlsjobs"
)

// adapterGate serializes local calls to the adapter, whose core lock is
// nonblocking even for reads. The single worker reserves its turn while an
// in-flight request finishes, so new requests cannot starve a queued job.
type adapterGate struct {
	mu      sync.Mutex
	active  bool
	worker  bool
	changed chan struct{}
}

func (a *adapterGate) acquire(ctx context.Context, worker bool) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if worker {
		a.worker = true
		a.notify()
	}
	for {
		if err := ctx.Err(); err != nil {
			if worker {
				a.worker = false
				a.notify()
			}
			return err
		}
		if !worker && a.worker {
			return tlsjobs.ErrBusy
		}
		if !a.active {
			a.active = true
			return nil
		}
		if a.changed == nil {
			a.changed = make(chan struct{})
		}
		changed := a.changed
		a.mu.Unlock()
		select {
		case <-changed:
		case <-ctx.Done():
		}
		a.mu.Lock()
	}
}

func (a *adapterGate) release(worker bool) {
	a.mu.Lock()
	a.active = false
	if worker {
		a.worker = false
	}
	a.notify()
	a.mu.Unlock()
}

func (a *adapterGate) notify() {
	if a.changed != nil {
		close(a.changed)
		a.changed = nil
	}
}
