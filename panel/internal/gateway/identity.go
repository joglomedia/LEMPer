package gateway

import (
	"io"
	"os"
	"path/filepath"
	"regexp"
	"syscall"

	"golang.org/x/sys/unix"
)

const InstallationPath = "/var/lib/lemper-panel-installation"

var installationID = regexp.MustCompile(`^[a-f0-9]{64}\n$`)

func ReadInstallation(path string) string {
	file, err := os.OpenFile(path, os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return ""
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || info.Mode() != 0o644 || info.Size() != 65 {
		return ""
	}
	owner := info.Sys().(*syscall.Stat_t)
	if owner.Uid != 0 || owner.Gid != 0 || owner.Nlink != 1 {
		return ""
	}
	data, err := io.ReadAll(io.LimitReader(file, 66))
	if err != nil || !installationID.Match(data) {
		return ""
	}
	return string(data[:64])
}

func TrustedDirectories(path string) bool {
	if !filepath.IsAbs(path) || filepath.Clean(path) != path {
		return false
	}
	for {
		info, err := os.Lstat(path)
		if err != nil || !info.IsDir() || info.Mode().Perm()&0o022 != 0 || info.Sys().(*syscall.Stat_t).Uid != 0 {
			return false
		}
		if path == "/" {
			return true
		}
		path = filepath.Dir(path)
	}
}

// TrustedAdapter resolves the root-owned current release and checks the fixed
// executable and every real directory on its path.
func TrustedAdapter(name string) string {
	const releaseRoot = "/opt/lemper"
	if name == "." || name == ".." || filepath.Base(name) != name || !TrustedDirectories(releaseRoot) {
		return ""
	}
	current := filepath.Join(releaseRoot, "current")
	link, err := os.Lstat(current)
	if err != nil || link.Mode()&os.ModeSymlink == 0 || link.Sys().(*syscall.Stat_t).Uid != 0 {
		return ""
	}
	release, err := os.Readlink(current)
	if err != nil || filepath.Clean(release) != release || filepath.Dir(release) != releaseRoot {
		return ""
	}
	scripts := filepath.Join(release, "scripts")
	if !TrustedDirectories(scripts) {
		return ""
	}
	path := filepath.Join(scripts, name)
	info, err := os.Lstat(path)
	if err != nil || !info.Mode().IsRegular() || info.Mode()&(os.ModeSetuid|os.ModeSetgid|0o122) != 0o100 {
		return ""
	}
	owner := info.Sys().(*syscall.Stat_t)
	if owner.Uid != 0 || owner.Nlink != 1 {
		return ""
	}
	return path
}
