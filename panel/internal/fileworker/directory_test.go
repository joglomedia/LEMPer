package fileworker

import (
	"strings"
	"testing"
)

func TestDirectoryManifestAuthorizesOnlyCurrentFileReads(t *testing.T) {
	const document = `{"version":1,"subject":"customer","uid":1042,"sites":[{"id":"dir-media","kind":"directory","generation":7,"dev":"23","ino":"9007199254740993","actions":["files.download"]}]}`
	m, ok := parseManifest([]byte(document))
	if !ok {
		t.Fatal("valid directory manifest rejected")
	}
	q := request{subject: "customer", site: "dir-media", generation: 7}
	g, allowed := m.resolve(q, 1042, "files.download")
	if !allowed || !g.Directory || g.Ino != 9007199254740993 {
		t.Fatal("lost the directory identity or its explicit download grant")
	}
	for _, action := range []string{"files.list", "files.write", "site.read"} {
		if _, allowed := m.resolve(q, 1042, action); allowed {
			t.Fatalf("unexpected directory authority for %s", action)
		}
	}
	for _, req := range []request{
		{subject: "customer", site: "dir-media", generation: 6},
		{subject: "someone", site: "dir-media", generation: 7},
	} {
		if _, allowed := m.resolve(req, 1042, "files.download"); allowed {
			t.Fatal("resolved stale or foreign directory")
		}
	}
	if _, allowed := m.resolve(q, 1043, "files.download"); allowed {
		t.Fatal("resolved directory for another worker UID")
	}
	for _, doc := range []string{
		strings.Replace(document, `"files.download"`, `"site.read"`, 1),
		strings.Replace(document, `"files.download"`, `"files.list","files.download","site.read","files.write"`, 1),
		strings.Replace(document, `"actions":`, `"workspace":{"ino":"31","private_ino":"32"},"actions":`, 1),
		strings.Replace(document, `"kind":"directory"`, `"kind":"app"`, 1),
		strings.Replace(document, `"sites":[`, `"sites":[{"id":"site-a","generation":1,"dev":"23","ino":"9007199254740993","actions":["files.list"]},`, 1),
	} {
		if _, ok := parseManifest([]byte(doc)); ok {
			t.Fatal("accepted unsupported kind, action or workspace")
		}
	}
}
