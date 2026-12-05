package fileworker

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"slices"
	"strconv"
	"unicode/utf8"

	"golang.org/x/sys/unix"
)

const maxManifestBytes = 2 << 20

type siteGrant struct {
	ID         string
	Generation int32
	Dev, Ino   uint64
	Directory  bool
	Actions    []string
	Workspace  workspaceGrant
}

type workspaceGrant struct {
	Ino, PrivateIno uint64
}

type manifest struct {
	subject string
	uid     uint32
	sites   map[string]siteGrant
	file    *os.File
	stat    unix.Stat_t
	data    []byte
}

// decodeObject requires each permission field exactly once, by its wire name.
func decodeObject(data []byte, fields, optional map[string]any) bool {
	decoder := json.NewDecoder(bytes.NewReader(data))
	start, err := decoder.Token()
	if err != nil || start != json.Delim('{') {
		return false
	}
	for decoder.More() {
		key, err := decoder.Token()
		name, ok := key.(string)
		dest, found := fields[name]
		if !found {
			dest, found = optional[name]
			delete(optional, name)
		}
		if err != nil || !ok || !found {
			return false
		}
		delete(fields, name)
		var value json.RawMessage
		if decoder.Decode(&value) != nil || bytes.Equal(value, []byte("null")) || json.Unmarshal(value, dest) != nil {
			return false
		}
	}
	end, err := decoder.Token()
	return err == nil && end == json.Delim('}') && len(fields) == 0
}

func parseManifest(data []byte) (manifest, bool) {
	if !utf8.Valid(data) || !json.Valid(data) {
		return manifest{}, false
	}
	var m manifest
	var version int
	var sites []json.RawMessage
	if !decodeObject(data, map[string]any{"version": &version, "subject": &m.subject, "uid": &m.uid, "sites": &sites}, nil) ||
		version != 1 || !identifier.MatchString(m.subject) || m.uid == 0 || m.uid == ^uint32(0) {
		return manifest{}, false
	}
	m.sites = make(map[string]siteGrant, len(sites))
	roots := make(map[[2]uint64]bool, len(sites))
	for _, raw := range sites {
		var site siteGrant
		var dev, ino string
		var kind *string // Absent for v1 site entries.
		var workspace json.RawMessage
		if !decodeObject(raw, map[string]any{"id": &site.ID, "generation": &site.Generation, "dev": &dev, "ino": &ino, "actions": &site.Actions},
			map[string]any{"workspace": &workspace, "kind": &kind}) ||
			!identifier.MatchString(site.ID) || site.Generation < 1 || len(site.Actions) == 0 {
			return manifest{}, false
		}
		if kind != nil && *kind != "directory" {
			return manifest{}, false
		}
		site.Directory = kind != nil
		var devOK, inoOK bool
		site.Dev, devOK = decimal(dev, 64)
		site.Ino, inoOK = decimal(ino, 64)
		if _, exists := m.sites[site.ID]; exists || !devOK || !inoOK || site.Ino == 0 {
			return manifest{}, false
		}
		root := [2]uint64{site.Dev, site.Ino}
		if roots[root] {
			return manifest{}, false
		}
		roots[root] = true
		for i, action := range site.Actions {
			switch action {
			case "files.list", "files.download":
			case "site.read", "files.write":
				if site.Directory {
					return manifest{}, false
				}
			default:
				return manifest{}, false
			}
			if slices.Contains(site.Actions[:i], action) {
				return manifest{}, false
			}
		}
		if slices.Contains(site.Actions, "files.write") {
			if len(site.Actions) != 4 || !decodeWorkspace(workspace, &site) {
				return manifest{}, false
			}
		} else if workspace != nil {
			return manifest{}, false
		}
		m.sites[site.ID] = site
	}
	return m, true
}

func decodeWorkspace(data []byte, site *siteGrant) bool {
	var ino, private string
	if !decodeObject(data, map[string]any{"ino": &ino, "private_ino": &private}, nil) {
		return false
	}
	var inoOK, privateOK bool
	site.Workspace.Ino, inoOK = decimal(ino, 64)
	site.Workspace.PrivateIno, privateOK = decimal(private, 64)
	return inoOK && privateOK && site.Workspace.Ino != 0 && site.Workspace.PrivateIno != 0 &&
		site.Workspace.Ino != site.Workspace.PrivateIno && site.Workspace.Ino != site.Ino && site.Workspace.PrivateIno != site.Ino
}

func (m manifest) resolve(query request, workerUID uint32, action string) (siteGrant, bool) {
	site, found := m.sites[query.site]
	return site, found && m.subject == query.subject && m.uid == workerUID &&
		site.Generation == query.generation && slices.Contains(site.Actions, action)
}

func openManifestFile(run int, uid, gid uint32) (*os.File, unix.Stat_t, error) {
	var empty unix.Stat_t
	dir := run
	defer func() {
		if dir != run {
			unix.Close(dir)
		}
	}()
	for _, name := range []string{"lemper-panel-inventory", "current", "workers"} {
		next, stat, err := openDescriptor(dir, name, unix.O_DIRECTORY, true)
		if err != nil {
			return nil, empty, err
		}
		if dir != run {
			unix.Close(dir)
		}
		dir = next
		if stat.Uid != 0 || stat.Gid != 0 || stat.Mode != unix.S_IFDIR|0o711 {
			return nil, empty, errUnavailable
		}
	}
	fd, stat, err := openDescriptor(dir, strconv.FormatUint(uint64(uid), 10)+".json", 0, true)
	if err != nil {
		return nil, empty, err
	}
	defer unix.Close(fd)
	if stat.Mode != unix.S_IFREG|0o640 || stat.Uid != 0 || stat.Gid != gid || stat.Nlink != 1 || stat.Size > maxManifestBytes {
		return nil, empty, errUnavailable
	}
	file, err := reopen(fd, stat)
	return file, stat, err
}

func openManifest(run int, uid, gid uint32) (manifest, error) {
	file, stat, err := openManifestFile(run, uid, gid)
	if err != nil {
		return manifest{}, err
	}
	data, err := io.ReadAll(io.LimitReader(file, maxManifestBytes+1))
	if err == nil && len(data) <= maxManifestBytes {
		if m, ok := parseManifest(data); ok {
			m.file, m.stat, m.data = file, stat, data
			return m, nil
		}
	}
	file.Close()
	return manifest{}, errUnavailable
}

func (m manifest) current(run int, uid, gid uint32) bool {
	file, stat, err := openManifestFile(run, uid, gid)
	if err != nil {
		return false
	}
	defer file.Close()
	if !sameInode(m.stat, stat) || stat.Size != int64(len(m.data)) {
		return false
	}
	data, err := io.ReadAll(io.LimitReader(file, int64(len(m.data))+1))
	return err == nil && bytes.Equal(m.data, data)
}
