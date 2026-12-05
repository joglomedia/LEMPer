package server

import (
	"net/http"
	"strings"
	"testing"
)

func TestHostingDirectorySelectionAndFiles(t *testing.T) {
	backend, site := writableBackend()
	site.Name, site.Directory = "Invoices & receipts", true
	// Directory views must remain read-only even if a backend supplies site metadata.
	site.Runtime, site.Database, site.ReadDatabase, site.ReadBackup = "php@8.4", "app_private", true, true
	h, session := signedInHosting(t, backend, func(string) bool { return true })
	page := getAccess(h, "/sites?site=pilot-site", session)
	requireResponse(t, page, http.StatusOK, "Invoices &amp; receipts", "(directory)", "Browse files")
	files := getAccess(h, pilotURL("files", ""), session)
	requireResponse(t, files, http.StatusOK, "Directory root", `href="/download?generation=8&amp;path=file.txt&amp;site=pilot-site"`)
	for _, text := range []string{"Runtime", "Assigned database", "Last verified site backup", "app_private", "Upload", "Manage", "Trash", "Create folder"} {
		if strings.Contains(page.Body.String(), text) || strings.Contains(files.Body.String(), text) {
			t.Errorf("directory showed %q", text)
		}
	}
	requireResponse(t, getAccess(h, pilotURL("edit", "file.txt"), session), http.StatusForbidden)
	site.Download = false
	files = getAccess(h, pilotURL("files", ""), session)
	if files.Code != http.StatusOK || strings.Contains(files.Body.String(), `href="/download?`) {
		t.Fatal("list-only directory exposed a download")
	}
	site.Generation++
	requireResponse(t, getAccess(h, pilotURL("files", ""), session), http.StatusForbidden)
}
