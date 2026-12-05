package cacheworker

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"time"

	"github.com/joglomedia/LEMPer/panel/internal/cachecontract"
	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

// RunClient implements the operator CLI's fixed local transport.
func RunClient(args []string, out io.Writer) error {
	if len(args) < 3 || !siteID.MatchString(args[1]) || os.Geteuid() != 0 {
		return errors.New("usage: cache-job submit SITE OPERATION REQUEST_ID [PATH] | status SITE JOB_ID")
	}
	client := gateway.RootClient(socketPath(args[1]), 5*time.Second, errors.New("cache worker unavailable"))
	ctx := context.Background()
	var method, path string
	var payload []byte
	expect := http.StatusOK
	switch args[0] {
	case "submit":
		if len(args) != 4 && len(args) != 5 {
			return errors.New("cache submission requires an operation and request ID")
		}
		input := cachecontract.Submission{RequestID: args[3], Operation: args[2]}
		if len(args) == 5 {
			if args[2] != "purge_url" || args[4] == "" {
				return errors.New("only a URL purge accepts a path")
			}
			input.Path = args[4]
		}
		payload, _ = json.Marshal(input)
		if _, err := cachecontract.ParseSubmission(payload); err != nil {
			return err
		}
		method, path, expect = http.MethodPost, jobsPath, http.StatusAccepted
	case "status":
		if len(args) != 3 || !jobID.MatchString(args[2]) {
			return errors.New("invalid cache job ID")
		}
		method, path = http.MethodGet, jobsPath+"/"+args[2]
	default:
		return errors.New("unknown cache job command")
	}
	r, err := http.NewRequestWithContext(ctx, method, "http://localhost"+path, bytes.NewReader(payload))
	if err != nil {
		return err
	}
	if payload != nil {
		r.Header.Set("Content-Type", "application/json")
	}
	res, err := client.Do(r)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != expect {
		return fmt.Errorf("cache worker returned HTTP %d", res.StatusCode)
	}
	data, err := io.ReadAll(io.LimitReader(res.Body, 4097))
	if err != nil || len(data) > 4096 || res.Header.Get("Content-Type") != "application/json" || !json.Valid(data) {
		return errors.New("invalid cache worker reply")
	}
	_, err = out.Write(data)
	return err
}
