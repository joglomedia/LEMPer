package cacheworker

import (
	"errors"
	"net"
	"os"
	"os/user"
	"path/filepath"
	"regexp"
	"strconv"
	"syscall"

	"github.com/joglomedia/LEMPer/panel/internal/gateway"
)

const wordpressSuffix = ":wordpress"

var loginPattern = regexp.MustCompile(`^[a-z_][a-z0-9_-]{0,31}$`)

type wordpressPeer struct {
	Login string `json:"login"`
	UID   uint32 `json:"uid"`
	GID   uint32 `json:"gid"`
}

func (p wordpressPeer) valid() bool {
	return p.UID >= 1000 && p.GID >= 1000 && p.UID != 65534 && p.GID != 65534 && loginPattern.MatchString(p.Login)
}

func wordpressListener(site string, p wordpressPeer) (*net.UnixListener, error) {
	dir := filepath.Join("/run/lemper-cache-wordpress", site)
	path := filepath.Join(dir, "jobs.sock")
	if !gateway.TrustedDirectories(dir) {
		return nil, errors.New("unsafe WordPress socket directory")
	}
	account, err := user.Lookup(p.Login)
	if err != nil || account.Uid != strconv.FormatUint(uint64(p.UID), 10) || account.Gid != strconv.FormatUint(uint64(p.GID), 10) {
		return nil, errors.New("WordPress socket account changed")
	}
	if info, err := os.Lstat(path); err == nil {
		// A killed worker can leave its inode. The site journal lock excludes
		// another worker and the root-owned parent excludes tenant replacement.
		if info.Mode()&os.ModeType != os.ModeSocket || info.Sys().(*syscall.Stat_t).Uid != 0 || os.Remove(path) != nil {
			return nil, errors.New("unsafe existing WordPress cache socket")
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, errors.New("WordPress socket unavailable")
	}
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return nil, errors.New("unable to open WordPress cache socket")
	}
	if os.Chown(path, 0, int(p.GID)) != nil || os.Chmod(path, 0o660) != nil {
		listener.Close()
		return nil, errors.New("unable to secure WordPress cache socket")
	}
	return listener, nil
}
